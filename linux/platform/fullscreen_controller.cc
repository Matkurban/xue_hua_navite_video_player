#include "platform/fullscreen_controller.h"

namespace xue_hua_navite_video_player {

LinuxFullscreenController::LinuxFullscreenController(
    std::function<GtkWindow*()> window_provider,
    std::function<void(bool)> on_fullscreen_changed)
    : window_provider_(std::move(window_provider)),
      on_fullscreen_changed_(std::move(on_fullscreen_changed)) {}

LinuxFullscreenController::~LinuxFullscreenController() {
  RestoreAndDisconnect();
}

gboolean LinuxFullscreenController::OnWindowStateEvent(GtkWidget* /*widget*/,
                                                       GdkEventWindowState* event,
                                                       gpointer user_data) {
  auto* self = static_cast<LinuxFullscreenController*>(user_data);
  if (!self || (event->changed_mask & GDK_WINDOW_STATE_FULLSCREEN) == 0) {
    return FALSE;
  }
  const bool fs = (event->new_window_state & GDK_WINDOW_STATE_FULLSCREEN) != 0;
  if (self->on_fullscreen_changed_) {
    self->on_fullscreen_changed_(fs);
  }
  return FALSE;
}

void LinuxFullscreenController::BindWindowState() {
  if (window_state_handler_id_ != 0) return;
  GtkWindow* window = window_provider_ ? window_provider_() : nullptr;
  if (!window) return;
  window_state_handler_id_ = g_signal_connect(
      window, "window-state-event", G_CALLBACK(&LinuxFullscreenController::OnWindowStateEvent),
      this);
}

void LinuxFullscreenController::SetFullscreen(bool enable) {
  BindWindowState();
  GtkWindow* window = window_provider_ ? window_provider_() : nullptr;
  if (!window) return;
  if (enable) {
    gtk_window_fullscreen(window);
  } else {
    gtk_window_unfullscreen(window);
  }
}

void LinuxFullscreenController::RestoreAndDisconnect() {
  GtkWindow* window = window_provider_ ? window_provider_() : nullptr;
  if (window) {
    gtk_window_unfullscreen(window);
    if (window_state_handler_id_ != 0) {
      g_signal_handler_disconnect(window, window_state_handler_id_);
    }
  }
  window_state_handler_id_ = 0;
}

}  // namespace xue_hua_navite_video_player
