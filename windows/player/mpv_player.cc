#include "player/mpv_player.h"

#include <algorithm>
#include <cctype>
#include <chrono>
#include <clocale>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <sstream>
#include <thread>

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <io.h>
#include <windows.h>
#define mpv_unlink _unlink
#else
#include <unistd.h>
#define mpv_unlink unlink
#endif

namespace xue_hua_navite_video_player {

namespace {

constexpr uint64_t kPropTimePos = 1;
constexpr uint64_t kPropDuration = 2;
constexpr uint64_t kPropPause = 3;
constexpr uint64_t kPropSeeking = 4;
constexpr uint64_t kPropCache = 5;
constexpr uint64_t kPropEof = 6;
constexpr uint64_t kPropVideoWidth = 7;
constexpr uint64_t kPropVideoHeight = 8;
constexpr uint64_t kPropSrcWidth = 9;
constexpr uint64_t kPropSrcHeight = 10;
constexpr uint64_t kPropDemuxerCacheTime = 11;

bool EqualsIgnoreCase(const std::string& a, const char* b) {
  const size_t len = std::strlen(b);
  if (a.size() != len) return false;
  for (size_t i = 0; i < len; ++i) {
    if (std::tolower(static_cast<unsigned char>(a[i])) !=
        std::tolower(static_cast<unsigned char>(b[i]))) {
      return false;
    }
  }
  return true;
}

#if defined(_WIN32)
std::wstring Utf8ToWide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int len = MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), nullptr, 0);
  if (len <= 0) return {};
  std::wstring out(static_cast<size_t>(len), L'\0');
  MultiByteToWideChar(
      CP_UTF8, 0, utf8.data(), static_cast<int>(utf8.size()), out.data(), len);
  return out;
}

std::string WideToUtf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  const int len = WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), nullptr, 0, nullptr, nullptr);
  if (len <= 0) return {};
  std::string out(static_cast<size_t>(len), '\0');
  WideCharToMultiByte(
      CP_UTF8, 0, wide.data(), static_cast<int>(wide.size()), out.data(), len, nullptr, nullptr);
  return out;
}
#endif

void RemoveFileUtf8(const std::string& path) {
#if defined(_WIN32)
  std::wstring wide = Utf8ToWide(path);
  if (!wide.empty()) {
    DeleteFileW(wide.c_str());
  }
#else
  mpv_unlink(path.c_str());
#endif
}

std::string TempFilePath(const char* suffix) {
#if defined(_WIN32)
  wchar_t tmp_w[MAX_PATH] = {0};
  if (GetTempPathW(MAX_PATH, tmp_w) == 0) {
    return {};
  }
  wchar_t name_w[MAX_PATH] = {0};
  if (GetTempFileNameW(tmp_w, L"fcv", 0, name_w) == 0) {
    return {};
  }
  // Delete the 0-byte .tmp placeholder file created by GetTempFileNameW immediately.
  DeleteFileW(name_w);
  std::wstring p(name_w);
  const auto pos = p.find_last_of(L'.');
  if (pos != std::wstring::npos) p = p.substr(0, pos);
  p += Utf8ToWide(suffix ? std::string(suffix) : std::string());
  return WideToUtf8(p);
#else
  char buf[] = "/tmp/fcv-XXXXXX";
  int fd = mkstemp(buf);
  if (fd < 0) return {};
  close(fd);
  mpv_unlink(buf);
  std::string p(buf);
  p += suffix;
  return p;
#endif
}

bool ReadAllBytes(const std::string& path, std::vector<uint8_t>* out) {
#if defined(_WIN32)
  std::wstring wide = Utf8ToWide(path);
  if (wide.empty()) return false;
  std::ifstream in(wide, std::ios::binary);
#else
  std::ifstream in(path, std::ios::binary);
#endif
  if (!in.is_open()) return false;
  in.seekg(0, std::ios::end);
  std::streamsize n = in.tellg();
  if (n <= 0) return false;
  in.seekg(0, std::ios::beg);
  out->resize(static_cast<size_t>(n));
  in.read(reinterpret_cast<char*>(out->data()), n);
  return static_cast<std::streamsize>(in.gcount()) == n;
}

double AverageBrightness(const uint8_t* data,
                         uint32_t width,
                         uint32_t height,
                         uint32_t stride_bytes,
                         int bytes_per_pixel,
                         bool rgb_order) {
  if (!data || width == 0 || height == 0) return 0.0;
  constexpr uint32_t kGrid = 64;
  const uint32_t sx = std::max(1u, width / kGrid);
  const uint32_t sy = std::max(1u, height / kGrid);
  double total = 0.0;
  uint64_t count = 0;
  for (uint32_t y = 0; y < height; y += sy) {
    const uint8_t* row = data + static_cast<size_t>(y) * stride_bytes;
    for (uint32_t x = 0; x < width; x += sx) {
      const uint8_t* px = row + x * bytes_per_pixel;
      uint8_t c0 = px[0], c1 = px[1], c2 = px[2];
      double r = (rgb_order ? c0 : c2) / 255.0;
      double g = c1 / 255.0;
      double b = (rgb_order ? c2 : c0) / 255.0;
      total += 0.299 * r + 0.587 * g + 0.114 * b;
      count++;
    }
  }
  return count > 0 ? total / static_cast<double>(count) : 0.0;
}

int SetOptionString(mpv_handle* h, const char* name, const char* value) {
  return mpv_set_option_string(h, name, value);
}

}  // namespace

MpvPlayer::MpvPlayer() = default;

MpvPlayer::~MpvPlayer() { Dispose(); }

void MpvPlayer::ApplyHttpHeaders(
    mpv_handle* handle,
    const std::map<std::string, std::string>& headers) {
  if (!handle) return;

  std::string user_agent;
  std::vector<std::string> field_strings;
  field_strings.reserve(headers.size());
  for (const auto& kv : headers) {
    if (kv.first.empty()) continue;
    if (EqualsIgnoreCase(kv.first, "user-agent")) {
      user_agent = kv.second;
    } else {
      field_strings.push_back(kv.first + ": " + kv.second);
    }
  }

  // Always reset user-agent so stale User-Agent values never leak across opens.
  const char* ua_cstr = user_agent.empty() ? "libmpv" : user_agent.c_str();
  mpv_set_property_string(handle, "user-agent", ua_cstr);

  // Set http-header-fields via MPV_FORMAT_NODE_ARRAY (empty array clears stale headers).
  std::vector<mpv_node> items(field_strings.size());
  for (size_t i = 0; i < field_strings.size(); ++i) {
    items[i].format = MPV_FORMAT_STRING;
    items[i].u.string = const_cast<char*>(field_strings[i].c_str());
  }
  mpv_node_list list{};
  list.num = static_cast<int>(items.size());
  list.values = items.empty() ? nullptr : items.data();
  list.keys = nullptr;

  mpv_node root{};
  root.format = MPV_FORMAT_NODE_ARRAY;
  root.u.list = &list;
  mpv_set_property(handle, "http-header-fields", MPV_FORMAT_NODE, &root);
}

void MpvPlayer::OnMpvWakeup(void* ctx) {
  auto* self = static_cast<MpvPlayer*>(ctx);
  if (self && self->wakeup_handler_) self->wakeup_handler_();
}

void MpvPlayer::OnMpvRenderUpdate(void* ctx) {
  auto* self = static_cast<MpvPlayer*>(ctx);
  if (!self) return;
  self->render_pending_.store(true, std::memory_order_release);
  if (self->update_handler_) self->update_handler_();
}

bool MpvPlayer::Initialize(std::string* error) {
  std::setlocale(LC_NUMERIC, "C");
  mpv_ = mpv_create();
  if (!mpv_) {
    if (error) *error = "mpv_create failed";
    return false;
  }
  SetOptionString(mpv_, "config", "no");
  SetOptionString(mpv_, "terminal", "no");
  SetOptionString(mpv_, "msg-level", "all=warn");
  SetOptionString(mpv_, "audio-display", "no");
  SetOptionString(mpv_, "keep-open", "yes");
  SetOptionString(mpv_, "hwdec", "no");
  SetOptionString(mpv_, "vo", "libmpv");
  SetOptionString(mpv_, "idle", "yes");
  SetOptionString(mpv_, "video-rotate", "no");
  SetOptionString(mpv_, "force-seekable", "yes");
  SetOptionString(mpv_, "demuxer-lavf-probesize", "50000000");
  SetOptionString(mpv_, "demuxer-lavf-analyzeduration", "10000000");

  if (mpv_initialize(mpv_) < 0) {
    if (error) *error = "mpv_initialize failed";
    mpv_destroy(mpv_);
    mpv_ = nullptr;
    return false;
  }

  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_API_TYPE, const_cast<char*>(MPV_RENDER_API_TYPE_SW)},
      {MPV_RENDER_PARAM_INVALID, nullptr},
  };
  if (mpv_render_context_create(&render_ctx_, mpv_, params) < 0) {
    if (error) *error = "mpv_render_context_create failed";
    mpv_destroy(mpv_);
    mpv_ = nullptr;
    return false;
  }

  mpv_set_wakeup_callback(mpv_, &MpvPlayer::OnMpvWakeup, this);
  mpv_render_context_set_update_callback(render_ctx_, &MpvPlayer::OnMpvRenderUpdate, this);

  mpv_observe_property(mpv_, kPropTimePos, "time-pos", MPV_FORMAT_DOUBLE);
  mpv_observe_property(mpv_, kPropDuration, "duration", MPV_FORMAT_DOUBLE);
  mpv_observe_property(mpv_, kPropPause, "pause", MPV_FORMAT_FLAG);
  mpv_observe_property(mpv_, kPropSeeking, "seeking", MPV_FORMAT_FLAG);
  mpv_observe_property(mpv_, kPropCache, "paused-for-cache", MPV_FORMAT_FLAG);
  mpv_observe_property(mpv_, kPropEof, "eof-reached", MPV_FORMAT_FLAG);
  mpv_observe_property(mpv_, kPropVideoWidth, "dwidth", MPV_FORMAT_INT64);
  mpv_observe_property(mpv_, kPropVideoHeight, "dheight", MPV_FORMAT_INT64);
  mpv_observe_property(mpv_, kPropSrcWidth, "video-params/dw", MPV_FORMAT_INT64);
  mpv_observe_property(mpv_, kPropSrcHeight, "video-params/dh", MPV_FORMAT_INT64);
  mpv_observe_property(mpv_, kPropDemuxerCacheTime, "demuxer-cache-time", MPV_FORMAT_DOUBLE);
  return true;
}

void MpvPlayer::Open(const std::string& url,
                     const std::map<std::string, std::string>& headers) {
  if (!mpv_) return;
  ApplyHttpHeaders(mpv_, headers);
  ResetProgressThrottle(true);
  eof_emitted_.store(false, std::memory_order_relaxed);
  video_w_.store(0, std::memory_order_relaxed);
  video_h_.store(0, std::memory_order_relaxed);
  src_w_.store(0, std::memory_order_relaxed);
  src_h_.store(0, std::memory_order_relaxed);
  const char* cmd[] = {"loadfile", url.c_str(), "replace", nullptr};
  mpv_command_async(mpv_, 0, cmd);
}

void MpvPlayer::Play() {
  if (!mpv_) return;
  int eof = 0;
  if (mpv_get_property(mpv_, "eof-reached", MPV_FORMAT_FLAG, &eof) >= 0 && eof != 0) {
    Seek(0);
  }
  int flag = 0;
  mpv_set_property(mpv_, "pause", MPV_FORMAT_FLAG, &flag);
}

void MpvPlayer::Pause() {
  if (!mpv_) return;
  int flag = 1;
  mpv_set_property(mpv_, "pause", MPV_FORMAT_FLAG, &flag);
}

void MpvPlayer::Seek(int64_t ms) {
  if (!mpv_) return;
  char buf[64];
  ResetProgressThrottle(false);
  eof_emitted_.store(false, std::memory_order_relaxed);
  std::snprintf(buf, sizeof(buf), "%.3f", ms / 1000.0);
  const char* cmd[] = {"seek", buf, "absolute+exact", nullptr};
  mpv_command_async(mpv_, 0, cmd);
}

void MpvPlayer::SetVolume(double volume) {
  if (!mpv_) return;
  double v = std::max(0.0, std::min(1.0, volume)) * 100.0;
  mpv_set_property(mpv_, "volume", MPV_FORMAT_DOUBLE, &v);
}

void MpvPlayer::SetSpeed(double speed) {
  if (!mpv_) return;
  double s = std::max(0.1, std::min(4.0, speed));
  mpv_set_property(mpv_, "speed", MPV_FORMAT_DOUBLE, &s);
}

void MpvPlayer::SetAspectRatioMode(const std::string& mode) {
  if (!mpv_) return;
  int keep = 1;
  double panscan = 0.0;
  if (mode == "fill") {
    keep = 1;
    panscan = 1.0;
  } else if (mode == "stretch") {
    keep = 0;
    panscan = 0.0;
  } else {
    keep = 1;
    panscan = 0.0;
  }
  mpv_set_property(mpv_, "keepaspect", MPV_FORMAT_FLAG, &keep);
  mpv_set_property(mpv_, "panscan", MPV_FORMAT_DOUBLE, &panscan);
  render_pending_.store(true, std::memory_order_release);
}

void MpvPlayer::SetVideoViewSize(uint32_t width, uint32_t height) {
  view_w_.store(width, std::memory_order_release);
  view_h_.store(height, std::memory_order_release);
  render_pending_.store(true, std::memory_order_release);
}

void MpvPlayer::EmitBuffering() {
  if (!on_buffering_) return;
  const bool buffering = seeking_.load(std::memory_order_relaxed) ||
                         cache_paused_.load(std::memory_order_relaxed);
  on_buffering_(buffering);
}

void MpvPlayer::ResetProgressThrottle(bool reset_buffered) {
  std::lock_guard<std::mutex> lock(throttle_mutex_);
  has_emitted_position_ = false;
  last_emitted_position_ms_ = 0;
  last_position_emit_time_ = {};
  if (reset_buffered) {
    has_emitted_buffered_ = false;
    last_emitted_buffered_ms_ = -1;
    last_buffered_emit_time_ = {};
  }
}

void MpvPlayer::MaybeEmitPosition(int64_t pos_ms, bool force) {
  if (!on_position_ || pos_ms < 0) return;
  bool should_emit = false;
  {
    std::lock_guard<std::mutex> lock(throttle_mutex_);
    const auto now = std::chrono::steady_clock::now();
    if (force || !has_emitted_position_) {
      should_emit = true;
    } else {
      const auto elapsed_ms =
          std::chrono::duration_cast<std::chrono::milliseconds>(
              now - last_position_emit_time_)
              .count();
      const int64_t delta_ms = pos_ms - last_emitted_position_ms_;
      if (elapsed_ms >= 100 || delta_ms < 0 || delta_ms >= 500) {
        should_emit = true;
      }
    }
    if (should_emit) {
      has_emitted_position_ = true;
      last_emitted_position_ms_ = pos_ms;
      last_position_emit_time_ = now;
    }
  }
  if (should_emit) {
    on_position_(pos_ms);
  }
}

void MpvPlayer::EmitCurrentPositionForced() {
  if (!mpv_ || !on_position_) return;
  double pos_sec = 0.0;
  if (mpv_get_property(mpv_, "time-pos", MPV_FORMAT_DOUBLE, &pos_sec) >= 0 &&
      std::isfinite(pos_sec) && pos_sec >= 0.0) {
    MaybeEmitPosition(static_cast<int64_t>(std::llround(pos_sec * 1000.0)), true);
  }
}

void MpvPlayer::MaybeEmitBuffered(int64_t buffered_ms, bool force) {
  if (!on_buffered_ || buffered_ms < 0) return;
  bool should_emit = false;
  {
    std::lock_guard<std::mutex> lock(throttle_mutex_);
    const auto now = std::chrono::steady_clock::now();
    if (force || !has_emitted_buffered_) {
      should_emit = (buffered_ms != last_emitted_buffered_ms_);
    } else if (buffered_ms != last_emitted_buffered_ms_) {
      const auto elapsed_ms =
          std::chrono::duration_cast<std::chrono::milliseconds>(
              now - last_buffered_emit_time_)
              .count();
      if (elapsed_ms >= 200 || buffered_ms < last_emitted_buffered_ms_) {
        should_emit = true;
      }
    }
    if (should_emit) {
      has_emitted_buffered_ = true;
      last_emitted_buffered_ms_ = buffered_ms;
      last_buffered_emit_time_ = now;
    }
  }
  if (should_emit) {
    on_buffered_(buffered_ms);
  }
}

void MpvPlayer::Dispose() {
  ResetProgressThrottle(true);
  if (render_ctx_) {
    mpv_render_context_free(render_ctx_);
    render_ctx_ = nullptr;
  }
  if (mpv_) {
    mpv_set_wakeup_callback(mpv_, nullptr, nullptr);
    mpv_terminate_destroy(mpv_);
    mpv_ = nullptr;
  }
}

void MpvPlayer::DrainEvents() {
  if (!mpv_) return;
  for (;;) {
    mpv_event* ev = mpv_wait_event(mpv_, 0);
    if (!ev || ev->event_id == MPV_EVENT_NONE) break;
    HandleMpvEvent(ev);
  }
}

void MpvPlayer::HandleMpvEvent(mpv_event* ev) {
  switch (ev->event_id) {
    case MPV_EVENT_END_FILE: {
      auto* info = static_cast<mpv_event_end_file*>(ev->data);
      if (info && info->reason == MPV_END_FILE_REASON_EOF) {
        EmitCurrentPositionForced();
        if (!eof_emitted_.exchange(true, std::memory_order_relaxed) && on_completed_) {
          on_completed_();
        }
      } else if (info && info->reason == MPV_END_FILE_REASON_ERROR) {
        if (on_error_) on_error_(mpv_error_string(info->error));
      }
      break;
    }
    case MPV_EVENT_LOG_MESSAGE:
      break;
    case MPV_EVENT_VIDEO_RECONFIG: {
      render_pending_.store(true, std::memory_order_release);
      if (update_handler_) update_handler_();
      break;
    }
    case MPV_EVENT_FILE_LOADED:
    case MPV_EVENT_START_FILE:
    case MPV_EVENT_PLAYBACK_RESTART: {
      if (ev->event_id == MPV_EVENT_START_FILE) {
        ResetProgressThrottle(true);
        video_w_.store(0, std::memory_order_relaxed);
        video_h_.store(0, std::memory_order_relaxed);
        src_w_.store(0, std::memory_order_relaxed);
        src_h_.store(0, std::memory_order_relaxed);
      }
      if (ev->event_id == MPV_EVENT_FILE_LOADED && mpv_) {
        int64_t rotation = 0;
        mpv_get_property(mpv_, "current-tracks/video/demux-rotation", MPV_FORMAT_INT64,
                         &rotation);
        rotation = ((rotation % 360) + 360) % 360;
        const char* vf_value = "";
        switch (rotation) {
          case 90:
            vf_value = "lavfi=[transpose=clock]";
            break;
          case 180:
            vf_value = "lavfi=[hflip,vflip]";
            break;
          case 270:
            vf_value = "lavfi=[transpose=cclock]";
            break;
          default:
            vf_value = "";
            break;
        }
        const char* set_vf[] = {"set", "vf", vf_value, nullptr};
        mpv_command_async(mpv_, 0, set_vf);
      }
      if (ev->event_id == MPV_EVENT_PLAYBACK_RESTART) {
        EmitCurrentPositionForced();
      }
      if (mpv_ && on_playing_) {
        int paused = 0;
        if (mpv_get_property(mpv_, "pause", MPV_FORMAT_FLAG, &paused) >= 0) {
          on_playing_(paused == 0);
        }
      }
      if (mpv_ && on_buffering_) {
        int cache_paused = 0;
        int seeking = 0;
        if (mpv_get_property(mpv_, "paused-for-cache", MPV_FORMAT_FLAG, &cache_paused) >= 0) {
          cache_paused_.store(cache_paused != 0, std::memory_order_relaxed);
        }
        if (mpv_get_property(mpv_, "seeking", MPV_FORMAT_FLAG, &seeking) >= 0) {
          seeking_.store(seeking != 0, std::memory_order_relaxed);
        }
        EmitBuffering();
      }
      render_pending_.store(true, std::memory_order_release);
      if (update_handler_) update_handler_();
      break;
    }
    case MPV_EVENT_PROPERTY_CHANGE: {
      auto* prop = static_cast<mpv_event_property*>(ev->data);
      switch (ev->reply_userdata) {
        case kPropTimePos:
          if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
            double v = *static_cast<double*>(prop->data);
            if (std::isfinite(v) && v >= 0.0) {
              MaybeEmitPosition(static_cast<int64_t>(std::llround(v * 1000.0)), false);
            }
          }
          break;
        case kPropDuration:
          if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
            double v = *static_cast<double*>(prop->data);
            if (std::isfinite(v) && v >= 0.0) {
              if (on_duration_) on_duration_(static_cast<int64_t>(std::llround(v * 1000.0)));
            }
          }
          break;
        case kPropDemuxerCacheTime:
          if (prop->format == MPV_FORMAT_DOUBLE && prop->data) {
            double v = *static_cast<double*>(prop->data);
            if (std::isfinite(v) && v >= 0.0) {
              MaybeEmitBuffered(static_cast<int64_t>(std::llround(v * 1000.0)), false);
            }
          }
          break;
        case kPropPause:
          if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            int v = *static_cast<int*>(prop->data);
            if (on_playing_) on_playing_(v == 0);
            EmitCurrentPositionForced();
          }
          break;
        case kPropCache:
          if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            int v = *static_cast<int*>(prop->data);
            cache_paused_.store(v != 0, std::memory_order_relaxed);
            EmitBuffering();
          }
          break;
        case kPropSeeking:
          if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            int v = *static_cast<int*>(prop->data);
            seeking_.store(v != 0, std::memory_order_relaxed);
            EmitBuffering();
          }
          break;
        case kPropVideoWidth:
          if (prop->format == MPV_FORMAT_INT64 && prop->data) {
            video_w_.store(*static_cast<int64_t*>(prop->data));
            const int64_t w = video_w_.load();
            const int64_t h = video_h_.load();
            if (on_video_size_ && w > 0 && h > 0) {
              on_video_size_(w, h);
            }
          }
          break;
        case kPropVideoHeight:
          if (prop->format == MPV_FORMAT_INT64 && prop->data) {
            video_h_.store(*static_cast<int64_t*>(prop->data));
            const int64_t w = video_w_.load();
            const int64_t h = video_h_.load();
            if (on_video_size_ && w > 0 && h > 0) {
              on_video_size_(w, h);
            }
          }
          break;
        case kPropSrcWidth:
          if (prop->format == MPV_FORMAT_INT64 && prop->data) {
            src_w_.store(*static_cast<int64_t*>(prop->data));
            if (on_video_size_) {
              int64_t w = video_w_.load();
              int64_t h = video_h_.load();
              if (w <= 0) w = src_w_.load();
              if (h <= 0) h = src_h_.load();
              if (w > 0 && h > 0) on_video_size_(w, h);
            }
            render_pending_.store(true, std::memory_order_release);
            if (update_handler_) update_handler_();
          }
          break;
        case kPropSrcHeight:
          if (prop->format == MPV_FORMAT_INT64 && prop->data) {
            src_h_.store(*static_cast<int64_t*>(prop->data));
            if (on_video_size_) {
              int64_t w = video_w_.load();
              int64_t h = video_h_.load();
              if (w <= 0) w = src_w_.load();
              if (h <= 0) h = src_h_.load();
              if (w > 0 && h > 0) on_video_size_(w, h);
            }
            render_pending_.store(true, std::memory_order_release);
            if (update_handler_) update_handler_();
          }
          break;
        case kPropEof:
          if (prop->format == MPV_FORMAT_FLAG && prop->data) {
            int v = *static_cast<int*>(prop->data);
            if (v == 0) {
              eof_emitted_.store(false, std::memory_order_relaxed);
            } else {
              EmitCurrentPositionForced();
              if (!eof_emitted_.exchange(true, std::memory_order_relaxed) && on_completed_) {
                on_completed_();
              }
            }
          }
          break;
      }
      break;
    }
    case MPV_EVENT_SHUTDOWN:
    default:
      break;
  }
}

bool MpvPlayer::Render() {
  if (!render_ctx_) return false;
  if (!render_pending_.exchange(false, std::memory_order_acq_rel)) return false;

  int64_t w = static_cast<int64_t>(view_w_.load(std::memory_order_acquire));
  int64_t h = static_cast<int64_t>(view_h_.load(std::memory_order_acquire));
  if (w <= 0 || h <= 0) {
    w = video_w_.load();
    h = video_h_.load();
    if (w <= 0 || h <= 0) {
      w = src_w_.load();
      h = src_h_.load();
    }
  }
  if (w <= 0 || h <= 0) return false;

  constexpr int64_t kMaxDim = 1920;
  if (w > kMaxDim || h > kMaxDim) {
    double scale = std::min(static_cast<double>(kMaxDim) / static_cast<double>(w),
                            static_cast<double>(kMaxDim) / static_cast<double>(h));
    w = static_cast<int64_t>(w * scale);
    h = static_cast<int64_t>(h * scale);
    if (w <= 0) w = 1;
    if (h <= 0) h = 1;
  }

  w = (w / 2) * 2;
  h = (h / 2) * 2;
  if (w < 2) w = 2;
  if (h < 2) h = 2;

  return PerformRender(static_cast<uint32_t>(w), static_cast<uint32_t>(h));
}

bool MpvPlayer::PerformRender(uint32_t w, uint32_t h) {
  std::lock_guard<std::mutex> lock(sw_mutex_);
  size_t needed = static_cast<size_t>(w) * h * 4;
  if (sw_buffer_.size() < needed) sw_buffer_.resize(needed);

  int size[2] = {static_cast<int>(w), static_cast<int>(h)};
  const char* sw_format = "rgb0";
  int stride = static_cast<int>(w) * 4;
  void* ptr = sw_buffer_.data();
  mpv_render_param params[] = {
      {MPV_RENDER_PARAM_SW_SIZE, size},
      {MPV_RENDER_PARAM_SW_FORMAT, const_cast<char*>(sw_format)},
      {MPV_RENDER_PARAM_SW_STRIDE, &stride},
      {MPV_RENDER_PARAM_SW_POINTER, ptr},
      {MPV_RENDER_PARAM_INVALID, nullptr},
  };
  int rc = mpv_render_context_render(render_ctx_, params);
  if (rc < 0) {
    if (on_error_) {
      on_error_(std::string("mpv_render_context_render failed: ") + mpv_error_string(rc));
    }
    return false;
  }

  {
    uint32_t* p = reinterpret_cast<uint32_t*>(sw_buffer_.data());
    const size_t pixels = static_cast<size_t>(w) * h;
    constexpr uint32_t kAlphaMask = 0xFF000000u;
    for (size_t i = 0; i < pixels; ++i) p[i] |= kAlphaMask;
  }

  sw_w_.store(w, std::memory_order_release);
  sw_h_.store(h, std::memory_order_release);
  if (on_frame_) on_frame_(sw_buffer_.data(), w, h);
  return true;
}

const uint8_t* MpvPlayer::sw_buffer() { return sw_buffer_.data(); }

bool MpvPlayer::TakeSnapshot(std::vector<uint8_t>* out, std::string* error) {
  if (!mpv_) {
    if (error) *error = "player not initialized";
    return false;
  }
  std::string path = TempFilePath(".png");
  if (path.empty()) {
    if (error) *error = "failed to create temp file";
    return false;
  }
  const char* cmd[] = {"screenshot-to-file", path.c_str(), "video", nullptr};
  int rc = mpv_command(mpv_, cmd);
  if (rc < 0) {
    if (error) *error = mpv_error_string(rc);
    return false;
  }
  bool ok = ReadAllBytes(path, out);
  RemoveFileUtf8(path);
  if (!ok && error) *error = "failed to read snapshot file";
  return ok;
}

std::vector<CoverFrame> MpvPlayer::ExtractCovers(
    const std::string& url,
    int count,
    int candidates,
    double min_brightness,
    const std::string& output_dir,
    const std::map<std::string, std::string>& headers,
    std::string* error) {
  std::vector<CoverFrame> result;
  if (count <= 0) return result;
  if (candidates < count) candidates = count * 3;

  std::setlocale(LC_NUMERIC, "C");
  mpv_handle* h = mpv_create();
  if (!h) {
    if (error) *error = "mpv_create failed";
    return result;
  }
  struct Guard {
    mpv_handle* h;
    ~Guard() {
      if (h) mpv_terminate_destroy(h);
    }
  } guard{h};

  SetOptionString(h, "config", "no");
  SetOptionString(h, "terminal", "no");
  SetOptionString(h, "msg-level", "all=error");
  SetOptionString(h, "audio", "no");
  SetOptionString(h, "vo", "null");
  SetOptionString(h, "hwdec", "no");
  SetOptionString(h, "pause", "yes");
  SetOptionString(h, "keep-open", "yes");

  if (mpv_initialize(h) < 0) {
    if (error) *error = "mpv_initialize failed";
    return result;
  }

  ApplyHttpHeaders(h, headers);

  const char* load[] = {"loadfile", url.c_str(), "replace", nullptr};
  if (mpv_command(h, load) < 0) {
    if (error) *error = "loadfile failed";
    return result;
  }

  const auto deadline = std::chrono::steady_clock::now() + std::chrono::seconds(15);
  bool loaded = false;
  while (std::chrono::steady_clock::now() < deadline) {
    mpv_event* ev = mpv_wait_event(h, 0.2);
    if (!ev) continue;
    if (ev->event_id == MPV_EVENT_FILE_LOADED) {
      loaded = true;
      break;
    }
    if (ev->event_id == MPV_EVENT_END_FILE) break;
  }
  if (!loaded) {
    if (error) *error = "timeout waiting for file load";
    return result;
  }

  double duration = 0.0;
  if (mpv_get_property(h, "duration", MPV_FORMAT_DOUBLE, &duration) < 0 || duration <= 0.0) {
    if (error) *error = "could not read duration";
    return result;
  }

  int n = std::max(candidates, count);
  const double lower = duration * 0.05;
  const double upper = duration * 0.95;
  const double span = std::max(upper - lower, 0.1);
  auto hash_url = std::to_string(std::hash<std::string>{}(url));

  for (int i = 0; i < n && static_cast<int>(result.size()) < count; ++i) {
    double t = lower + span * (i + 0.5) / n;
    char tbuf[64];
    std::snprintf(tbuf, sizeof(tbuf), "%.3f", t);
    const char* seek[] = {"seek", tbuf, "absolute+exact", nullptr};
    if (mpv_command(h, seek) < 0) continue;

    const auto step_deadline = std::chrono::steady_clock::now() + std::chrono::seconds(3);
    while (std::chrono::steady_clock::now() < step_deadline) {
      mpv_event* ev = mpv_wait_event(h, 0.05);
      if (!ev) break;
      if (ev->event_id == MPV_EVENT_PLAYBACK_RESTART) break;
      if (ev->event_id == MPV_EVENT_NONE) break;
    }

    mpv_node result_node;
    std::memset(&result_node, 0, sizeof(result_node));
    const char* shot[] = {"screenshot-raw", "video", nullptr};
    int rc = mpv_command_ret(h, shot, &result_node);
    if (rc < 0) continue;

    uint32_t rw = 0, rh = 0, rstride = 0;
    const char* fmt = nullptr;
    const uint8_t* rdata = nullptr;
    size_t rdata_size = 0;
    if (result_node.format == MPV_FORMAT_NODE_MAP) {
      mpv_node_list* m = result_node.u.list;
      for (int k = 0; k < m->num; ++k) {
        const char* key = m->keys[k];
        mpv_node& v = m->values[k];
        if (std::strcmp(key, "w") == 0 && v.format == MPV_FORMAT_INT64) {
          rw = static_cast<uint32_t>(v.u.int64);
        } else if (std::strcmp(key, "h") == 0 && v.format == MPV_FORMAT_INT64) {
          rh = static_cast<uint32_t>(v.u.int64);
        } else if (std::strcmp(key, "stride") == 0 && v.format == MPV_FORMAT_INT64) {
          rstride = static_cast<uint32_t>(v.u.int64);
        } else if (std::strcmp(key, "format") == 0 && v.format == MPV_FORMAT_STRING) {
          fmt = v.u.string;
        } else if (std::strcmp(key, "data") == 0 && v.format == MPV_FORMAT_BYTE_ARRAY) {
          rdata = reinterpret_cast<const uint8_t*>(v.u.ba->data);
          rdata_size = v.u.ba->size;
        }
      }
    }

    double brightness = 0.0;
    if (rw > 0 && rh > 0 && rdata && rdata_size >= static_cast<size_t>(rh) * rstride) {
      bool rgb_order =
          (fmt && (std::strcmp(fmt, "rgb0") == 0 || std::strcmp(fmt, "rgba") == 0));
      brightness = AverageBrightness(rdata, rw, rh, rstride, 4, rgb_order);
    }

    mpv_free_node_contents(&result_node);
    if (brightness < min_brightness) continue;

    int64_t t_ms = static_cast<int64_t>(t * 1000);
    std::ostringstream name;
    name << output_dir;
    if (!output_dir.empty() && output_dir.back() != '/' && output_dir.back() != '\\') {
      name << '/';
    }
    name << "cover-" << hash_url << "-" << t_ms << ".png";
    std::string out_path = name.str();
    const char* save[] = {"screenshot-to-file", out_path.c_str(), "video", nullptr};
    if (mpv_command(h, save) < 0) continue;

    CoverFrame cf;
    cf.path = out_path;
    cf.position_ms = t_ms;
    cf.brightness = brightness;
    result.push_back(std::move(cf));
  }

  std::sort(result.begin(), result.end(),
            [](const CoverFrame& a, const CoverFrame& b) { return a.brightness > b.brightness; });
  if (static_cast<int>(result.size()) > count) result.resize(count);
  return result;
}

int64_t MpvPlayer::GetDurationMs(
    const std::string& url,
    int timeout_ms,
    const std::map<std::string, std::string>& headers,
    std::string* error) {
  if (url.empty()) {
    if (error) *error = "empty url";
    return 0;
  }

  std::setlocale(LC_NUMERIC, "C");
  mpv_handle* h = mpv_create();
  if (!h) {
    if (error) *error = "mpv_create failed";
    return 0;
  }
  struct Guard {
    mpv_handle* h;
    ~Guard() {
      if (h) mpv_terminate_destroy(h);
    }
  } guard{h};

  SetOptionString(h, "config", "no");
  SetOptionString(h, "terminal", "no");
  SetOptionString(h, "msg-level", "all=error");
  SetOptionString(h, "audio", "no");
  SetOptionString(h, "vid", "no");
  SetOptionString(h, "vo", "null");
  SetOptionString(h, "ao", "null");
  SetOptionString(h, "hwdec", "no");
  SetOptionString(h, "pause", "yes");
  SetOptionString(h, "keep-open", "yes");
  SetOptionString(h, "force-seekable", "yes");
  SetOptionString(h, "demuxer-lavf-probesize", "50000000");
  SetOptionString(h, "demuxer-lavf-analyzeduration", "10000000");

  if (mpv_initialize(h) < 0) {
    if (error) *error = "mpv_initialize failed";
    return 0;
  }

  ApplyHttpHeaders(h, headers);

  const char* load[] = {"loadfile", url.c_str(), "replace", nullptr};
  if (mpv_command(h, load) < 0) {
    if (error) *error = "loadfile failed";
    return 0;
  }

  const int wait_ms = timeout_ms > 0 ? timeout_ms : 15000;
  const auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(wait_ms);
  bool loaded = false;
  while (std::chrono::steady_clock::now() < deadline) {
    mpv_event* ev = mpv_wait_event(h, 0.2);
    if (!ev) continue;
    if (ev->event_id == MPV_EVENT_FILE_LOADED) {
      loaded = true;
      break;
    }
    if (ev->event_id == MPV_EVENT_END_FILE) break;
  }
  if (!loaded) {
    if (error) *error = "timeout waiting for file load";
    return 0;
  }

  double duration = 0.0;
  if (mpv_get_property(h, "duration", MPV_FORMAT_DOUBLE, &duration) < 0) {
    if (error) *error = "could not read duration";
    return 0;
  }
  if (!std::isfinite(duration) || duration <= 0.0) {
    if (error) *error = "non-finite duration";
    return 0;
  }
  return static_cast<int64_t>(duration * 1000.0);
}

}  // namespace xue_hua_navite_video_player
