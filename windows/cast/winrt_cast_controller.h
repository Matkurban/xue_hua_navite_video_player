#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_CAST_WINRT_CAST_CONTROLLER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_CAST_WINRT_CAST_CONTROLLER_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <atomic>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>

#include "player_api.g.h"

namespace xue_hua_navite_video_player {

/// Windows WinRT 无线投屏控制器（封装 `CastingDevicePicker`、`CastingConnection` 与
/// 远程 `MediaPlayer` 播放会话的生命周期、状态同步和进度轮询）。
///
/// Windows WinRT wireless casting controller encapsulating `CastingDevicePicker`,
/// `CastingConnection`, and remote `MediaPlayer` session management.
class WinRtCastController {
 public:
  /// 投屏控制器与宿主插件之间的回调依赖集合。
  ///
  /// Callback hooks connecting `WinRtCastController` with the host plugin.
  struct HostCallbacks {
    /// 获取顶层宿主窗口句柄。Returns the top-level host `HWND`.
    std::function<HWND()> root_window;
    /// 将任务投递至 UI 线程执行。Dispatches a task onto the platform UI thread.
    std::function<void(std::function<void()>)> run_on_ui;
    /// 上报播放器事件至 Flutter。Emits a `PlayerEventData` to Flutter.
    std::function<void(PlayerEventData)> emit_event;
    /// 投屏连接前暂停本地播放并返回当前是否正在播放与当前位置（毫秒）。
    /// Pauses local playback prior to casting and returns `(was_playing, position_ms)`.
    std::function<std::pair<bool, int64_t>()> pause_local_and_capture;
    /// 退出投屏后将本地播放器暂停并定位到指定位置（毫秒）。
    /// Pauses and seeks local playback to `position_ms` after disconnecting cast.
    std::function<void(int64_t)> restore_local_paused_at;
    /// 获取当前投屏目标 URL（优先 `cast_url`，否则 `url`）。
    /// Returns the preferred remote media URL for casting.
    std::function<std::string()> target_media_url;
    /// 获取当前音量与倍速 `(volume, speed)`。Returns `(volume, speed)`.
    std::function<std::pair<double, double>()> volume_and_speed;
    /// 同步投屏期间推进的播放位置回宿主。Updates host's last known position in ms.
    std::function<void(int64_t)> update_last_position;
  };

  /// 构造 WinRT 投屏控制器。
  ///
  /// Constructs a `WinRtCastController` bound to `alive` and `callbacks`.
  ///
  /// - Parameters:
  ///   - alive: 宿主存活标记原子指针。Host liveness atomic flag.
  ///   - callbacks: 宿主回调集合。Host callback hooks.
  WinRtCastController(
      std::shared_ptr<std::atomic<bool>> alive,
      HostCallbacks callbacks);

  /// 析构时安全断开投屏并注销全部 WinRT 事件令牌。
  ///
  /// Disconnects casting and revokes WinRT event tokens on destruction.
  ~WinRtCastController();

  WinRtCastController(const WinRtCastController&) = delete;
  WinRtCastController& operator=(const WinRtCastController&) = delete;

  /// 当前是否正处于活跃投屏状态。
  ///
  /// Returns `true` if a WinRT cast session is actively connected.
  bool is_casting() const;

  /// 返回当前连接的投屏设备名称（未连接时为空字符串）。
  ///
  /// Returns the friendly name of the connected cast device, or empty string.
  std::string device_name() const;

  /// 在宿主窗口弹出系统原生 WinRT 投屏设备选择器。
  ///
  /// Presents the native WinRT `CastingDevicePicker` anchored to the host window.
  void ShowPicker();

  /// 主动断开当前投屏连接并恢复本地暂停状态。
  ///
  /// Disconnects any active cast session and restores local paused playback state.
  void StopCasting();

  /// 若当前处于活跃投屏状态，则切换远程 `MediaPlayer` 播放源至 `url`。
  ///
  /// Switches the remote `MediaPlayer` source to `url` when actively casting.
  ///
  /// - Parameter url: 目标远程媒体地址。Target remote media URL.
  void OpenMediaIfActive(const std::string& url);

  /// 恢复远程投屏播放。Resumes remote cast playback.
  void Play();
  /// 暂停远程投屏播放。Pauses remote cast playback.
  void Pause();
  /// 跳转远程投屏播放位置至 `position_ms` 毫秒。Seeks remote cast playback to `position_ms`.
  void Seek(int64_t position_ms);
  /// 设置远程投屏音量（`0.0..1.0`）。Sets remote cast volume (`0.0..1.0`).
  void SetVolume(double volume);
  /// 设置远程投屏倍速。Sets remote cast playback rate.
  void SetSpeed(double speed);

  /// 定时轮询远程投屏进度与总时长并上报至 Flutter。
  ///
  /// Polls remote cast position and duration and emits corresponding player events.
  void PollPlaybackStatus();

  /// 释放投屏连接并注销全部 WinRT 事件订阅。
  ///
  /// Stops casting and revokes all registered WinRT event tokens.
  void Dispose();

 private:
  struct Impl;

  void EmitCastState(NativeCastState state, const std::string& name = "");

  std::shared_ptr<std::atomic<bool>> alive_;
  HostCallbacks callbacks_;
  std::shared_ptr<Impl> impl_;
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_CAST_WINRT_CAST_CONTROLLER_H_
