#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLATFORM_BRIGHTNESS_CONTROLLER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLATFORM_BRIGHTNESS_CONTROLLER_H_

#include <glib.h>

#ifdef HAS_XRANDR
#include <X11/Xlib.h>
#include <X11/extensions/Xrandr.h>
#endif

namespace xue_hua_navite_video_player {

/// Linux 屏幕亮度控制器：优先通过 `/sys/class/backlight` 调节硬件背光，
/// 不可写时回退至 XRandR CRTC Gamma，并在释放时自动恢复原始亮度。
///
/// Linux display brightness controller preferring `/sys/class/backlight` sysfs
/// with optional XRandR CRTC gamma fallback and automatic restore on teardown.
class LinuxBrightnessController {
 public:
  /// 构造 Linux 亮度控制器。
  ///
  /// Constructs a `LinuxBrightnessController`.
  LinuxBrightnessController() = default;

  /// 析构时恢复已修改的背光/Gamma 亮度并释放路径内存。
  ///
  /// Restores saved brightness state and frees resources on destruction.
  ~LinuxBrightnessController();

  LinuxBrightnessController(const LinuxBrightnessController&) = delete;
  LinuxBrightnessController& operator=(const LinuxBrightnessController&) = delete;

  /// 读取当前背光亮度（`0.0..1.0`，不支持时返回 `1.0`）。
  ///
  /// Reads current display brightness in `[0.0, 1.0]`, defaulting to `1.0`.
  ///
  /// - Returns: 归一化亮度值（`0.0..1.0`）。Normalized brightness value (`0.0..1.0`).
  double GetBrightness();

  /// 设置屏幕亮度 `value`（钳制至 `0.0..1.0`），首次修改前保存原始亮度。
  ///
  /// Sets display brightness clamped to `[0.0, 1.0]`, saving the initial value once.
  ///
  /// - Parameter value: 目标亮度值（`0.0..1.0`）。Target brightness (`0.0..1.0`).
  void SetBrightness(double value);

  /// 恢复首次修改前保存的背光与 XRandR Gamma 状态。
  ///
  /// Restores saved backlight and XRandR gamma brightness.
  void Restore();

 private:
  bool EnsureBacklight();
#ifdef HAS_XRANDR
  bool RandrSetBrightness(double value);
  void RandrRestoreBrightness();
#endif

  gchar* backlight_path_ = nullptr;
  gint backlight_max_ = 0;
  gboolean backlight_saved_ = FALSE;
  gint saved_backlight_ = 0;
#ifdef HAS_XRANDR
  XRRCrtcGamma* saved_gamma_ = nullptr;
  RRCrtc saved_crtc_ = None;
#endif
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLATFORM_BRIGHTNESS_CONTROLLER_H_
