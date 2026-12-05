#include "player/pixel_buffer_texture.h"

#include <cstring>

namespace xue_hua_navite_video_player {

PixelBufferTextureHolder::PixelBufferTextureHolder(
    flutter::TextureRegistrar* texture_registrar)
    : texture_registrar_(texture_registrar) {}

PixelBufferTextureHolder::~PixelBufferTextureHolder() {
  Reset();
}

int64_t PixelBufferTextureHolder::EnsureRegistered() {
  if (!texture_registrar_) return -1;
  if (texture_id_ >= 0) return texture_id_;

  {
    std::lock_guard<std::mutex> lk(pixel_mutex_);
    if (pixel_buffer_.buffer == nullptr) {
      pixel_buffer_data_.assign({0, 0, 0, 255});
      pixel_buffer_.buffer = pixel_buffer_data_.data();
      pixel_buffer_.width = 1;
      pixel_buffer_.height = 1;
    }
  }

  texture_variant_ = std::make_unique<flutter::TextureVariant>(
      flutter::PixelBufferTexture(
          [this](size_t, size_t) -> const FlutterDesktopPixelBuffer* {
            std::lock_guard<std::mutex> lk(pixel_mutex_);
            if (pixel_buffer_.buffer == nullptr) {
              static const uint8_t kPlaceholder[] = {0, 0, 0, 255};
              static FlutterDesktopPixelBuffer placeholder{
                  kPlaceholder, 1, 1, nullptr, nullptr};
              return &placeholder;
            }
            return &pixel_buffer_;
          }));
  texture_id_ = texture_registrar_->RegisterTexture(texture_variant_.get());
  return texture_id_;
}

void PixelBufferTextureHolder::UpdateFrame(
    const uint8_t* rgba,
    uint32_t width,
    uint32_t height) {
  if (!rgba || width == 0 || height == 0) return;
  std::lock_guard<std::mutex> lk(pixel_mutex_);
  const size_t need = static_cast<size_t>(width) * height * 4;
  if (pixel_buffer_data_.size() < need) {
    pixel_buffer_data_.resize(need);
  }
  std::memcpy(pixel_buffer_data_.data(), rgba, need);
  pixel_buffer_.buffer = pixel_buffer_data_.data();
  pixel_buffer_.width = width;
  pixel_buffer_.height = height;
}

void PixelBufferTextureHolder::MarkFrameAvailable() {
  if (texture_registrar_ && texture_id_ >= 0) {
    texture_registrar_->MarkTextureFrameAvailable(texture_id_);
  }
}

void PixelBufferTextureHolder::Reset() {
  if (texture_registrar_ && texture_id_ >= 0) {
    texture_registrar_->UnregisterTexture(texture_id_);
    texture_id_ = -1;
  }
  texture_variant_.reset();
  std::lock_guard<std::mutex> lk(pixel_mutex_);
  pixel_buffer_.buffer = nullptr;
  pixel_buffer_.width = 0;
  pixel_buffer_.height = 0;
  pixel_buffer_data_.clear();
}

}  // namespace xue_hua_navite_video_player
