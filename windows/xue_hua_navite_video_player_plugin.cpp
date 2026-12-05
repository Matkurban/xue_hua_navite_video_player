#include "xue_hua_navite_video_player_plugin.h"

#include <algorithm>
#include <filesystem>
#include <utility>
#include <vector>

#include "platform/utf8_utils.h"

namespace xue_hua_navite_video_player {

namespace {

constexpr wchar_t kMessageWindowClass[] = L"FcvpMpvMessageWindow";
constexpr const char* kDesktopCacheUnsupportedMsg =
    "Native media cache is handled in Dart on Windows.";

std::string AspectModeToString(NativeAspectRatioMode mode) {
  switch (mode) {
    case NativeAspectRatioMode::kFill:
      return "fill";
    case NativeAspectRatioMode::kStretch:
      return "stretch";
    case NativeAspectRatioMode::kFit:
    default:
      return "fit";
  }
}

PlayerEventData MakeIntEvent(NativePlayerEventType kind, int64_t value) {
  PlayerEventData event(kind);
  event.set_int_value(value);
  return event;
}

PlayerEventData MakeBoolEvent(NativePlayerEventType kind, bool value) {
  PlayerEventData event(kind);
  event.set_bool_value(value);
  return event;
}

PlayerEventData MakeStringEvent(NativePlayerEventType kind, const std::string& message) {
  PlayerEventData event(kind);
  event.set_message(message);
  return event;
}

PlayerEventData MakeVideoSizeEvent(double width, double height) {
  PlayerEventData event(NativePlayerEventType::kVideoSize);
  event.set_width(width);
  event.set_height(height);
  return event;
}

PlayerEventData MakeCastStateEvent(NativeCastState state, const std::string& device_name) {
  PlayerEventData event(NativePlayerEventType::kCastState);
  event.set_cast_state(state);
  if (!device_name.empty()) {
    event.set_cast_device_name(device_name);
  }
  return event;
}

}  // namespace

void XueHuaNaviteVideoPlayerPlugin::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  auto plugin = std::make_unique<XueHuaNaviteVideoPlayerPlugin>(registrar);
  PlayerHostApi::SetUp(registrar->messenger(), plugin.get());
  registrar->AddPlugin(std::move(plugin));
}

XueHuaNaviteVideoPlayerPlugin::XueHuaNaviteVideoPlayerPlugin(
    flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar),
      flutter_api_(std::make_unique<PlayerFlutterApi>(registrar->messenger())),
      texture_holder_(registrar->texture_registrar()),
      brightness_controller_([this]() { return NativeWindow(); }),
      fullscreen_controller_(
          [this]() { return RootWindow(); },
          [this](bool fs) { NotifyWindowFullscreen(fs); }) {
  platform_thread_id_ = GetCurrentThreadId();

  WinRtCastController::HostCallbacks cast_cbs;
  cast_cbs.root_window = [this]() { return RootWindow(); };
  cast_cbs.run_on_ui = [this](std::function<void()> fn) { RunOnUiThread(std::move(fn)); };
  cast_cbs.emit_event = [this](PlayerEventData ev) { EmitPlayerEvent(std::move(ev)); };
  cast_cbs.pause_local_and_capture = [this]() -> std::pair<bool, int64_t> {
    if (player_) player_->Pause();
    return {local_playing_, last_local_position_ms_};
  };
  cast_cbs.restore_local_paused_at = [this](int64_t pos_ms) {
    last_local_position_ms_ = pos_ms;
    if (player_) {
      player_->Pause();
      if (pos_ms > 0) player_->Seek(pos_ms);
    }
  };
  cast_cbs.target_media_url = [this]() {
    return !current_cast_url_.empty() ? current_cast_url_ : current_url_;
  };
  cast_cbs.volume_and_speed = [this]() -> std::pair<double, double> {
    return {current_volume_, current_speed_};
  };
  cast_cbs.update_last_position = [this](int64_t pos_ms) { last_local_position_ms_ = pos_ms; };
  cast_controller_ = std::make_unique<WinRtCastController>(alive_, std::move(cast_cbs));

  WNDCLASSEXW wc = {};
  wc.cbSize = sizeof(wc);
  wc.lpfnWndProc = &XueHuaNaviteVideoPlayerPlugin::MessageProc;
  wc.hInstance = GetModuleHandle(nullptr);
  wc.lpszClassName = kMessageWindowClass;
  RegisterClassExW(&wc);
  message_window_ = CreateWindowExW(0, kMessageWindowClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE,
                                    nullptr, wc.hInstance, this);
  if (message_window_) {
    SetWindowLongPtrW(message_window_, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(this));
    SetTimer(message_window_, /*id=*/1, /*ms=*/100, nullptr);
  }
  if (registrar_) {
    window_proc_id_ = registrar_->RegisterTopLevelWindowProcDelegate(
        [this](HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) -> std::optional<LRESULT> {
          return fullscreen_controller_.OnTopLevelWindowProc(hwnd, message, wparam, lparam);
        });
  }
}

XueHuaNaviteVideoPlayerPlugin::~XueHuaNaviteVideoPlayerPlugin() {
  if (alive_) {
    alive_->store(false, std::memory_order_release);
  }
  if (registrar_ && registrar_->messenger()) {
    PlayerHostApi::SetUp(registrar_->messenger(), nullptr);
  }
  fullscreen_controller_.Restore();
  if (window_proc_id_ >= 0 && registrar_) {
    registrar_->UnregisterTopLevelWindowProcDelegate(window_proc_id_);
    window_proc_id_ = -1;
  }
  brightness_controller_.Restore();
  probe_worker_.JoinAll();
  DisposePlayer();
  {
    std::lock_guard<std::mutex> lock(ui_task_mutex_);
    shutting_down_ = true;
    pending_ui_tasks_.clear();
    ui_task_posted_ = false;
  }
  if (message_window_) {
    KillTimer(message_window_, 1);
    DestroyWindow(message_window_);
    message_window_ = nullptr;
  }
  flutter_api_.reset();
}

LRESULT CALLBACK XueHuaNaviteVideoPlayerPlugin::MessageProc(
    HWND hwnd,
    UINT msg,
    WPARAM w,
    LPARAM l) {
  auto* self =
      reinterpret_cast<XueHuaNaviteVideoPlayerPlugin*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
  if (!self) return DefWindowProcW(hwnd, msg, w, l);

  if (msg == kMsgDrain || msg == WM_TIMER) {
    self->drain_posted_.store(false, std::memory_order_release);
    if (self->cast_controller_ && self->cast_controller_->is_casting()) {
      self->cast_controller_->PollPlaybackStatus();
    } else if (self->player_) {
      self->player_->DrainEvents();
    }
    return 0;
  }

  if (msg == kMsgRunUiTasks) {
    self->DrainUiTasks();
    return 0;
  }

  return DefWindowProcW(hwnd, msg, w, l);
}

void XueHuaNaviteVideoPlayerPlugin::EnqueueUiTask(std::function<void()> task) {
  HWND hwnd = nullptr;
  {
    std::lock_guard<std::mutex> lock(ui_task_mutex_);
    if (shutting_down_ || (alive_ && !alive_->load(std::memory_order_acquire))) {
      return;
    }
    pending_ui_tasks_.push_back(std::move(task));
    hwnd = message_window_;
    if (!hwnd || ui_task_posted_) return;
    ui_task_posted_ = true;
  }
  if (!PostMessageW(hwnd, kMsgRunUiTasks, 0, 0)) {
    std::lock_guard<std::mutex> lock(ui_task_mutex_);
    ui_task_posted_ = false;
  }
}

void XueHuaNaviteVideoPlayerPlugin::DrainUiTasks() {
  if (draining_ui_tasks_) return;
  draining_ui_tasks_ = true;
  for (;;) {
    std::deque<std::function<void()>> batch;
    {
      std::lock_guard<std::mutex> lock(ui_task_mutex_);
      if (shutting_down_ || pending_ui_tasks_.empty()) {
        ui_task_posted_ = false;
        draining_ui_tasks_ = false;
        return;
      }
      batch.swap(pending_ui_tasks_);
      ui_task_posted_ = false;
    }
    for (auto& fn : batch) {
      if (fn && alive_ && alive_->load(std::memory_order_acquire)) {
        fn();
      }
    }
  }
}

void XueHuaNaviteVideoPlayerPlugin::RunOnUiThread(std::function<void()> task) {
  if (!alive_ || !alive_->load(std::memory_order_acquire)) return;
  if (GetCurrentThreadId() == platform_thread_id_ && !draining_ui_tasks_) {
    DrainUiTasks();
    bool queue_empty = false;
    {
      std::lock_guard<std::mutex> lock(ui_task_mutex_);
      queue_empty = pending_ui_tasks_.empty();
    }
    if (queue_empty && alive_->load(std::memory_order_acquire)) {
      task();
      return;
    }
  }
  EnqueueUiTask(std::move(task));
}

void XueHuaNaviteVideoPlayerPlugin::EmitPlayerEvent(PlayerEventData event) {
  auto alive = alive_;
  RunOnUiThread([this, alive, event = std::move(event)]() {
    if (!alive || !alive->load(std::memory_order_acquire) || !flutter_api_) return;
    flutter_api_->OnPlayerEvent(event, []() {}, [](const FlutterError&) {});
  });
}

void XueHuaNaviteVideoPlayerPlugin::EmitCastState(
    NativeCastState state,
    const std::string& device_name) {
  EmitPlayerEvent(MakeCastStateEvent(state, device_name));
}

void XueHuaNaviteVideoPlayerPlugin::NotifyWindowFullscreen(bool fullscreen) {
  auto alive = alive_;
  RunOnUiThread([this, alive, fullscreen]() {
    if (!alive || !alive->load(std::memory_order_acquire) || !flutter_api_) return;
    flutter_api_->OnWindowFullscreen(fullscreen, []() {}, [](const FlutterError&) {});
  });
}

HWND XueHuaNaviteVideoPlayerPlugin::NativeWindow() const {
  if (registrar_ && registrar_->GetView()) {
    return registrar_->GetView()->GetNativeWindow();
  }
  return nullptr;
}

HWND XueHuaNaviteVideoPlayerPlugin::RootWindow() const {
  HWND hwnd = NativeWindow();
  if (!hwnd) return nullptr;
  HWND root = GetAncestor(hwnd, GA_ROOT);
  return root ? root : hwnd;
}

void XueHuaNaviteVideoPlayerPlugin::RenderLoop() {
  while (!render_thread_stop_.load(std::memory_order_acquire)) {
    {
      std::unique_lock<std::mutex> lk(render_mutex_);
      render_cv_.wait(lk, [this] {
        return render_request_.load(std::memory_order_acquire) ||
               render_thread_stop_.load(std::memory_order_acquire);
      });
      if (render_thread_stop_.load(std::memory_order_acquire)) return;
      render_request_.store(false, std::memory_order_release);
    }
    if (player_ && player_->Render()) {
      texture_holder_.MarkFrameAvailable();
    }
  }
}

void XueHuaNaviteVideoPlayerPlugin::EnsurePlayer() {
  if (player_) return;
  auto p = std::make_shared<MpvPlayer>();
  std::string err;
  if (!p->Initialize(&err)) {
    EmitPlayerEvent(MakeStringEvent(NativePlayerEventType::kError, "mpv init failed: " + err));
    return;
  }
  HWND hwnd = message_window_;
  auto alive = alive_;
  p->SetWakeupHandler([this, hwnd, alive]() {
    if (!alive || !alive->load(std::memory_order_acquire) || !hwnd) return;
    bool expected = false;
    if (drain_posted_.compare_exchange_strong(expected, true)) {
      PostMessageW(hwnd, kMsgDrain, 0, 0);
    }
  });
  p->SetUpdateHandler([this, alive]() {
    if (!alive || !alive->load(std::memory_order_acquire)) return;
    render_request_.store(true, std::memory_order_release);
    render_cv_.notify_one();
  });
  p->SetOnPosition([this](int64_t ms) {
    if (cast_controller_ && cast_controller_->is_casting()) return;
    last_local_position_ms_ = ms;
    EmitPlayerEvent(MakeIntEvent(NativePlayerEventType::kPosition, ms));
  });
  p->SetOnBuffered([this](int64_t ms) {
    if (cast_controller_ && cast_controller_->is_casting()) return;
    EmitPlayerEvent(MakeIntEvent(NativePlayerEventType::kBuffered, ms));
  });
  p->SetOnDuration([this](int64_t ms) {
    if (cast_controller_ && cast_controller_->is_casting()) return;
    EmitPlayerEvent(MakeIntEvent(NativePlayerEventType::kDuration, ms));
  });
  p->SetOnPlaying([this](bool pl) {
    if (cast_controller_ && cast_controller_->is_casting()) return;
    local_playing_ = pl;
    EmitPlayerEvent(MakeBoolEvent(NativePlayerEventType::kPlaying, pl));
  });
  p->SetOnBuffering([this](bool b) {
    if (cast_controller_ && cast_controller_->is_casting()) return;
    EmitPlayerEvent(MakeBoolEvent(NativePlayerEventType::kBuffering, b));
  });
  p->SetOnCompleted([this]() {
    if (cast_controller_ && cast_controller_->is_casting()) return;
    EmitPlayerEvent(PlayerEventData(NativePlayerEventType::kCompleted));
  });
  p->SetOnError([this](const std::string& m) {
    if (cast_controller_ && cast_controller_->is_casting()) return;
    EmitPlayerEvent(MakeStringEvent(NativePlayerEventType::kError, m));
  });
  p->SetOnFrame([this](const uint8_t* rgba, uint32_t w, uint32_t h) {
    texture_holder_.UpdateFrame(rgba, w, h);
  });
  p->SetOnVideoSize([this](int64_t w, int64_t h) {
    if (w <= 0 || h <= 0) return;
    EmitPlayerEvent(MakeVideoSizeEvent(static_cast<double>(w), static_cast<double>(h)));
  });

  player_ = std::move(p);
  if (!render_thread_.joinable()) {
    render_thread_stop_.store(false, std::memory_order_release);
    render_thread_ = std::thread([this]() { RenderLoop(); });
  }
}

int64_t XueHuaNaviteVideoPlayerPlugin::CreateTextureIfNeeded() {
  EnsurePlayer();
  if (!player_) return -1;
  if (cast_controller_ && cast_controller_->is_casting()) {
    EmitCastState(NativeCastState::kConnected, cast_controller_->device_name());
  } else {
    EmitCastState(NativeCastState::kNotConnected);
  }
  return texture_holder_.EnsureRegistered();
}

void XueHuaNaviteVideoPlayerPlugin::DisposePlayer() {
  if (cast_controller_) {
    cast_controller_->Dispose();
  }
  if (render_thread_.joinable()) {
    render_thread_stop_.store(true, std::memory_order_release);
    render_cv_.notify_all();
    render_thread_.join();
  }
  player_.reset();
  texture_holder_.Reset();
}

// ---------------------------------------------------------------------------
// PlayerHostApi implementation
// ---------------------------------------------------------------------------

void XueHuaNaviteVideoPlayerPlugin::Create(std::function<void(ErrorOr<int64_t> reply)> result) {
  const int64_t id = CreateTextureIfNeeded();
  if (id < 0) {
    result(FlutterError("CREATE_FAIL", "Failed to initialize native player"));
    return;
  }
  result(id);
}

void XueHuaNaviteVideoPlayerPlugin::Open(
    const OpenMediaRequest& request,
    std::function<void(std::optional<FlutterError> reply)> result) {
  EnsurePlayer();
  current_cast_url_ = request.cast_url() ? *request.cast_url() : "";
  current_url_ = request.url();
  last_local_position_ms_ = 0;
  const auto headers = Utf8Utils::NormalizeHeaders(request.headers());
  if (player_ && !current_url_.empty()) {
    player_->Open(current_url_, headers);
    EmitPlayerEvent(MakeBoolEvent(NativePlayerEventType::kBuffering, true));
  }
  if (cast_controller_) {
    cast_controller_->OpenMediaIfActive(
        !current_cast_url_.empty() ? current_cast_url_ : current_url_);
  }
  result(std::nullopt);
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::Play() {
  if (cast_controller_ && cast_controller_->is_casting()) {
    cast_controller_->Play();
  } else if (player_) {
    player_->Play();
  }
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::Pause() {
  if (cast_controller_ && cast_controller_->is_casting()) {
    cast_controller_->Pause();
  } else if (player_) {
    player_->Pause();
  }
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::Seek(int64_t position_ms) {
  last_local_position_ms_ = position_ms;
  if (cast_controller_ && cast_controller_->is_casting()) {
    cast_controller_->Seek(position_ms);
  } else if (player_) {
    player_->Seek(position_ms);
  }
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::SetVolume(double volume) {
  current_volume_ = std::clamp(volume, 0.0, 1.0);
  if (player_) player_->SetVolume(current_volume_);
  if (cast_controller_) cast_controller_->SetVolume(current_volume_);
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::SetSpeed(double speed) {
  current_speed_ = speed;
  if (player_) player_->SetSpeed(current_speed_);
  if (cast_controller_) cast_controller_->SetSpeed(current_speed_);
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::SetAspectRatioMode(
    const NativeAspectRatioMode& mode) {
  EnsurePlayer();
  if (player_) player_->SetAspectRatioMode(AspectModeToString(mode));
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::SetVideoViewSize(
    double width,
    double height,
    double device_pixel_ratio) {
  EnsurePlayer();
  if (player_) {
    const double dpr = device_pixel_ratio <= 0.0 ? 1.0 : device_pixel_ratio;
    player_->SetVideoViewSize(static_cast<uint32_t>(width * dpr + 0.5),
                              static_cast<uint32_t>(height * dpr + 0.5));
  }
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::ShowCastPicker() {
  if (cast_controller_) cast_controller_->ShowPicker();
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::StopCasting() {
  if (cast_controller_) cast_controller_->StopCasting();
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::Dispose() {
  brightness_controller_.Restore();
  DisposePlayer();
  return std::nullopt;
}

ErrorOr<double> XueHuaNaviteVideoPlayerPlugin::GetBrightness() {
  return ErrorOr<double>(brightness_controller_.GetBrightness());
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::SetBrightness(double value) {
  brightness_controller_.SetBrightness(value);
  return std::nullopt;
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::SetWindowFullscreen(bool value) {
  fullscreen_controller_.SetFullscreen(value);
  return std::nullopt;
}

void XueHuaNaviteVideoPlayerPlugin::TakeSnapshot(
    std::function<void(ErrorOr<std::optional<SnapshotData>> reply)> result) {
  auto player = player_;
  if (!player) {
    result(FlutterError("NO_PLAYER", "Player not initialized"));
    return;
  }
  auto alive = alive_;
  probe_worker_.Launch(
      [this, alive, player = std::move(player), result = std::move(result)]() mutable {
        std::vector<uint8_t> bytes;
        std::string err;
        const bool ok = player->TakeSnapshot(&bytes, &err);
        RunOnUiThread([alive, ok, bytes = std::move(bytes), err = std::move(err),
                       result = std::move(result)]() mutable {
          if (!alive || !alive->load(std::memory_order_acquire)) return;
          if (ok) {
            SnapshotData data;
            data.set_bytes(std::move(bytes));
            result(std::optional<SnapshotData>(std::move(data)));
          } else {
            result(FlutterError("SNAPSHOT_FAIL", err));
          }
        });
      });
}

void XueHuaNaviteVideoPlayerPlugin::GetDuration(
    const DurationProbeRequest& request,
    std::function<void(ErrorOr<std::optional<int64_t>> reply)> result) {
  const std::string url = request.url();
  const int timeout_ms =
      request.timeout_ms() > 0 ? static_cast<int>(request.timeout_ms()) : 15000;
  const auto headers = Utf8Utils::NormalizeHeaders(request.headers());
  auto alive = alive_;
  probe_worker_.Launch(
      [this, alive, url, timeout_ms, headers, result = std::move(result)]() mutable {
        const int64_t duration_ms =
            url.empty() ? 0 : MpvPlayer::GetDurationMs(url, timeout_ms, headers);
        RunOnUiThread([alive, duration_ms, result = std::move(result)]() mutable {
          if (!alive || !alive->load(std::memory_order_acquire)) return;
          if (duration_ms > 0) {
            result(std::optional<int64_t>(duration_ms));
          } else {
            result(std::optional<int64_t>(std::nullopt));
          }
        });
      });
}

void XueHuaNaviteVideoPlayerPlugin::ExtractCovers(
    const CoverExtractRequest& request,
    std::function<void(ErrorOr<::flutter::EncodableList> reply)> result) {
  const std::string url = request.url();
  const int count = static_cast<int>(request.count());
  const int candidates = static_cast<int>(request.candidates());
  const double min_brightness = request.min_brightness();
  const auto headers = Utf8Utils::NormalizeHeaders(request.headers());
  std::string output_dir = request.output_dir();
  if (output_dir.empty()) {
    output_dir = Utf8Utils::DefaultCoverDir();
  } else {
    std::error_code ec;
    std::filesystem::create_directories(Utf8Utils::Utf8ToWide(output_dir), ec);
  }

  auto alive = alive_;
  probe_worker_.Launch([this, alive, url, count, candidates, min_brightness, output_dir, headers,
                        result = std::move(result)]() mutable {
    auto frames = MpvPlayer::ExtractCovers(
        url, count, candidates, min_brightness, output_dir, headers);
    ::flutter::EncodableList list;
    list.reserve(frames.size());
    for (const auto& f : frames) {
      list.emplace_back(
          ::flutter::CustomEncodableValue(CoverFrameData(f.path, f.position_ms, f.brightness)));
    }
    RunOnUiThread([alive, list = std::move(list), result = std::move(result)]() mutable {
      if (!alive || !alive->load(std::memory_order_acquire)) return;
      result(std::move(list));
    });
  });
}

void XueHuaNaviteVideoPlayerPlugin::ConfigureCache(
    const CacheConfigRequest& /*request*/,
    std::function<void(std::optional<FlutterError> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

void XueHuaNaviteVideoPlayerPlugin::Precache(
    const PrecacheRequest& /*request*/,
    std::function<void(std::optional<FlutterError> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::CancelPrecache(
    const std::string& /*cache_key*/) {
  return FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg);
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::CancelAllPrecaches() {
  return FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg);
}

void XueHuaNaviteVideoPlayerPlugin::IsCached(
    const CacheEntryRequest& /*request*/,
    std::function<void(ErrorOr<bool> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

void XueHuaNaviteVideoPlayerPlugin::GetCacheStatus(
    const CacheEntryRequest& /*request*/,
    std::function<void(ErrorOr<CacheStatusData> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

void XueHuaNaviteVideoPlayerPlugin::GetCacheSize(
    const std::string* /*cache_dir*/,
    std::function<void(ErrorOr<int64_t> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

void XueHuaNaviteVideoPlayerPlugin::RemoveCache(
    const CacheEntryRequest& /*request*/,
    std::function<void(std::optional<FlutterError> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

void XueHuaNaviteVideoPlayerPlugin::ClearCache(
    const std::string* /*cache_dir*/,
    std::function<void(std::optional<FlutterError> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

void XueHuaNaviteVideoPlayerPlugin::ClearExpiredCache(
    const std::string* /*cache_dir*/,
    std::function<void(ErrorOr<int64_t> reply)> result) {
  result(FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg));
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::PinCacheKey(
    const std::string& /*cache_key*/) {
  return FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg);
}

std::optional<FlutterError> XueHuaNaviteVideoPlayerPlugin::UnpinCacheKey(
    const std::string& /*cache_key*/) {
  return FlutterError("UNSUPPORTED", kDesktopCacheUnsupportedMsg);
}

}  // namespace xue_hua_navite_video_player
