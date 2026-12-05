#include "platform/window_fullscreen_controller.h"

#include <cmath>

namespace xue_hua_navite_video_player {

namespace {

bool RectsAlmostEqual(const RECT& a, const RECT& b, int slop = 2) {
  return std::abs(a.left - b.left) <= slop && std::abs(a.top - b.top) <= slop &&
         std::abs(a.right - b.right) <= slop && std::abs(a.bottom - b.bottom) <= slop;
}

bool IsBorderlessMonitorFullscreen(HWND hwnd) {
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mi)) {
    return false;
  }
  RECT wr{};
  if (!GetWindowRect(hwnd, &wr)) return false;
  const LONG_PTR style = GetWindowLongPtrW(hwnd, GWL_STYLE);
  const bool no_caption = (style & WS_CAPTION) == 0;
  return no_caption && RectsAlmostEqual(wr, mi.rcMonitor);
}

}  // namespace

WindowFullscreenController::WindowFullscreenController(
    std::function<HWND()> root_window_provider,
    std::function<void(bool)> on_fullscreen_changed)
    : root_window_provider_(std::move(root_window_provider)),
      on_fullscreen_changed_(std::move(on_fullscreen_changed)) {}

void WindowFullscreenController::Restore() {
  HWND hwnd = root_window_provider_ ? root_window_provider_() : nullptr;
  if (!window_state_saved_ || !hwnd) {
    window_fullscreen_ = false;
    window_state_saved_ = false;
    return;
  }
  SetWindowLongPtrW(hwnd, GWL_STYLE, saved_style_);
  SetWindowLongPtrW(hwnd, GWL_EXSTYLE, saved_ex_style_);
  SetWindowPlacement(hwnd, &saved_placement_);
  SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
  window_fullscreen_ = false;
  window_state_saved_ = false;
}

void WindowFullscreenController::SetFullscreen(bool enable) {
  HWND hwnd = root_window_provider_ ? root_window_provider_() : nullptr;
  if (!hwnd) return;

  applying_window_fullscreen_ = true;
  if (enable) {
    if (!window_fullscreen_) {
      saved_placement_.length = sizeof(WINDOWPLACEMENT);
      GetWindowPlacement(hwnd, &saved_placement_);
      saved_style_ = GetWindowLongPtrW(hwnd, GWL_STYLE);
      saved_ex_style_ = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
      window_state_saved_ = true;

      MONITORINFO mi{};
      mi.cbSize = sizeof(mi);
      GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &mi);

      SetWindowLongPtrW(
          hwnd, GWL_STYLE,
          saved_style_ & ~(WS_CAPTION | WS_THICKFRAME | WS_SYSMENU | WS_MAXIMIZEBOX |
                           WS_MINIMIZEBOX));
      SetWindowLongPtrW(
          hwnd, GWL_EXSTYLE,
          saved_ex_style_ &
              ~(WS_EX_DLGMODALFRAME | WS_EX_WINDOWEDGE | WS_EX_CLIENTEDGE | WS_EX_STATICEDGE));
      SetWindowPos(hwnd, HWND_TOP, mi.rcMonitor.left, mi.rcMonitor.top,
                   mi.rcMonitor.right - mi.rcMonitor.left, mi.rcMonitor.bottom - mi.rcMonitor.top,
                   SWP_FRAMECHANGED | SWP_NOOWNERZORDER);
      window_fullscreen_ = true;
    }
  } else {
    Restore();
  }
  applying_window_fullscreen_ = false;
}

void WindowFullscreenController::CheckWindowFullscreenLost() {
  if (applying_window_fullscreen_ || !window_fullscreen_) return;
  HWND hwnd = root_window_provider_ ? root_window_provider_() : nullptr;
  if (!hwnd) return;
  if (IsBorderlessMonitorFullscreen(hwnd)) return;
  applying_window_fullscreen_ = true;
  Restore();
  applying_window_fullscreen_ = false;
  if (on_fullscreen_changed_) {
    on_fullscreen_changed_(false);
  }
}

std::optional<LRESULT> WindowFullscreenController::OnTopLevelWindowProc(
    HWND /*hwnd*/,
    UINT message,
    WPARAM /*wparam*/,
    LPARAM /*lparam*/) {
  if (applying_window_fullscreen_ || !window_fullscreen_) {
    return std::nullopt;
  }
  if (message == WM_WINDOWPOSCHANGED || message == WM_SIZE || message == WM_EXITSIZEMOVE) {
    CheckWindowFullscreenLost();
  }
  return std::nullopt;
}

}  // namespace xue_hua_navite_video_player
