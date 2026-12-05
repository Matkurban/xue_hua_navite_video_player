#include "platform/brightness_controller.h"

#include <unistd.h>

#include <cstdio>
#include <cstring>

namespace xue_hua_navite_video_player {

namespace {

bool ReadIntFile(const char* path, int* out) {
  FILE* file = std::fopen(path, "r");
  if (!file) return false;
  int value = 0;
  const bool ok = std::fscanf(file, "%d", &value) == 1;
  std::fclose(file);
  if (ok) *out = value;
  return ok;
}

bool WriteIntFile(const char* path, int value) {
  FILE* file = std::fopen(path, "w");
  if (!file) return false;
  const int written = std::fprintf(file, "%d", value);
  std::fclose(file);
  return written > 0;
}

}  // namespace

LinuxBrightnessController::~LinuxBrightnessController() {
  Restore();
  g_clear_pointer(&backlight_path_, g_free);
}

bool LinuxBrightnessController::EnsureBacklight() {
  if (backlight_path_ && backlight_max_ > 0) return true;
  GDir* dir = g_dir_open("/sys/class/backlight", 0, nullptr);
  if (!dir) return false;
  const gchar* name = nullptr;
  int best_max = -1;
  gchar* best_path = nullptr;
  while ((name = g_dir_read_name(dir))) {
    g_autofree gchar* max_path =
        g_build_filename("/sys/class/backlight", name, "max_brightness", nullptr);
    g_autofree gchar* br_path =
        g_build_filename("/sys/class/backlight", name, "brightness", nullptr);
    int max_value = 0;
    if (!ReadIntFile(max_path, &max_value) || max_value <= 0) continue;
    if (access(br_path, W_OK) != 0) continue;
    if (max_value > best_max) {
      best_max = max_value;
      g_free(best_path);
      best_path = g_strdup(br_path);
    }
  }
  g_dir_close(dir);
  if (!best_path) return false;
  backlight_path_ = best_path;
  backlight_max_ = best_max;
  return true;
}

#ifdef HAS_XRANDR
bool LinuxBrightnessController::RandrSetBrightness(double value) {
  Display* dpy = XOpenDisplay(nullptr);
  if (!dpy) return false;
  const int screen = DefaultScreen(dpy);
  const Window root = RootWindow(dpy, screen);
  XRRScreenResources* res = XRRGetScreenResourcesCurrent(dpy, root);
  if (!res) {
    XCloseDisplay(dpy);
    return false;
  }
  RRCrtc crtc = None;
  for (int i = 0; i < res->noutput; i++) {
    XRROutputInfo* info = XRRGetOutputInfo(dpy, res, res->outputs[i]);
    if (!info) continue;
    if (info->connection == RR_Connected && info->crtc != None) {
      crtc = info->crtc;
      XRRFreeOutputInfo(info);
      break;
    }
    XRRFreeOutputInfo(info);
  }
  if (crtc == None) {
    XRRFreeScreenResources(res);
    XCloseDisplay(dpy);
    return false;
  }
  XRRCrtcGamma* gamma = XRRGetCrtcGamma(dpy, crtc);
  if (!gamma) {
    XRRFreeScreenResources(res);
    XCloseDisplay(dpy);
    return false;
  }
  if (!saved_gamma_) {
    saved_gamma_ = XRRAllocGamma(gamma->size);
    if (saved_gamma_) {
      std::memcpy(saved_gamma_->red, gamma->red,
                  static_cast<size_t>(gamma->size) * sizeof(unsigned short));
      std::memcpy(saved_gamma_->green, gamma->green,
                  static_cast<size_t>(gamma->size) * sizeof(unsigned short));
      std::memcpy(saved_gamma_->blue, gamma->blue,
                  static_cast<size_t>(gamma->size) * sizeof(unsigned short));
      saved_crtc_ = crtc;
    }
  }
  XRRCrtcGamma* src = saved_gamma_ ? saved_gamma_ : gamma;
  XRRCrtcGamma* next = XRRAllocGamma(src->size);
  bool ok = false;
  const double clamped = value < 0 ? 0 : (value > 1 ? 1 : value);
  if (next) {
    for (int i = 0; i < src->size; i++) {
      next->red[i] = static_cast<unsigned short>(src->red[i] * clamped + 0.5);
      next->green[i] = static_cast<unsigned short>(src->green[i] * clamped + 0.5);
      next->blue[i] = static_cast<unsigned short>(src->blue[i] * clamped + 0.5);
    }
    XRRSetCrtcGamma(dpy, crtc, next);
    XRRFreeGamma(next);
    ok = true;
  }
  XRRFreeGamma(gamma);
  XRRFreeScreenResources(res);
  XCloseDisplay(dpy);
  return ok;
}

void LinuxBrightnessController::RandrRestoreBrightness() {
  if (!saved_gamma_) return;
  Display* dpy = XOpenDisplay(nullptr);
  if (dpy) {
    XRRSetCrtcGamma(dpy, saved_crtc_, saved_gamma_);
    XCloseDisplay(dpy);
  }
  XRRFreeGamma(saved_gamma_);
  saved_gamma_ = nullptr;
  saved_crtc_ = None;
}
#endif

double LinuxBrightnessController::GetBrightness() {
  if (EnsureBacklight()) {
    int current = 0;
    if (ReadIntFile(backlight_path_, &current) && backlight_max_ > 0) {
      return static_cast<double>(current) / static_cast<double>(backlight_max_);
    }
  }
  return 1.0;
}

void LinuxBrightnessController::SetBrightness(double value) {
  const double clamped = value < 0 ? 0 : (value > 1 ? 1 : value);
  if (EnsureBacklight()) {
    int original = 0;
    const bool have_original = ReadIntFile(backlight_path_, &original);
    const int target = static_cast<int>(backlight_max_ * clamped + 0.5);
    if (WriteIntFile(backlight_path_, target)) {
      if (!backlight_saved_ && have_original) {
        saved_backlight_ = original;
        backlight_saved_ = TRUE;
      }
      return;
    }
  }
#ifdef HAS_XRANDR
  RandrSetBrightness(clamped);
#endif
}

void LinuxBrightnessController::Restore() {
  if (backlight_saved_ && backlight_path_) {
    WriteIntFile(backlight_path_, saved_backlight_);
    backlight_saved_ = FALSE;
  }
#ifdef HAS_XRANDR
  RandrRestoreBrightness();
#endif
}

}  // namespace xue_hua_navite_video_player
