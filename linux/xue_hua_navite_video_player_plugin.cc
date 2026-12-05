/// Linux 插件主协调入口：基于 `libmpv` + `VideoTexture` + Pigeon GObject IPC，
/// 将纹理、亮度、GTK 全屏与后台探测委托给模块化子目录组件。
///
/// Thin Linux plugin coordinator implementing Pigeon `PlayerHostApi` vtable and
/// delegating `VideoTexture`, brightness, GTK fullscreen, and async media probing
/// to modular subdirectories.

#include "include/xue_hua_navite_video_player/xue_hua_navite_video_player_plugin.h"

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

#include <atomic>
#include <clocale>
#include <cstring>
#include <memory>
#include <string>

#include "platform/brightness_controller.h"
#include "platform/fullscreen_controller.h"
#include "player/mpv_player.h"
#include "player/video_texture.h"
#include "player_api.g.h"
#include "probe/media_probe_worker.h"
#include "xue_hua_navite_video_player_plugin_private.h"

using xue_hua_navite_video_player::LinuxBrightnessController;
using xue_hua_navite_video_player::LinuxFullscreenController;
using xue_hua_navite_video_player::LinuxMediaProbeWorker;
using xue_hua_navite_video_player::MpvPlayer;

static constexpr const gchar* kLinuxCacheUnsupportedMsg =
    "Native media cache is handled in Dart on Linux.";

namespace {

struct PluginAsyncState {
  std::atomic<bool> plugin_alive{true};
  std::atomic<bool> drain_posted{false};
  std::atomic<bool> render_posted{false};
};

struct IdlePayload {
  XueHuaNaviteVideoPlayerPlugin* self;
  std::shared_ptr<PluginAsyncState> state;
};

void destroy_idle_payload(gpointer data) {
  delete static_cast<IdlePayload*>(data);
}

}  // namespace

#define XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(obj)                                     \
  (G_TYPE_CHECK_INSTANCE_CAST((obj), xue_hua_navite_video_player_plugin_get_type(), \
                              XueHuaNaviteVideoPlayerPlugin))

struct _XueHuaNaviteVideoPlayerPlugin {
  GObject parent_instance;
  FlTextureRegistrar* texture_registrar;
  XueHuaNaviteVideoPlayerPlayerFlutterApi* flutter_api;
  VideoTexture* texture;
  int64_t texture_id;
  std::shared_ptr<MpvPlayer>* player;
  std::shared_ptr<PluginAsyncState>* async_state;
  LinuxBrightnessController* brightness_controller;
  LinuxFullscreenController* fullscreen_controller;
  guint drain_timer_id;
  gboolean disposed;
  FlPluginRegistrar* registrar;
};

G_DEFINE_TYPE(XueHuaNaviteVideoPlayerPlugin,
              xue_hua_navite_video_player_plugin,
              g_object_get_type())

const gchar* xue_hua_navite_video_player_aspect_ratio_mode_to_string(
    XueHuaNaviteVideoPlayerNativeAspectRatioMode mode) {
  switch (mode) {
    case XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_ASPECT_RATIO_MODE_FILL:
      return "fill";
    case XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_ASPECT_RATIO_MODE_STRETCH:
      return "stretch";
    case XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_ASPECT_RATIO_MODE_FIT:
    default:
      return "fit";
  }
}

static void on_player_event_complete(GObject* source_object,
                                     GAsyncResult* result,
                                     gpointer /*user_data*/) {
  auto* api = XUE_HUA_NAVITE_VIDEO_PLAYER_PLAYER_FLUTTER_API(source_object);
  g_autoptr(GError) error = nullptr;
  g_autoptr(XueHuaNaviteVideoPlayerPlayerFlutterApiOnPlayerEventResponse) resp =
      xue_hua_navite_video_player_player_flutter_api_on_player_event_finish(api, result, &error);
  (void)resp;
}

static void on_window_fullscreen_complete(GObject* source_object,
                                          GAsyncResult* result,
                                          gpointer /*user_data*/) {
  auto* api = XUE_HUA_NAVITE_VIDEO_PLAYER_PLAYER_FLUTTER_API(source_object);
  g_autoptr(GError) error = nullptr;
  g_autoptr(XueHuaNaviteVideoPlayerPlayerFlutterApiOnWindowFullscreenResponse) resp =
      xue_hua_navite_video_player_player_flutter_api_on_window_fullscreen_finish(api, result,
                                                                                 &error);
  (void)resp;
}

static void emit_player_event(XueHuaNaviteVideoPlayerPlugin* self,
                              XueHuaNaviteVideoPlayerPlayerEventData* event) {
  if (!self->flutter_api || !self->async_state ||
      !(*self->async_state)->plugin_alive.load(std::memory_order_acquire)) {
    return;
  }
  xue_hua_navite_video_player_player_flutter_api_on_player_event(
      self->flutter_api, event, nullptr, on_player_event_complete, nullptr);
}

static void emit_int_event(XueHuaNaviteVideoPlayerPlugin* self,
                           XueHuaNaviteVideoPlayerNativePlayerEventType kind,
                           int64_t value) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerEventData) event =
      xue_hua_navite_video_player_player_event_data_new(kind, &value, nullptr, nullptr, nullptr,
                                                        nullptr, nullptr, nullptr, nullptr);
  emit_player_event(self, event);
}

static void emit_bool_event(XueHuaNaviteVideoPlayerPlugin* self,
                            XueHuaNaviteVideoPlayerNativePlayerEventType kind,
                            gboolean value) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerEventData) event =
      xue_hua_navite_video_player_player_event_data_new(kind, nullptr, &value, nullptr, nullptr,
                                                        nullptr, nullptr, nullptr, nullptr);
  emit_player_event(self, event);
}

static void emit_simple_event(XueHuaNaviteVideoPlayerPlugin* self,
                              XueHuaNaviteVideoPlayerNativePlayerEventType kind) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerEventData) event =
      xue_hua_navite_video_player_player_event_data_new(kind, nullptr, nullptr, nullptr, nullptr,
                                                        nullptr, nullptr, nullptr, nullptr);
  emit_player_event(self, event);
}

static void emit_str_event(XueHuaNaviteVideoPlayerPlugin* self,
                           XueHuaNaviteVideoPlayerNativePlayerEventType kind,
                           const gchar* msg) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerEventData) event =
      xue_hua_navite_video_player_player_event_data_new(kind, nullptr, nullptr, msg, nullptr,
                                                        nullptr, nullptr, nullptr, nullptr);
  emit_player_event(self, event);
}

static void emit_video_size_event(XueHuaNaviteVideoPlayerPlugin* self,
                                  double width,
                                  double height) {
  g_autoptr(XueHuaNaviteVideoPlayerPlayerEventData) event =
      xue_hua_navite_video_player_player_event_data_new(
          XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_VIDEO_SIZE, nullptr, nullptr,
          nullptr, &width, &height, nullptr, nullptr, nullptr);
  emit_player_event(self, event);
}

static void send_cast_state(XueHuaNaviteVideoPlayerPlugin* self,
                            XueHuaNaviteVideoPlayerNativeCastState state,
                            const gchar* device_name) {
  const gchar* safe_name = (device_name && strlen(device_name) > 0) ? device_name : nullptr;
  g_autoptr(XueHuaNaviteVideoPlayerPlayerEventData) event =
      xue_hua_navite_video_player_player_event_data_new(
          XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_CAST_STATE, nullptr, nullptr,
          nullptr, nullptr, nullptr, nullptr, &state, safe_name);
  emit_player_event(self, event);
}

static GtkWindow* plugin_window(XueHuaNaviteVideoPlayerPlugin* self) {
  if (!self->registrar) return nullptr;
  FlView* view = fl_plugin_registrar_get_view(self->registrar);
  if (!view) return nullptr;
  GtkWidget* toplevel = gtk_widget_get_toplevel(GTK_WIDGET(view));
  if (!GTK_IS_WINDOW(toplevel)) return nullptr;
  return GTK_WINDOW(toplevel);
}

static void plugin_notify_window_fullscreen(XueHuaNaviteVideoPlayerPlugin* self,
                                            gboolean fullscreen) {
  if (!self->flutter_api || !self->async_state ||
      !(*self->async_state)->plugin_alive.load(std::memory_order_acquire)) {
    return;
  }
  xue_hua_navite_video_player_player_flutter_api_on_window_fullscreen(
      self->flutter_api, fullscreen, nullptr, on_window_fullscreen_complete, nullptr);
}

static gboolean drain_events_cb(gpointer user_data) {
  auto* payload = static_cast<IdlePayload*>(user_data);
  if (!payload->state->plugin_alive.load(std::memory_order_acquire)) {
    return G_SOURCE_REMOVE;
  }
  payload->state->drain_posted.store(false, std::memory_order_release);
  auto* self = payload->self;
  if (self->disposed || !self->player || !*self->player) return G_SOURCE_REMOVE;
  (*self->player)->DrainEvents();
  return G_SOURCE_REMOVE;
}

static gboolean drain_events_timer_cb(gpointer user_data) {
  auto* self = static_cast<XueHuaNaviteVideoPlayerPlugin*>(user_data);
  if (!self->async_state || !(*self->async_state)->plugin_alive.load(std::memory_order_acquire) ||
      self->disposed || !self->player || !*self->player) {
    return G_SOURCE_REMOVE;
  }
  (*self->player)->DrainEvents();
  return G_SOURCE_CONTINUE;
}

static gboolean render_cb(gpointer user_data) {
  auto* payload = static_cast<IdlePayload*>(user_data);
  if (!payload->state->plugin_alive.load(std::memory_order_acquire)) {
    return G_SOURCE_REMOVE;
  }
  payload->state->render_posted.store(false, std::memory_order_release);
  auto* self = payload->self;
  if (self->disposed || !self->player || !*self->player) return G_SOURCE_REMOVE;
  if ((*self->player)->Render()) {
    if (self->texture) {
      fl_texture_registrar_mark_texture_frame_available(self->texture_registrar,
                                                        FL_TEXTURE(self->texture));
    }
  }
  return G_SOURCE_REMOVE;
}

static void ensure_player(XueHuaNaviteVideoPlayerPlugin* self) {
  if (self->player && *self->player) return;
  self->disposed = FALSE;
  auto player = std::make_shared<MpvPlayer>();
  std::string err;
  if (!player->Initialize(&err)) {
    emit_str_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_ERROR,
                   ("mpv init failed: " + err).c_str());
    return;
  }
  auto state = self->async_state ? *self->async_state : std::make_shared<PluginAsyncState>();
  state->drain_posted.store(false, std::memory_order_release);
  state->render_posted.store(false, std::memory_order_release);

  player->SetWakeupHandler([self, state]() {
    if (!state->plugin_alive.load(std::memory_order_acquire)) return;
    bool expected = false;
    if (state->drain_posted.compare_exchange_strong(expected, true)) {
      g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, drain_events_cb, new IdlePayload{self, state},
                      destroy_idle_payload);
    }
  });
  player->SetUpdateHandler([self, state]() {
    if (!state->plugin_alive.load(std::memory_order_acquire)) return;
    bool expected = false;
    if (state->render_posted.compare_exchange_strong(expected, true)) {
      g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, render_cb, new IdlePayload{self, state},
                      destroy_idle_payload);
    }
  });
  player->SetOnPosition([self](int64_t ms) {
    emit_int_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_POSITION, ms);
  });
  player->SetOnBuffered([self](int64_t ms) {
    emit_int_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_BUFFERED, ms);
  });
  player->SetOnDuration([self](int64_t ms) {
    emit_int_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_DURATION, ms);
  });
  player->SetOnPlaying([self](bool p) {
    emit_bool_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_PLAYING, p);
  });
  player->SetOnBuffering([self](bool b) {
    emit_bool_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_BUFFERING, b);
  });
  player->SetOnCompleted([self]() {
    emit_simple_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_COMPLETED);
  });
  player->SetOnError([self](const std::string& m) {
    emit_str_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_ERROR, m.c_str());
  });
  player->SetOnFrame([self](const uint8_t* rgba, uint32_t w, uint32_t h) {
    if (self->disposed || !self->texture) return;
    video_texture_write(self->texture, rgba, w, h);
  });
  player->SetOnVideoSize([self](int64_t w, int64_t h) {
    if (w <= 0 || h <= 0) return;
    emit_video_size_event(self, static_cast<double>(w), static_cast<double>(h));
  });

  if (!self->player) {
    self->player = new std::shared_ptr<MpvPlayer>(std::move(player));
  } else {
    *self->player = std::move(player);
  }
  if (!self->drain_timer_id) {
    self->drain_timer_id = g_timeout_add(100, drain_events_timer_cb, self);
  }
}

static int64_t player_create(XueHuaNaviteVideoPlayerPlugin* self) {
  ensure_player(self);
  if (!self->player || !*self->player) return -1;
  if (!self->texture) {
    self->texture = video_texture_new();
    fl_texture_registrar_register_texture(self->texture_registrar, FL_TEXTURE(self->texture));
    self->texture_id = fl_texture_get_id(FL_TEXTURE(self->texture));
  }
  return self->texture_id;
}

static void player_dispose(XueHuaNaviteVideoPlayerPlugin* self) {
  self->disposed = TRUE;
  if (self->async_state && *self->async_state) {
    (*self->async_state)->drain_posted.store(false, std::memory_order_release);
    (*self->async_state)->render_posted.store(false, std::memory_order_release);
  }
  if (self->drain_timer_id) {
    g_source_remove(self->drain_timer_id);
    self->drain_timer_id = 0;
  }
  if (self->player) {
    delete self->player;
    self->player = nullptr;
  }
  if (self->texture) {
    fl_texture_registrar_unregister_texture(self->texture_registrar, FL_TEXTURE(self->texture));
    g_object_unref(self->texture);
    self->texture = nullptr;
    self->texture_id = -1;
  }
}

static void show_linux_cast_picker(XueHuaNaviteVideoPlayerPlugin* self) {
  GtkWindow* parent = plugin_window(self);
  g_autofree gchar* nd_bin = g_find_program_in_path("gnome-network-displays");
  if (nd_bin) {
    GError* err = nullptr;
    if (g_spawn_command_line_async("gnome-network-displays", &err)) {
      send_cast_state(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_CAST_STATE_CONNECTED,
                      "GNOME Network Displays");
      if (self->player && *self->player) (*self->player)->Pause();
      return;
    }
    if (err) g_error_free(err);
  }
  GtkWidget* dialog = gtk_message_dialog_new(
      parent, GTK_DIALOG_DESTROY_WITH_PARENT, GTK_MESSAGE_INFO, GTK_BUTTONS_CLOSE,
      "未在当前网络中发现可用的无线投屏接收端（UPnP / Miracast）");
  gtk_window_set_title(GTK_WINDOW(dialog), "选择投屏设备");
  g_signal_connect_swapped(dialog, "response", G_CALLBACK(gtk_widget_destroy), dialog);
  gtk_widget_show_all(dialog);
}

static void stop_linux_casting(XueHuaNaviteVideoPlayerPlugin* self) {
  if (self->player && *self->player) {
    (*self->player)->Pause();
  }
  emit_bool_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_PLAYING, FALSE);
  send_cast_state(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_CAST_STATE_NOT_CONNECTED, nullptr);
}

// ---------------------------------------------------------------------------
// PlayerHostApi vtable handlers
// ---------------------------------------------------------------------------

static void host_create(XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                        gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  const int64_t id = player_create(self);
  if (id < 0) {
    xue_hua_navite_video_player_player_host_api_respond_error_create(
        response_handle, "CREATE_FAIL", "Failed to initialize native player", nullptr);
    return;
  }
  send_cast_state(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_CAST_STATE_NOT_CONNECTED, nullptr);
  xue_hua_navite_video_player_player_host_api_respond_create(response_handle, id);
}

static void host_open(XueHuaNaviteVideoPlayerOpenMediaRequest* request,
                      XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                      gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  ensure_player(self);
  const gchar* url = xue_hua_navite_video_player_open_media_request_get_url(request);
  FlValue* raw_headers = xue_hua_navite_video_player_open_media_request_get_headers(request);
  const auto headers = LinuxMediaProbeWorker::ExtractHeaders(raw_headers);
  if (url && strlen(url) > 0 && self->player && *self->player) {
    (*self->player)->Open(url, headers);
    emit_bool_event(self, XUE_HUA_NAVITE_VIDEO_PLAYER_NATIVE_PLAYER_EVENT_TYPE_BUFFERING, TRUE);
  }
  xue_hua_navite_video_player_player_host_api_respond_open(response_handle);
}

static XueHuaNaviteVideoPlayerPlayerHostApiPlayResponse* host_play(gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->player && *self->player) (*self->player)->Play();
  return xue_hua_navite_video_player_player_host_api_play_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiPauseResponse* host_pause(gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->player && *self->player) (*self->player)->Pause();
  return xue_hua_navite_video_player_player_host_api_pause_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiSeekResponse* host_seek(int64_t position_ms,
                                                                   gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->player && *self->player) (*self->player)->Seek(position_ms);
  return xue_hua_navite_video_player_player_host_api_seek_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiSetVolumeResponse* host_set_volume(double volume,
                                                                              gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->player && *self->player) (*self->player)->SetVolume(volume);
  return xue_hua_navite_video_player_player_host_api_set_volume_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiSetSpeedResponse* host_set_speed(double speed,
                                                                            gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->player && *self->player) (*self->player)->SetSpeed(speed);
  return xue_hua_navite_video_player_player_host_api_set_speed_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiSetAspectRatioModeResponse* host_set_aspect_ratio_mode(
    XueHuaNaviteVideoPlayerNativeAspectRatioMode mode,
    gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  ensure_player(self);
  if (self->player && *self->player) {
    (*self->player)
        ->SetAspectRatioMode(xue_hua_navite_video_player_aspect_ratio_mode_to_string(mode));
  }
  return xue_hua_navite_video_player_player_host_api_set_aspect_ratio_mode_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiSetVideoViewSizeResponse* host_set_video_view_size(
    double width,
    double height,
    double device_pixel_ratio,
    gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  ensure_player(self);
  if (self->player && *self->player) {
    const double ratio = device_pixel_ratio > 0.0 ? device_pixel_ratio : 1.0;
    (*self->player)
        ->SetVideoViewSize(static_cast<uint32_t>(width * ratio + 0.5),
                           static_cast<uint32_t>(height * ratio + 0.5));
  }
  return xue_hua_navite_video_player_player_host_api_set_video_view_size_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiShowCastPickerResponse* host_show_cast_picker(
    gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  show_linux_cast_picker(self);
  return xue_hua_navite_video_player_player_host_api_show_cast_picker_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiStopCastingResponse* host_stop_casting(
    gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  stop_linux_casting(self);
  return xue_hua_navite_video_player_player_host_api_stop_casting_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiDisposeResponse* host_dispose(gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->brightness_controller) self->brightness_controller->Restore();
  player_dispose(self);
  return xue_hua_navite_video_player_player_host_api_dispose_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiGetBrightnessResponse* host_get_brightness(
    gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  const double b = self->brightness_controller ? self->brightness_controller->GetBrightness() : 1.0;
  return xue_hua_navite_video_player_player_host_api_get_brightness_response_new(b);
}

static XueHuaNaviteVideoPlayerPlayerHostApiSetBrightnessResponse* host_set_brightness(
    double value,
    gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->brightness_controller) self->brightness_controller->SetBrightness(value);
  return xue_hua_navite_video_player_player_host_api_set_brightness_response_new();
}

static XueHuaNaviteVideoPlayerPlayerHostApiSetWindowFullscreenResponse*
host_set_window_fullscreen(gboolean value, gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (self->fullscreen_controller) self->fullscreen_controller->SetFullscreen(value != FALSE);
  return xue_hua_navite_video_player_player_host_api_set_window_fullscreen_response_new();
}

static void host_take_snapshot(XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                               gpointer user_data) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(user_data);
  if (!self->player || !*self->player) {
    xue_hua_navite_video_player_player_host_api_respond_error_take_snapshot(
        response_handle, "NO_PLAYER", "Player not initialized", nullptr);
    return;
  }
  LinuxMediaProbeWorker::DispatchSnapshot(*self->player, response_handle);
}

static void host_get_duration(XueHuaNaviteVideoPlayerDurationProbeRequest* request,
                              XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                              gpointer /*user_data*/) {
  LinuxMediaProbeWorker::DispatchGetDuration(request, response_handle);
}

static void host_extract_covers(XueHuaNaviteVideoPlayerCoverExtractRequest* request,
                                XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                                gpointer /*user_data*/) {
  LinuxMediaProbeWorker::DispatchExtractCovers(request, response_handle);
}

static void host_configure_cache(
    XueHuaNaviteVideoPlayerCacheConfigRequest* /*request*/,
    XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
    gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_configure_cache(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static void host_precache(XueHuaNaviteVideoPlayerPrecacheRequest* /*request*/,
                          XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                          gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_precache(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static XueHuaNaviteVideoPlayerPlayerHostApiCancelPrecacheResponse* host_cancel_precache(
    const gchar* /*cache_key*/,
    gpointer /*user_data*/) {
  return xue_hua_navite_video_player_player_host_api_cancel_precache_response_new_error(
      "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static XueHuaNaviteVideoPlayerPlayerHostApiCancelAllPrecachesResponse* host_cancel_all_precaches(
    gpointer /*user_data*/) {
  return xue_hua_navite_video_player_player_host_api_cancel_all_precaches_response_new_error(
      "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static void host_is_cached(XueHuaNaviteVideoPlayerCacheEntryRequest* /*request*/,
                           XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                           gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_is_cached(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static void host_get_cache_status(
    XueHuaNaviteVideoPlayerCacheEntryRequest* /*request*/,
    XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
    gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_get_cache_status(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static void host_get_cache_size(
    const gchar* /*cache_dir*/,
    XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
    gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_get_cache_size(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static void host_remove_cache(XueHuaNaviteVideoPlayerCacheEntryRequest* /*request*/,
                              XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                              gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_remove_cache(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static void host_clear_cache(const gchar* /*cache_dir*/,
                             XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
                             gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_clear_cache(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static void host_clear_expired_cache(
    const gchar* /*cache_dir*/,
    XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle,
    gpointer /*user_data*/) {
  xue_hua_navite_video_player_player_host_api_respond_error_clear_expired_cache(
      response_handle, "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static XueHuaNaviteVideoPlayerPlayerHostApiPinCacheKeyResponse* host_pin_cache_key(
    const gchar* /*cache_key*/,
    gpointer /*user_data*/) {
  return xue_hua_navite_video_player_player_host_api_pin_cache_key_response_new_error(
      "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static XueHuaNaviteVideoPlayerPlayerHostApiUnpinCacheKeyResponse* host_unpin_cache_key(
    const gchar* /*cache_key*/,
    gpointer /*user_data*/) {
  return xue_hua_navite_video_player_player_host_api_unpin_cache_key_response_new_error(
      "UNSUPPORTED", kLinuxCacheUnsupportedMsg, nullptr);
}

static const XueHuaNaviteVideoPlayerPlayerHostApiVTable kHostApiVTable = {
    .create = host_create,
    .open = host_open,
    .play = host_play,
    .pause = host_pause,
    .seek = host_seek,
    .set_volume = host_set_volume,
    .set_speed = host_set_speed,
    .set_aspect_ratio_mode = host_set_aspect_ratio_mode,
    .set_video_view_size = host_set_video_view_size,
    .show_cast_picker = host_show_cast_picker,
    .stop_casting = host_stop_casting,
    .dispose = host_dispose,
    .get_brightness = host_get_brightness,
    .set_brightness = host_set_brightness,
    .set_window_fullscreen = host_set_window_fullscreen,
    .take_snapshot = host_take_snapshot,
    .get_duration = host_get_duration,
    .extract_covers = host_extract_covers,
    .configure_cache = host_configure_cache,
    .precache = host_precache,
    .cancel_precache = host_cancel_precache,
    .cancel_all_precaches = host_cancel_all_precaches,
    .is_cached = host_is_cached,
    .get_cache_status = host_get_cache_status,
    .get_cache_size = host_get_cache_size,
    .remove_cache = host_remove_cache,
    .clear_cache = host_clear_cache,
    .clear_expired_cache = host_clear_expired_cache,
    .pin_cache_key = host_pin_cache_key,
    .unpin_cache_key = host_unpin_cache_key,
};

// ---------------------------------------------------------------------------
// GObject lifecycle & plugin registration
// ---------------------------------------------------------------------------

static void xue_hua_navite_video_player_plugin_dispose(GObject* object) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(object);
  if (self->async_state && *self->async_state) {
    (*self->async_state)->plugin_alive.store(false, std::memory_order_release);
  }
  if (self->fullscreen_controller) {
    self->fullscreen_controller->RestoreAndDisconnect();
    delete self->fullscreen_controller;
    self->fullscreen_controller = nullptr;
  }
  if (self->brightness_controller) {
    self->brightness_controller->Restore();
    delete self->brightness_controller;
    self->brightness_controller = nullptr;
  }
  player_dispose(self);
  g_clear_object(&self->flutter_api);
  g_clear_object(&self->registrar);
  G_OBJECT_CLASS(xue_hua_navite_video_player_plugin_parent_class)->dispose(object);
}

static void xue_hua_navite_video_player_plugin_finalize(GObject* object) {
  auto* self = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(object);
  delete self->async_state;
  self->async_state = nullptr;
  G_OBJECT_CLASS(xue_hua_navite_video_player_plugin_parent_class)->finalize(object);
}

static void xue_hua_navite_video_player_plugin_class_init(
    XueHuaNaviteVideoPlayerPluginClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = xue_hua_navite_video_player_plugin_dispose;
  G_OBJECT_CLASS(klass)->finalize = xue_hua_navite_video_player_plugin_finalize;
}

static void xue_hua_navite_video_player_plugin_init(XueHuaNaviteVideoPlayerPlugin* self) {
  self->flutter_api = nullptr;
  self->texture = nullptr;
  self->texture_id = -1;
  self->player = nullptr;
  self->async_state =
      new std::shared_ptr<PluginAsyncState>(std::make_shared<PluginAsyncState>());
  self->brightness_controller = new LinuxBrightnessController();
  self->fullscreen_controller = new LinuxFullscreenController(
      [self]() { return plugin_window(self); },
      [self](bool fs) { plugin_notify_window_fullscreen(self, fs ? TRUE : FALSE); });
  self->drain_timer_id = 0;
  self->disposed = FALSE;
  self->registrar = nullptr;
}

void xue_hua_navite_video_player_plugin_register_with_registrar(FlPluginRegistrar* registrar) {
  std::setlocale(LC_NUMERIC, "C");

  XueHuaNaviteVideoPlayerPlugin* plugin = XUE_HUA_NAVITE_VIDEO_PLAYER_PLUGIN(
      g_object_new(xue_hua_navite_video_player_plugin_get_type(), nullptr));

  plugin->texture_registrar = fl_plugin_registrar_get_texture_registrar(registrar);
  plugin->registrar = FL_PLUGIN_REGISTRAR(g_object_ref(registrar));
  plugin->flutter_api = xue_hua_navite_video_player_player_flutter_api_new(
      fl_plugin_registrar_get_messenger(registrar), nullptr);
  if (plugin->fullscreen_controller) {
    plugin->fullscreen_controller->BindWindowState();
  }

  xue_hua_navite_video_player_player_host_api_set_method_handlers(
      fl_plugin_registrar_get_messenger(registrar), nullptr, &kHostApiVTable,
      g_object_ref(plugin), g_object_unref);

  ensure_player(plugin);
  g_object_unref(plugin);
}
