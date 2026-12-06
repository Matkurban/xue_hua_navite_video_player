#include "cast/winrt_cast_controller.h"

#include <shlobj.h>
#include <shobjidl.h>

#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Media.Casting.h>
#include <winrt/Windows.Media.Core.h>
#include <winrt/Windows.Media.Playback.h>
#include <winrt/Windows.UI.Popups.h>

#include <algorithm>
#include <chrono>

#include "platform/utf8_utils.h"

namespace xue_hua_navite_video_player {

namespace {

PlayerEventData MakeIntEvent(NativePlayerEventType kind, int64_t value) {
  PlayerEventData event(kind);
  event.set_int_value(value);
  return event;
}

PlayerEventData MakeBoolEvent(NativePlayerEventType kind, bool value) {
  PlayerEventData event(kind);
  event.set_bool_value(value);
  return event;
}

PlayerEventData MakeCastStateEvent(NativeCastState state, const std::string& device_name) {
  PlayerEventData event(NativePlayerEventType::kCastState);
  event.set_cast_state(state);
  if (!device_name.empty()) {
    event.set_cast_device_name(device_name);
  }
  return event;
}

}  // namespace

struct WinRtCastController::Impl {
  winrt::Windows::Media::Casting::CastingDevicePicker picker{nullptr};
  winrt::Windows::Media::Casting::CastingConnection connection{nullptr};
  winrt::Windows::Media::Playback::MediaPlayer media_player{nullptr};
  winrt::event_token selected_token{};
  winrt::event_token state_changed_token{};
  winrt::event_token media_ended_token{};
  winrt::event_token media_state_token{};
  bool is_casting = false;
  std::string device_name;
  int64_t last_position_ms = 0;
};

WinRtCastController::WinRtCastController(
    std::shared_ptr<std::atomic<bool>> alive,
    HostCallbacks callbacks)
    : alive_(std::move(alive)),
      callbacks_(std::move(callbacks)),
      impl_(std::make_shared<Impl>()) {}

WinRtCastController::~WinRtCastController() {
  Dispose();
}

bool WinRtCastController::is_casting() const {
  return impl_ && impl_->is_casting;
}

std::string WinRtCastController::device_name() const {
  return impl_ ? impl_->device_name : "";
}

void WinRtCastController::EmitCastState(NativeCastState state, const std::string& name) {
  if (callbacks_.emit_event) {
    callbacks_.emit_event(MakeCastStateEvent(state, name));
  }
}

void WinRtCastController::OpenMediaIfActive(const std::string& url) {
  if (!impl_ || !impl_->is_casting || !impl_->media_player || url.empty()) {
    return;
  }
  try {
    winrt::Windows::Foundation::Uri uri(Utf8Utils::Utf8ToWide(url));
    auto source = winrt::Windows::Media::Core::MediaSource::CreateFromUri(uri);
    impl_->media_player.Source(source);
  } catch (...) {
  }
}

void WinRtCastController::Play() {
  if (!impl_ || !impl_->media_player) return;
  try {
    impl_->media_player.Play();
  } catch (...) {
  }
}

void WinRtCastController::Pause() {
  if (!impl_ || !impl_->media_player) return;
  try {
    impl_->media_player.Pause();
  } catch (...) {
  }
}

void WinRtCastController::Seek(int64_t position_ms) {
  if (!impl_ || !impl_->media_player) return;
  impl_->last_position_ms = position_ms;
  try {
    impl_->media_player.PlaybackSession().Position(std::chrono::milliseconds(position_ms));
  } catch (...) {
  }
}

void WinRtCastController::SetVolume(double volume) {
  if (!impl_ || !impl_->media_player) return;
  try {
    impl_->media_player.Volume(volume);
  } catch (...) {
  }
}

void WinRtCastController::SetSpeed(double speed) {
  if (!impl_ || !impl_->media_player) return;
  try {
    impl_->media_player.PlaybackSession().PlaybackRate(speed);
  } catch (...) {
  }
}

void WinRtCastController::PollPlaybackStatus() {
  if (!impl_ || !impl_->is_casting || !impl_->media_player) return;
  try {
    auto session = impl_->media_player.PlaybackSession();
    const auto pos_ms =
        std::chrono::duration_cast<std::chrono::milliseconds>(session.Position()).count();
    if (pos_ms >= 0) {
      impl_->last_position_ms = pos_ms;
      if (callbacks_.update_last_position) callbacks_.update_last_position(pos_ms);
      if (callbacks_.emit_event) {
        callbacks_.emit_event(MakeIntEvent(NativePlayerEventType::kPosition, pos_ms));
      }
    }
    const auto dur_ms =
        std::chrono::duration_cast<std::chrono::milliseconds>(session.NaturalDuration()).count();
    if (dur_ms > 0 && callbacks_.emit_event) {
      callbacks_.emit_event(MakeIntEvent(NativePlayerEventType::kDuration, dur_ms));
    }
  } catch (...) {
  }
}

void WinRtCastController::ShowPicker() {
  HWND hwnd = callbacks_.root_window ? callbacks_.root_window() : nullptr;
  if (!hwnd || !impl_) return;
  try {
    using namespace winrt::Windows::Media::Casting;
    using namespace winrt::Windows::Media::Playback;
    using namespace winrt::Windows::Media::Core;
    using namespace winrt::Windows::Foundation;

    auto alive = alive_;
    std::weak_ptr<Impl> weak_impl = impl_;
    if (!impl_->picker) {
      CastingDevicePicker picker;
      picker.Filter().SupportsVideo(true);
      impl_->selected_token = picker.CastingDeviceSelected(
          [this, alive, weak_impl](const CastingDevicePicker&, const CastingDeviceSelectedEventArgs& args) {
            if (!alive || !alive->load(std::memory_order_acquire) || weak_impl.expired()) return;
            try {
              auto device = args.SelectedCastingDevice();
              if (!callbacks_.run_on_ui) return;
              callbacks_.run_on_ui([this, alive, weak_impl, device]() {
                auto impl = weak_impl.lock();
                if (!alive || !alive->load(std::memory_order_acquire) || !impl) return;
                try {
                  std::string dev_name =
                      Utf8Utils::WideToUtf8(std::wstring(device.FriendlyName().c_str()));
                  if (dev_name.empty()) dev_name = "Windows Cast";
                  impl->device_name = dev_name;
                  EmitCastState(NativeCastState::kConnecting, dev_name);

                  bool was_playing = false;
                  int64_t resume_ms = 0;
                  if (callbacks_.pause_local_and_capture) {
                    auto captured = callbacks_.pause_local_and_capture();
                    was_playing = captured.first;
                    resume_ms = captured.second;
                  }
                  impl->last_position_ms = resume_ms;

                  if (!impl->media_player) {
                    impl->media_player = MediaPlayer();
                    impl->media_ended_token = impl->media_player.MediaEnded(
                        [this, alive, weak_impl](const MediaPlayer&, const IInspectable&) {
                          if (!alive || !alive->load(std::memory_order_acquire) || weak_impl.expired()) return;
                          if (callbacks_.emit_event) {
                            callbacks_.emit_event(
                                MakeBoolEvent(NativePlayerEventType::kPlaying, false));
                            callbacks_.emit_event(
                                PlayerEventData(NativePlayerEventType::kCompleted));
                          }
                        });
                    impl->media_state_token = impl->media_player.CurrentStateChanged(
                        [this, alive, weak_impl](const MediaPlayer& mp, const IInspectable&) {
                          if (!alive || !alive->load(std::memory_order_acquire) || weak_impl.expired()) return;
                          try {
                            auto state = mp.PlaybackSession().PlaybackState();
                            if (callbacks_.emit_event) {
                              callbacks_.emit_event(MakeBoolEvent(
                                  NativePlayerEventType::kBuffering,
                                  state == MediaPlaybackState::Buffering ||
                                      state == MediaPlaybackState::Opening));
                              callbacks_.emit_event(MakeBoolEvent(
                                  NativePlayerEventType::kPlaying,
                                  state == MediaPlaybackState::Playing));
                            }
                          } catch (...) {
                          }
                        });
                  }

                  const std::string target_url =
                      callbacks_.target_media_url ? callbacks_.target_media_url() : "";
                  if (!target_url.empty()) {
                    Uri uri(Utf8Utils::Utf8ToWide(target_url));
                    impl->media_player.Source(MediaSource::CreateFromUri(uri));
                    if (callbacks_.volume_and_speed) {
                      auto vs = callbacks_.volume_and_speed();
                      impl->media_player.Volume(vs.first);
                      impl->media_player.PlaybackSession().PlaybackRate(vs.second);
                    }
                    impl->media_player.PlaybackSession().Position(
                        std::chrono::milliseconds(resume_ms));
                    if (was_playing) {
                      impl->media_player.Play();
                    }
                  }

                  if (impl->connection && impl->state_changed_token) {
                    impl->connection.StateChanged(impl->state_changed_token);
                    impl->state_changed_token = {};
                  }
                  auto conn = device.CreateCastingConnection();
                  impl->connection = conn;
                  impl->state_changed_token = conn.StateChanged(
                      [this, alive, weak_impl](const CastingConnection& c, const IInspectable&) {
                        if (!alive || !alive->load(std::memory_order_acquire) || weak_impl.expired()) return;
                        try {
                          auto state = c.State();
                          if (!callbacks_.run_on_ui) return;
                          callbacks_.run_on_ui([this, alive, weak_impl, state]() {
                            auto locked_impl = weak_impl.lock();
                            if (!alive || !alive->load(std::memory_order_acquire) || !locked_impl) {
                              return;
                            }
                            switch (state) {
                              case CastingConnectionState::Connected:
                              case CastingConnectionState::Rendering:
                                locked_impl->is_casting = true;
                                EmitCastState(NativeCastState::kConnected, locked_impl->device_name);
                                break;
                              case CastingConnectionState::Connecting:
                                EmitCastState(NativeCastState::kConnecting, locked_impl->device_name);
                                break;
                              case CastingConnectionState::Disconnecting:
                                EmitCastState(NativeCastState::kDisconnecting, locked_impl->device_name);
                                break;
                              case CastingConnectionState::Disconnected:
                                if (locked_impl->is_casting) {
                                  locked_impl->is_casting = false;
                                  if (callbacks_.restore_local_paused_at) {
                                    callbacks_.restore_local_paused_at(locked_impl->last_position_ms);
                                  }
                                  if (callbacks_.emit_event) {
                                    callbacks_.emit_event(
                                        MakeBoolEvent(NativePlayerEventType::kPlaying, false));
                                  }
                                }
                                EmitCastState(NativeCastState::kNotConnected);
                                break;
                            }
                          });
                        } catch (...) {
                        }
                      });
                  conn.RequestStartCastingAsync(impl->media_player.GetAsCastingSource());
                } catch (...) {
                  EmitCastState(NativeCastState::kNotConnected);
                }
              });
            } catch (...) {
              EmitCastState(NativeCastState::kNotConnected);
            }
          });
      impl_->picker = picker;
    }

    auto init_window = impl_->picker.as<IInitializeWithWindow>();
    if (init_window) {
      init_window->Initialize(hwnd);
    }
    RECT rc{};
    GetClientRect(hwnd, &rc);
    const float x = static_cast<float>((std::max)(0L, rc.right - rc.left - 60));
    impl_->picker.Show(winrt::Windows::Foundation::Rect{x, 48.0f, 1.0f, 1.0f},
                       winrt::Windows::UI::Popups::Placement::Below);
  } catch (...) {
    // Safe no-op if Windows Casting API is unavailable on current SKU.
  }
}

void WinRtCastController::StopCasting() {
  if (!impl_ || !impl_->is_casting) return;
  impl_->is_casting = false;
  try {
    if (impl_->media_player) {
      const auto pos_ms = std::chrono::duration_cast<std::chrono::milliseconds>(
                              impl_->media_player.PlaybackSession().Position())
                              .count();
      if (pos_ms >= 0) {
        impl_->last_position_ms = pos_ms;
        if (callbacks_.update_last_position) callbacks_.update_last_position(pos_ms);
      }
      impl_->media_player.Pause();
    }
    if (impl_->connection) {
      if (impl_->state_changed_token) {
        impl_->connection.StateChanged(impl_->state_changed_token);
        impl_->state_changed_token = {};
      }
      impl_->connection.DisconnectAsync();
      impl_->connection = nullptr;
    }
  } catch (...) {
  }
  if (callbacks_.restore_local_paused_at) {
    callbacks_.restore_local_paused_at(impl_->last_position_ms);
  }
  if (callbacks_.emit_event) {
    callbacks_.emit_event(MakeBoolEvent(NativePlayerEventType::kPlaying, false));
  }
  EmitCastState(NativeCastState::kNotConnected);
}

void WinRtCastController::Dispose() {
  StopCasting();
  if (!impl_) return;
  try {
    if (impl_->picker && impl_->selected_token) {
      impl_->picker.CastingDeviceSelected(impl_->selected_token);
      impl_->selected_token = {};
    }
    if (impl_->connection) {
      if (impl_->state_changed_token) {
        impl_->connection.StateChanged(impl_->state_changed_token);
        impl_->state_changed_token = {};
      }
      impl_->connection.DisconnectAsync();
      impl_->connection = nullptr;
    }
    if (impl_->media_player) {
      if (impl_->media_ended_token) {
        impl_->media_player.MediaEnded(impl_->media_ended_token);
        impl_->media_ended_token = {};
      }
      if (impl_->media_state_token) {
        impl_->media_player.CurrentStateChanged(impl_->media_state_token);
        impl_->media_state_token = {};
      }
    }
  } catch (...) {
  }
  impl_->picker = nullptr;
  impl_->media_player = nullptr;
  impl_->connection = nullptr;
  impl_->device_name.clear();
  impl_->last_position_ms = 0;
}

}  // namespace xue_hua_navite_video_player
