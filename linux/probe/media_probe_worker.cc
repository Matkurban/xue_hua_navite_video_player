#include "probe/media_probe_worker.h"

#include <gio/gio.h>

#include <vector>

namespace xue_hua_navite_video_player {

namespace {

std::string TrimWhitespace(const std::string& s) {
  const auto first = s.find_first_not_of(" \t\r\n");
  if (first == std::string::npos) return {};
  const auto last = s.find_last_not_of(" \t\r\n");
  return s.substr(first, last - first + 1);
}

struct DurationJob {
  std::string url;
  int timeout_ms = 15000;
  std::map<std::string, std::string> headers;
};

struct CoversJob {
  std::string url;
  int count = 5;
  int candidates = 15;
  double min_brightness = 0.08;
  std::string output_dir;
  std::map<std::string, std::string> headers;
};

struct SnapshotJob {
  std::shared_ptr<MpvPlayer> player;
};

struct SnapshotResult {
  bool ok = false;
  std::vector<uint8_t> bytes;
  std::string error;
};

void DurationJobThread(GTask* task, gpointer, gpointer task_data, GCancellable*) {
  auto* job = static_cast<DurationJob*>(task_data);
  int64_t ms = 0;
  if (!job->url.empty()) {
    ms = MpvPlayer::GetDurationMs(job->url, job->timeout_ms, job->headers);
  }
  g_task_return_int(task, static_cast<gssize>(ms));
}

void DurationJobDone(GObject*, GAsyncResult* res, gpointer user_data) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle) handle =
      XUE_HUA_NAVITE_VIDEO_PLAYER_PLAYER_HOST_API_RESPONSE_HANDLE(user_data);
  const gssize ms = g_task_propagate_int(G_TASK(res), nullptr);
  if (ms > 0) {
    int64_t value = static_cast<int64_t>(ms);
    xue_hua_navite_video_player_player_host_api_respond_get_duration(handle, &value);
  } else {
    xue_hua_navite_video_player_player_host_api_respond_get_duration(handle, nullptr);
  }
}

void CoversJobThread(GTask* task, gpointer, gpointer task_data, GCancellable*) {
  auto* job = static_cast<CoversJob*>(task_data);
  auto* frames = new std::vector<CoverFrame>(MpvPlayer::ExtractCovers(
      job->url, job->count, job->candidates, job->min_brightness, job->output_dir,
      job->headers));
  g_task_return_pointer(task, frames, [](gpointer p) {
    delete static_cast<std::vector<CoverFrame>*>(p);
  });
}

void CoversJobDone(GObject*, GAsyncResult* res, gpointer user_data) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle) handle =
      XUE_HUA_NAVITE_VIDEO_PLAYER_PLAYER_HOST_API_RESPONSE_HANDLE(user_data);
  auto* frames =
      static_cast<std::vector<CoverFrame>*>(g_task_propagate_pointer(G_TASK(res), nullptr));
  g_autoptr(FlValue) list = fl_value_new_list();
  if (frames) {
    for (const auto& f : *frames) {
      g_autoptr(XueHuaNaviteVideoPlayerCoverFrameData) item =
          xue_hua_navite_video_player_cover_frame_data_new(f.path.c_str(), f.position_ms,
                                                           f.brightness);
      fl_value_append_take(
          list, fl_value_new_custom_object(xue_hua_navite_video_player_cover_frame_data_type_id,
                                           G_OBJECT(item)));
    }
    delete frames;
  }
  xue_hua_navite_video_player_player_host_api_respond_extract_covers(handle, list);
}

void SnapshotJobThread(GTask* task, gpointer, gpointer task_data, GCancellable*) {
  auto* job = static_cast<SnapshotJob*>(task_data);
  auto* result = new SnapshotResult();
  if (job->player) {
    result->ok = job->player->TakeSnapshot(&result->bytes, &result->error);
  } else {
    result->error = "Player not initialized";
  }
  g_task_return_pointer(task, result, [](gpointer p) { delete static_cast<SnapshotResult*>(p); });
}

void SnapshotJobDone(GObject*, GAsyncResult* res, gpointer user_data) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle) handle =
      XUE_HUA_NAVITE_VIDEO_PLAYER_PLAYER_HOST_API_RESPONSE_HANDLE(user_data);
  auto* out = static_cast<SnapshotResult*>(g_task_propagate_pointer(G_TASK(res), nullptr));
  if (out && out->ok) {
    g_autoptr(XueHuaNaviteVideoPlayerSnapshotData) snapshot =
        xue_hua_navite_video_player_snapshot_data_new(out->bytes.data(), out->bytes.size(),
                                                      nullptr);
    xue_hua_navite_video_player_player_host_api_respond_take_snapshot(handle, snapshot);
  } else {
    const gchar* msg =
        (out && !out->error.empty()) ? out->error.c_str() : "Failed to capture snapshot";
    xue_hua_navite_video_player_player_host_api_respond_error_take_snapshot(
        handle, "SNAPSHOT_FAIL", msg, nullptr);
  }
  delete out;
}

}  // namespace

std::map<std::string, std::string> LinuxMediaProbeWorker::ExtractHeaders(FlValue* raw_headers) {
  std::map<std::string, std::string> out;
  if (!raw_headers || fl_value_get_type(raw_headers) != FL_VALUE_TYPE_MAP) {
    return out;
  }
  const size_t len = fl_value_get_length(raw_headers);
  for (size_t i = 0; i < len; ++i) {
    FlValue* k = fl_value_get_map_key(raw_headers, i);
    FlValue* v = fl_value_get_map_value(raw_headers, i);
    if (!k || !v) continue;
    if (fl_value_get_type(k) != FL_VALUE_TYPE_STRING ||
        fl_value_get_type(v) != FL_VALUE_TYPE_STRING) {
      continue;
    }
    const gchar* ks = fl_value_get_string(k);
    const gchar* vs = fl_value_get_string(v);
    if (!ks || !vs) continue;
    const std::string trimmed = TrimWhitespace(ks);
    if (!trimmed.empty()) {
      out[trimmed] = vs;
    }
  }
  return out;
}

std::string LinuxMediaProbeWorker::DefaultCoverDir() {
  const gchar* tmp = g_get_tmp_dir();
  g_autofree gchar* dir = g_build_filename(tmp, "xue_hua_navite_video_player", "covers", nullptr);
  g_mkdir_with_parents(dir, 0700);
  return dir ? std::string(dir) : std::string();
}

void LinuxMediaProbeWorker::DispatchSnapshot(
    std::shared_ptr<MpvPlayer> player,
    XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle) {
  auto* job = new SnapshotJob{std::move(player)};
  g_autoptr(GTask) task =
      g_task_new(nullptr, nullptr, SnapshotJobDone, g_object_ref(response_handle));
  g_task_set_task_data(task, job, [](gpointer p) { delete static_cast<SnapshotJob*>(p); });
  g_task_run_in_thread(task, SnapshotJobThread);
}

void LinuxMediaProbeWorker::DispatchGetDuration(
    XueHuaNaviteVideoPlayerDurationProbeRequest* request,
    XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle) {
  const gchar* raw_url = xue_hua_navite_video_player_duration_probe_request_get_url(request);
  const int64_t raw_timeout =
      xue_hua_navite_video_player_duration_probe_request_get_timeout_ms(request);
  FlValue* raw_headers = xue_hua_navite_video_player_duration_probe_request_get_headers(request);
  const int timeout_ms = raw_timeout > 0 ? static_cast<int>(raw_timeout) : 15000;
  auto* job = new DurationJob{
      raw_url ? raw_url : "",
      timeout_ms,
      ExtractHeaders(raw_headers),
  };
  g_autoptr(GTask) task =
      g_task_new(nullptr, nullptr, DurationJobDone, g_object_ref(response_handle));
  g_task_set_task_data(task, job, [](gpointer p) { delete static_cast<DurationJob*>(p); });
  g_task_run_in_thread(task, DurationJobThread);
}

void LinuxMediaProbeWorker::DispatchExtractCovers(
    XueHuaNaviteVideoPlayerCoverExtractRequest* request,
    XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle) {
  const gchar* raw_url = xue_hua_navite_video_player_cover_extract_request_get_url(request);
  const int count =
      static_cast<int>(xue_hua_navite_video_player_cover_extract_request_get_count(request));
  const int candidates =
      static_cast<int>(xue_hua_navite_video_player_cover_extract_request_get_candidates(request));
  const double min_brightness =
      xue_hua_navite_video_player_cover_extract_request_get_min_brightness(request);
  const gchar* raw_dir = xue_hua_navite_video_player_cover_extract_request_get_output_dir(request);
  FlValue* raw_headers = xue_hua_navite_video_player_cover_extract_request_get_headers(request);

  std::string output_dir = raw_dir ? raw_dir : "";
  if (output_dir.empty()) {
    output_dir = DefaultCoverDir();
  } else {
    g_mkdir_with_parents(output_dir.c_str(), 0700);
  }

  auto* job = new CoversJob{
      raw_url ? raw_url : "",
      count,
      candidates,
      min_brightness,
      output_dir,
      ExtractHeaders(raw_headers),
  };
  g_autoptr(GTask) task =
      g_task_new(nullptr, nullptr, CoversJobDone, g_object_ref(response_handle));
  g_task_set_task_data(task, job, [](gpointer p) { delete static_cast<CoversJob*>(p); });
  g_task_run_in_thread(task, CoversJobThread);
}

}  // namespace xue_hua_navite_video_player
