#ifndef FLUTTER_PLUGIN_XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN_H_
#define FLUTTER_PLUGIN_XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <flutter/plugin_registrar_windows.h>
#include <flutter/texture_registrar.h>
#include <windows.h>

#include <atomic>
#include <condition_variable>
#include <deque>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>

#include "cast/winrt_cast_controller.h"
#include "platform/brightness_controller.h"
#include "platform/window_fullscreen_controller.h"
#include "player/mpv_player.h"
#include "player/pixel_buffer_texture.h"
#include "player_api.g.h"
#include "probe/media_probe_worker.h"

namespace xue_hua_navite_video_player {

/// Windows 插件主协调入口类：实现 `flutter::Plugin` 与 `PlayerHostApi`，
/// 将 `libmpv` 播放、像素纹理、WinRT 投屏、亮度、全屏与后台探测委托给模块化子组件。
///
/// Thin Windows plugin coordinator implementing `flutter::Plugin` and `PlayerHostApi`,
/// delegating `libmpv` playback, pixel-buffer textures, WinRT casting, monitor brightness,
/// borderless fullscreen, and background media probing to modular subdirectories.
class XueHuaNaviteVideoPlayerPlugin : public flutter::Plugin, public PlayerHostApi {
 public:
  /// 向 Flutter Windows 引擎注册插件并绑定 Pigeon `PlayerHostApi`。
  ///
  /// Registers the plugin with `registrar` and sets up the Pigeon `PlayerHostApi`.
  ///
  /// - Parameter registrar: Flutter Windows 插件注册器。Flutter Windows plugin registrar.
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  /// 构造 Windows 视频播放器插件实例。
  ///
  /// Constructs a `XueHuaNaviteVideoPlayerPlugin` bound to `registrar`.
  ///
  /// - Parameter registrar: Flutter Windows 插件注册器。Flutter Windows plugin registrar.
  explicit XueHuaNaviteVideoPlayerPlugin(flutter::PluginRegistrarWindows* registrar);

  /// 析构时恢复窗口全屏/亮度、等待后台工作线程并释放原生资源。
  ///
  /// Restores window/brightness state, joins workers, and disposes native resources.
  ~XueHuaNaviteVideoPlayerPlugin() override;

  XueHuaNaviteVideoPlayerPlugin(const XueHuaNaviteVideoPlayerPlugin&) = delete;
  XueHuaNaviteVideoPlayerPlugin& operator=(const XueHuaNaviteVideoPlayerPlugin&) = delete;

  // PlayerHostApi overrides
  void Create(std::function<void(ErrorOr<int64_t> reply)> result) override;
  void Open(
      const OpenMediaRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  std::optional<FlutterError> Play() override;
  std::optional<FlutterError> Pause() override;
  std::optional<FlutterError> Seek(int64_t position_ms) override;
  std::optional<FlutterError> SetVolume(double volume) override;
  std::optional<FlutterError> SetSpeed(double speed) override;
  std::optional<FlutterError> SetAspectRatioMode(const NativeAspectRatioMode& mode) override;
  std::optional<FlutterError> SetVideoViewSize(
      double width,
      double height,
      double device_pixel_ratio) override;
  std::optional<FlutterError> ShowCastPicker() override;
  std::optional<FlutterError> StopCasting() override;
  std::optional<FlutterError> Dispose() override;
  ErrorOr<double> GetBrightness() override;
  std::optional<FlutterError> SetBrightness(double value) override;
  std::optional<FlutterError> SetWindowFullscreen(bool value) override;
  void TakeSnapshot(
      std::function<void(ErrorOr<std::optional<SnapshotData>> reply)> result) override;
  void GetDuration(
      const DurationProbeRequest& request,
      std::function<void(ErrorOr<std::optional<int64_t>> reply)> result) override;
  void ExtractCovers(
      const CoverExtractRequest& request,
      std::function<void(ErrorOr<::flutter::EncodableList> reply)> result) override;
  void ConfigureCache(
      const CacheConfigRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void Precache(
      const PrecacheRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  std::optional<FlutterError> CancelPrecache(const std::string& cache_key) override;
  std::optional<FlutterError> CancelAllPrecaches() override;
  void IsCached(
      const CacheEntryRequest& request,
      std::function<void(ErrorOr<bool> reply)> result) override;
  void GetCacheStatus(
      const CacheEntryRequest& request,
      std::function<void(ErrorOr<CacheStatusData> reply)> result) override;
  void GetCacheSize(
      const std::string* cache_dir,
      std::function<void(ErrorOr<int64_t> reply)> result) override;
  void RemoveCache(
      const CacheEntryRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void ClearCache(
      const std::string* cache_dir,
      std::function<void(std::optional<FlutterError> reply)> result) override;
  void ClearExpiredCache(
      const std::string* cache_dir,
      std::function<void(ErrorOr<int64_t> reply)> result) override;
  std::optional<FlutterError> PinCacheKey(const std::string& cache_key) override;
  std::optional<FlutterError> UnpinCacheKey(const std::string& cache_key) override;

 private:
  void EnsurePlayer();
  int64_t CreateTextureIfNeeded();
  void DisposePlayer();

  void RunOnUiThread(std::function<void()> task);
  void EnqueueUiTask(std::function<void()> task);
  void DrainUiTasks();

  void EmitPlayerEvent(PlayerEventData event);
  void EmitCastState(NativeCastState state, const std::string& device_name = "");
  void NotifyWindowFullscreen(bool fullscreen);

  HWND NativeWindow() const;
  HWND RootWindow() const;
  void RenderLoop();
  static LRESULT CALLBACK MessageProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam);

  flutter::PluginRegistrarWindows* registrar_;
  std::unique_ptr<PlayerFlutterApi> flutter_api_;
  std::shared_ptr<std::atomic<bool>> alive_ = std::make_shared<std::atomic<bool>>(true);

  std::shared_ptr<MpvPlayer> player_;
  PixelBufferTextureHolder texture_holder_;
  std::unique_ptr<WinRtCastController> cast_controller_;
  BrightnessController brightness_controller_;
  WindowFullscreenController fullscreen_controller_;
  MediaProbeWorker probe_worker_;

  std::string current_url_;
  std::string current_cast_url_;
  int64_t last_local_position_ms_ = 0;
  bool local_playing_ = false;
  double current_volume_ = 1.0;
  double current_speed_ = 1.0;

  HWND message_window_ = nullptr;
  DWORD platform_thread_id_ = 0;
  std::atomic<bool> drain_posted_{false};

  std::mutex ui_task_mutex_;
  std::deque<std::function<void()>> pending_ui_tasks_;
  bool ui_task_posted_ = false;
  bool draining_ui_tasks_ = false;
  bool shutting_down_ = false;

  int window_proc_id_ = -1;

  std::thread render_thread_;
  std::mutex render_mutex_;
  std::condition_variable render_cv_;
  std::atomic<bool> render_request_{false};
  std::atomic<bool> render_thread_stop_{false};

  static constexpr UINT kMsgDrain = WM_USER + 1;
  static constexpr UINT kMsgRunUiTasks = WM_USER + 2;
};

}  // namespace xue_hua_navite_video_player

#endif  // FLUTTER_PLUGIN_XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN_H_
