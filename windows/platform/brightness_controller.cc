#include "platform/brightness_controller.h"

#include <highlevelmonitorconfigurationapi.h>
#include <physicalmonitorenumerationapi.h>

#include <algorithm>
#include <vector>

namespace xue_hua_navite_video_player {

BrightnessController::BrightnessController(std::function<HWND()> hwnd_provider)
    : hwnd_provider_(std::move(hwnd_provider)) {}

template <typename Fn>
bool BrightnessController::WithPhysicalMonitor(Fn&& fn) {
  HWND hwnd = hwnd_provider_ ? hwnd_provider_() : nullptr;
  HMONITOR monitor = MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY);
  DWORD count = 0;
  if (!GetNumberOfPhysicalMonitorsFromHMONITOR(monitor, &count) || count == 0) {
    return false;
  }
  std::vector<PHYSICAL_MONITOR> monitors(count);
  if (!GetPhysicalMonitorsFromHMONITOR(monitor, count, monitors.data())) {
    return false;
  }
  const bool ok = fn(monitors[0].hPhysicalMonitor);
  DestroyPhysicalMonitors(count, monitors.data());
  return ok;
}

double BrightnessController::GetBrightness() {
  DWORD min_b = 0, cur_b = 0, max_b = 0;
  const bool ok = WithPhysicalMonitor([&](HANDLE mon) {
    return GetMonitorBrightness(mon, &min_b, &cur_b, &max_b) == TRUE;
  });
  if (!ok || max_b <= min_b) {
    return 1.0;
  }
  return static_cast<double>(cur_b - min_b) / static_cast<double>(max_b - min_b);
}

void BrightnessController::SetBrightness(double value) {
  DWORD min_b = 0, cur_b = 0, max_b = 0;
  const bool queried = WithPhysicalMonitor([&](HANDLE mon) {
    return GetMonitorBrightness(mon, &min_b, &cur_b, &max_b) == TRUE;
  });
  if (!queried || max_b <= min_b) {
    return;
  }
  if (!brightness_saved_) {
    saved_brightness_ = cur_b;
    brightness_saved_ = true;
  }
  const double clamped = std::clamp(value, 0.0, 1.0);
  const DWORD target = min_b + static_cast<DWORD>((max_b - min_b) * clamped + 0.5);
  WithPhysicalMonitor([&](HANDLE mon) { return SetMonitorBrightness(mon, target) == TRUE; });
}

void BrightnessController::Restore() {
  if (!brightness_saved_) return;
  brightness_saved_ = false;
  const DWORD target = saved_brightness_;
  WithPhysicalMonitor([&](HANDLE mon) { return SetMonitorBrightness(mon, target) == TRUE; });
}

}  // namespace xue_hua_navite_video_player
