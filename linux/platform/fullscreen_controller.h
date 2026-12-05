#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLATFORM_FULLSCREEN_CONTROLLER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLATFORM_FULLSCREEN_CONTROLLER_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

#include <functional>

namespace xue_hua_navite_video_player {

/// Linux GTK 窗口全屏状态控制器：管理 `gtk_window_fullscreen` / `gtk_window_unfullscreen`
/// 以及 `window-state-event` 信号监听与解绑。
///
/// Linux GTK window fullscreen controller managing fullscreen toggles and
/// `window-state-event` signal notifications.
class LinuxFullscreenController {
 public:
  /// 构造 GTK 窗口全屏控制器。
  ///
  /// Constructs a `LinuxFullscreenController`.
  ///
  /// - Parameters:
  ///   - window_provider: 获取宿主 `GtkWindow*` 的回调。Provider returning the host `GtkWindow*`.
  ///   - on_fullscreen_changed: 全屏状态变更回调。Callback invoked when fullscreen state changes.
  LinuxFullscreenController(
      std::function<GtkWindow*()> window_provider,
      std::function<void(bool)> on_fullscreen_changed);

  /// 析构时退出全屏并断开 GTK 信号监听。
  ///
  /// Unfullscreens and disconnects GTK signal handlers on destruction.
  ~LinuxFullscreenController();

  LinuxFullscreenController(const LinuxFullscreenController&) = delete;
  LinuxFullscreenController& operator=(const LinuxFullscreenController&) = delete;

  /// 绑定宿主窗口的 `window-state-event` 信号（幂等）。
  ///
  /// Connects the `window-state-event` signal on the host window (idempotent).
  void BindWindowState();

  /// 进入或退出 GTK 窗口全屏模式。
  ///
  /// Enters or exits GTK window fullscreen mode.
  ///
  /// - Parameter enable: `true` 进入全屏，`false` 退出全屏。Whether to enter fullscreen.
  void SetFullscreen(bool enable);

  /// 退出全屏并断开信号监听。
  ///
  /// Restores windowed state and disconnects the `window-state-event` handler.
  void RestoreAndDisconnect();

 private:
  static gboolean OnWindowStateEvent(GtkWidget* widget,
                                     GdkEventWindowState* event,
                                     gpointer user_data);

  std::function<GtkWindow*()> window_provider_;
  std::function<void(bool)> on_fullscreen_changed_;
  gulong window_state_handler_id_ = 0;
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLATFORM_FULLSCREEN_CONTROLLER_H_
