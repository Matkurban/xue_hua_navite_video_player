#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_BRIGHTNESS_CONTROLLER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_BRIGHTNESS_CONTROLLER_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif

#include <windows.h>

#include <functional>

namespace xue_hua_navite_video_player {

/// Windows 物理显示器亮度控制器（通过 DDC/CI `GetMonitorBrightness` / `SetMonitorBrightness`
/// 实现亮度调节，并在释放时自动恢复初始亮度）。
///
/// Windows physical monitor brightness controller via DDC/CI APIs with automatic
/// save-and-restore on teardown.
class BrightnessController {
 public:
  /// 构造显示器亮度控制器。
  ///
  /// Constructs a `BrightnessController` using `hwnd_provider` to locate the active monitor.
  ///
  /// - Parameter hwnd_provider: 返回宿主原生窗口句柄的回调。Callback returning the host `HWND`.
  explicit BrightnessController(std::function<HWND()> hwnd_provider);

  /// 读取当前物理显示器亮度（`0.0..1.0`，不支持 DDC/CI 时返回 `1.0`）。
  ///
  /// Reads the current monitor brightness in `[0.0, 1.0]`, falling back to `1.0`.
  ///
  /// - Returns: 归一化亮度值（`0.0..1.0`）。Normalized brightness value (`0.0..1.0`).
  double GetBrightness();

  /// 设置当前物理显示器亮度（钳制在 `0.0..1.0`），首次调节前保存原始值。
  ///
  /// Sets the monitor brightness clamped to `[0.0, 1.0]`, saving the initial value once.
  ///
  /// - Parameter value: 目标亮度值（`0.0..1.0`）。Target brightness value (`0.0..1.0`).
  void SetBrightness(double value);

  /// 恢复首次调节前保存的物理显示器亮度。
  ///
  /// Restores the saved monitor brightness if it was previously modified.
  void Restore();

 private:
  template <typename Fn>
  bool WithPhysicalMonitor(Fn&& fn);

  std::function<HWND()> hwnd_provider_;
  bool brightness_saved_ = false;
  DWORD saved_brightness_ = 0;
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLATFORM_BRIGHTNESS_CONTROLLER_H_
