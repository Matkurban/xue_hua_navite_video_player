#include "player/pixel_buffer_texture.h"

#include <cstring>

namespace xue_hua_navite_video_player {

namespace {

/// 持有像素帧缓冲区引用的光栅线程租约对象，由 Flutter `release_callback` 释放。
///
/// Heap-allocated frame lease keeping pixel memory alive until Flutter's
/// raster thread finishes GPU upload and invokes `release_callback`.
struct FrameLease {
  FlutterDesktopPixelBuffer descriptor{};
  std::shared_ptr<std::vector<uint8_t>> pixels;
};

void ReleaseFrameLease(void* ctx) {
  delete static_cast<FrameLease*>(ctx);
}

}  // namespace

PixelBufferTextureHolder::PixelBufferTextureHolder(
    flutter::TextureRegistrar* texture_registrar)
    : texture_registrar_(texture_registrar) {}

PixelBufferTextureHolder::~PixelBufferTextureHolder() {
  Reset();
}

int64_t PixelBufferTextureHolder::EnsureRegistered() {
  if (!texture_registrar_) return -1;
  const int64_t existing = texture_id_.load(std::memory_order_acquire);
  if (existing >= 0) return existing;

  {
    std::lock_guard<std::mutex> lk(pixel_mutex_);
    if (!pixel_buffer_data_ || pixel_buffer_data_->empty()) {
      pixel_buffer_data_ = std::make_shared<std::vector<uint8_t>>(
          std::initializer_list<uint8_t>{0, 0, 0, 255});
      width_ = 1;
      height_ = 1;
    }
  }

  texture_variant_ = std::make_unique<flutter::TextureVariant>(
      flutter::PixelBufferTexture(
          [this](size_t, size_t) -> const FlutterDesktopPixelBuffer* {
            std::shared_ptr<std::vector<uint8_t>> pixels;
            uint32_t w = 0;
            uint32_t h = 0;
            {
              std::lock_guard<std::mutex> lk(pixel_mutex_);
              pixels = pixel_buffer_data_;
              w = width_;
              h = height_;
            }
            if (!pixels || pixels->empty() || w == 0 || h == 0) {
              static const uint8_t kPlaceholder[] = {0, 0, 0, 255};
              static FlutterDesktopPixelBuffer placeholder{
                  kPlaceholder, 1, 1, nullptr, nullptr};
              return &placeholder;
            }
            auto* lease = new FrameLease();
            lease->pixels = std::move(pixels);
            lease->descriptor.buffer = lease->pixels->data();
            lease->descriptor.width = w;
            lease->descriptor.height = h;
            lease->descriptor.release_context = lease;
            lease->descriptor.release_callback = &ReleaseFrameLease;
            return &lease->descriptor;
          }));
  const int64_t registered_id = texture_registrar_->RegisterTexture(texture_variant_.get());
  texture_id_.store(registered_id, std::memory_order_release);
  return registered_id;
}

void PixelBufferTextureHolder::UpdateFrame(
    const uint8_t* rgba,
    uint32_t width,
    uint32_t height) {
  if (!rgba || width == 0 || height == 0) return;
  const size_t need = static_cast<size_t>(width) * height * 4;
  std::lock_guard<std::mutex> lk(pixel_mutex_);
  if (!pixel_buffer_data_ || pixel_buffer_data_.use_count() > 1 ||
      pixel_buffer_data_->size() < need) {
    pixel_buffer_data_ = std::make_shared<std::vector<uint8_t>>(need);
  }
  std::memcpy(pixel_buffer_data_->data(), rgba, need);
  width_ = width;
  height_ = height;
}

void PixelBufferTextureHolder::MarkFrameAvailable() {
  const int64_t id = texture_id_.load(std::memory_order_acquire);
  if (texture_registrar_ && id >= 0) {
    texture_registrar_->MarkTextureFrameAvailable(id);
  }
}

void PixelBufferTextureHolder::Reset() {
  const int64_t id = texture_id_.exchange(-1, std::memory_order_acq_rel);
  if (texture_registrar_ && id >= 0) {
    texture_registrar_->UnregisterTexture(id);
  }
  texture_variant_.reset();
  std::lock_guard<std::mutex> lk(pixel_mutex_);
  pixel_buffer_data_.reset();
  width_ = 0;
  height_ = 0;
}

}  // namespace xue_hua_navite_video_player
