#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_WINDOW_FULLSCREEN_CONTROLLER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_WINDOW_FULLSCREEN_CONTROLLER_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <functional>
#include <optional>

namespace xue_hua_navite_video_player {

/// Windows 原生无边框全屏窗口控制器：保存/恢复窗口样式与 `WINDOWPLACEMENT`，
/// 并监听顶层窗口消息以在外部操作退出全屏时回调 Flutter。
///
/// Windows borderless fullscreen window controller saving/restoring window style and
/// placement, and detecting external fullscreen exits via top-level window messages.
class WindowFullscreenController {
 public:
  /// 构造窗口全屏控制器。
  ///
  /// Constructs a `WindowFullscreenController`.
  ///
  /// - Parameters:
  ///   - root_window_provider: 返回顶层宿主窗口句柄的回调。Provider for top-level `HWND`.
  ///   - on_fullscreen_changed: 外部导致全屏状态变化时的通知回调。Callback on external change.
  WindowFullscreenController(
      std::function<HWND()> root_window_provider,
      std::function<void(bool)> on_fullscreen_changed);

  /// 进入或退出无边框全屏模式。
  ///
  /// Enters or exits borderless monitor fullscreen mode.
  ///
  /// - Parameter enable: `true` 进入全屏，`false` 恢复窗口化。Whether to enable fullscreen.
  void SetFullscreen(bool enable);

  /// 若处于全屏状态则恢复保存的窗口样式与位置。
  ///
  /// Restores the saved window style and placement if currently fullscreen.
  void Restore();

  /// 处理顶层窗口消息，用于检测外部快捷键或系统行为退出全屏。
  ///
  /// Handles top-level window messages to detect external exit from fullscreen mode.
  ///
  /// - Parameters:
  ///   - hwnd: 窗口句柄。Window handle.
  ///   - message: Win32 消息 ID。Win32 message identifier.
  ///   - wparam: WPARAM 参数。WPARAM argument.
  ///   - lparam: LPARAM 参数。LPARAM argument.
  /// - Returns: 始终返回 `std::nullopt` 以透传消息。Always returns `std::nullopt`.
  std::optional<LRESULT> OnTopLevelWindowProc(
      HWND hwnd,
      UINT message,
      WPARAM wparam,
      LPARAM lparam);

 private:
  void CheckWindowFullscreenLost();

  std::function<HWND()> root_window_provider_;
  std::function<void(bool)> on_fullscreen_changed_;
  bool window_fullscreen_ = false;
  bool applying_window_fullscreen_ = false;
  bool window_state_saved_ = false;
  WINDOWPLACEMENT saved_placement_{};
  LONG_PTR saved_style_ = 0;
  LONG_PTR saved_ex_style_ = 0;
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_WINDOW_FULLSCREEN_CONTROLLER_H_
