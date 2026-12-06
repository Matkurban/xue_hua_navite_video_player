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

  /// 创建原生 libmpv 播放器与像素缓冲纹理，返回注册纹理 ID。
  /// Creates the native libmpv player and pixel-buffer texture, returning its texture ID.
  /// - Parameter result: 返回纹理 ID 或错误的异步回调。Async reply callback.
  void Create(std::function<void(ErrorOr<int64_t> reply)> result) override;

  /// 打开媒体源（支持自定义 HTTP 请求头与独立投屏 URL）。
  /// Opens a media source with optional custom HTTP headers and cast URL.
  /// - Parameters:
  ///   - request: 媒体打开请求参数。Media open request.
  ///   - result: 完成回调。Completion callback.
  void Open(
      const OpenMediaRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;

  /// 开始或恢复播放。Starts or resumes playback.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> Play() override;

  /// 暂停播放。Pauses playback.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> Pause() override;

  /// 跳转至指定毫秒位置。Seeks playback to `position_ms`.
  /// - Parameter position_ms: 目标位置（毫秒）。Target position in milliseconds.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> Seek(int64_t position_ms) override;

  /// 设置音量（`0.0..1.0`）。Sets playback volume in `[0.0, 1.0]`.
  /// - Parameter volume: 音量系数。Volume multiplier.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> SetVolume(double volume) override;

  /// 设置播放倍速。Sets playback speed multiplier.
  /// - Parameter speed: 倍速系数。Speed multiplier.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> SetSpeed(double speed) override;

  /// 设置画面宽高比适应模式。Sets the video aspect-ratio resize mode.
  /// - Parameter mode: 目标适应模式。Target `NativeAspectRatioMode`.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> SetAspectRatioMode(const NativeAspectRatioMode& mode) override;

  /// 同步 Flutter 视图逻辑尺寸与像素密度以调整渲染缓冲分辨率。
  /// Reports Flutter viewport size and DPR to resize the software render buffer.
  /// - Parameters:
  ///   - width: 逻辑宽度。Logical width.
  ///   - height: 逻辑高度。Logical height.
  ///   - device_pixel_ratio: 设备像素比。Device pixel ratio.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> SetVideoViewSize(
      double width,
      double height,
      double device_pixel_ratio) override;

  /// 弹出 Windows 系统原生无线投屏设备选择器。Shows the native Windows Casting device picker.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> ShowCastPicker() override;

  /// 停止当前无线投屏会话并恢复本地播放。Stops casting and returns playback locally.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> StopCasting() override;

  /// 释放播放器、像素纹理与投屏会话资源。Disposes player, texture, and cast resources.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> Dispose() override;

  /// 读取当前显示器屏幕亮度（`0.0..1.0`）。Reads monitor brightness in `[0.0, 1.0]`.
  /// - Returns: 当前亮度值或错误。Brightness value or error.
  ErrorOr<double> GetBrightness() override;

  /// 设置显示器屏幕亮度（`0.0..1.0`）。Sets monitor brightness in `[0.0, 1.0]`.
  /// - Parameter value: 目标亮度值。Target brightness.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> SetBrightness(double value) override;

  /// 切换桌面窗口无边框全屏状态。Toggles borderless window fullscreen mode.
  /// - Parameter value: 是否进入全屏。Whether fullscreen is enabled.
  /// - Returns: 失败时返回 `FlutterError`，成功返回 `std::nullopt`。Error or `std::nullopt`.
  std::optional<FlutterError> SetWindowFullscreen(bool value) override;

  /// 截取当前播放帧为 PNG 图像字节。Captures the current playback frame as PNG bytes.
  /// - Parameter result: 返回 `SnapshotData` 的异步回调。Async reply callback.
  void TakeSnapshot(
      std::function<void(ErrorOr<std::optional<SnapshotData>> reply)> result) override;

  /// 在后台工作线程探测媒体总时长（毫秒）。Probes media duration in milliseconds off-thread.
  /// - Parameters:
  ///   - request: 时长探测请求。Duration probe request.
  ///   - result: 返回时长或 `std::nullopt` 的异步回调。Async reply callback.
  void GetDuration(
      const DurationProbeRequest& request,
      std::function<void(ErrorOr<std::optional<int64_t>> reply)> result) override;

  /// 在后台工作线程抽取多个候选封面帧。Extracts candidate cover frames off-thread.
  /// - Parameters:
  ///   - request: 封面抽帧请求。Cover extraction request.
  ///   - result: 返回封面帧列表的异步回调。Async reply callback.
  void ExtractCovers(
      const CoverExtractRequest& request,
      std::function<void(ErrorOr<::flutter::EncodableList> reply)> result) override;

  /// 缓存配置占位实现（Windows 端由 Dart 回环分片引擎托管）。
  /// No-op cache config stub (managed by Dart loopback segmented engine on Windows).
  /// - Parameters:
  ///   - request: 缓存配置请求。Cache config request.
  ///   - result: 完成回调。Completion callback.
  void ConfigureCache(
      const CacheConfigRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;

  /// 预加载占位实现（Windows 端由 Dart 引擎托管）。
  /// No-op precache stub (managed by Dart engine on Windows).
  /// - Parameters:
  ///   - request: 预加载请求。Precache request.
  ///   - result: 完成回调。Completion callback.
  void Precache(
      const PrecacheRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;

  /// 取消单源预加载占位实现。No-op single precache cancel stub.
  /// - Parameter cache_key: 缓存键。Cache key.
  /// - Returns: `std::nullopt`。`std::nullopt`.
  std::optional<FlutterError> CancelPrecache(const std::string& cache_key) override;

  /// 取消全部预加载占位实现。No-op cancel-all precaches stub.
  /// - Returns: `std::nullopt`。`std::nullopt`.
  std::optional<FlutterError> CancelAllPrecaches() override;

  /// 缓存命中查询占位实现。No-op cache hit query stub.
  /// - Parameters:
  ///   - request: 缓存条目查询请求。Cache entry request.
  ///   - result: 返回 `false` 的回调。Reply callback.
  void IsCached(
      const CacheEntryRequest& request,
      std::function<void(ErrorOr<bool> reply)> result) override;

  /// 缓存详细状态查询占位实现。No-op cache status query stub.
  /// - Parameters:
  ///   - request: 缓存条目查询请求。Cache entry request.
  ///   - result: 返回 `NOT_CACHED` 的回调。Reply callback.
  void GetCacheStatus(
      const CacheEntryRequest& request,
      std::function<void(ErrorOr<CacheStatusData> reply)> result) override;

  /// 缓存体积查询占位实现。No-op cache size query stub.
  /// - Parameters:
  ///   - cache_dir: 可选缓存目录路径。Optional cache directory path.
  ///   - result: 返回 `0` 的回调。Reply callback.
  void GetCacheSize(
      const std::string* cache_dir,
      std::function<void(ErrorOr<int64_t> reply)> result) override;

  /// 删除单源缓存占位实现。No-op single cache removal stub.
  /// - Parameters:
  ///   - request: 缓存条目删除请求。Cache entry request.
  ///   - result: 完成回调。Completion callback.
  void RemoveCache(
      const CacheEntryRequest& request,
      std::function<void(std::optional<FlutterError> reply)> result) override;

  /// 清空缓存占位实现。No-op clear-cache stub.
  /// - Parameters:
  ///   - cache_dir: 可选缓存目录路径。Optional cache directory path.
  ///   - result: 完成回调。Completion callback.
  void ClearCache(
      const std::string* cache_dir,
      std::function<void(std::optional<FlutterError> reply)> result) override;

  /// 清理过期缓存占位实现。No-op clear-expired-cache stub.
  /// - Parameters:
  ///   - cache_dir: 可选缓存目录路径。Optional cache directory path.
  ///   - result: 返回 `0` 的回调。Reply callback.
  void ClearExpiredCache(
      const std::string* cache_dir,
      std::function<void(ErrorOr<int64_t> reply)> result) override;

  /// 固定缓存键占位实现。No-op pin cache key stub.
  /// - Parameter cache_key: 缓存键。Cache key.
  /// - Returns: `std::nullopt`。`std::nullopt`.
  std::optional<FlutterError> PinCacheKey(const std::string& cache_key) override;

  /// 解除缓存键固定占位实现。No-op unpin cache key stub.
  /// - Parameter cache_key: 缓存键。Cache key.
  /// - Returns: `std::nullopt`。`std::nullopt`.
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
