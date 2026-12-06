#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLAYER_PIXEL_BUFFER_TEXTURE_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLAYER_PIXEL_BUFFER_TEXTURE_H_

#include <flutter/texture_registrar.h>

#include <atomic>
#include <cstdint>
#include <memory>
#include <mutex>
#include <vector>

namespace xue_hua_navite_video_player {

/// Windows Flutter 像素缓冲纹理托管器：封装 `PixelBufferTexture` 注册、线程安全 RGBA
/// 帧写入（写时复制 + `release_callback` 租约保护）、帧刷新标记与纹理注销。
///
/// Windows `PixelBufferTexture` holder managing Flutter texture registration,
/// thread-safe copy-on-write RGBA frame staging with `release_callback` leases,
/// frame-available notifications, and unregistration.
class PixelBufferTextureHolder {
 public:
  /// 构造纹理托管器。
  ///
  /// Constructs a `PixelBufferTextureHolder` bound to `texture_registrar`.
  ///
  /// - Parameter texture_registrar: Flutter 纹理注册器。Flutter texture registrar.
  explicit PixelBufferTextureHolder(flutter::TextureRegistrar* texture_registrar);

  /// 析构时自动注销纹理。
  ///
  /// Automatically unregisters any active texture on destruction.
  ~PixelBufferTextureHolder();

  PixelBufferTextureHolder(const PixelBufferTextureHolder&) = delete;
  PixelBufferTextureHolder& operator=(const PixelBufferTextureHolder&) = delete;

  /// 若尚未注册则注册像素缓冲纹理并返回纹理 ID。
  ///
  /// Registers the pixel buffer texture if not already registered and returns its ID.
  ///
  /// - Returns: Flutter 纹理 ID（失败时为 `-1`）。Registered texture ID or `-1`.
  int64_t EnsureRegistered();

  /// 将最新解码的 RGBA 帧拷贝到内部缓冲区（若旧帧正被光栅线程持有则分配新缓冲）。
  ///
  /// Copies a decoded RGBA frame into the staged pixel buffer, allocating a fresh
  /// buffer whenever the previous one is still leased by Flutter's raster thread.
  ///
  /// - Parameters:
  ///   - rgba: RGBA 像素字节指针。Pointer to RGBA pixel bytes.
  ///   - width: 帧宽度（像素）。Frame width in pixels.
  ///   - height: 帧高度（像素）。Frame height in pixels.
  void UpdateFrame(const uint8_t* rgba, uint32_t width, uint32_t height);

  /// 通知 Flutter 合成器新帧已就绪。
  ///
  /// Notifies Flutter that a new texture frame is ready for presentation.
  void MarkFrameAvailable();

  /// 注销纹理并清空内部像素缓冲区。
  ///
  /// Unregisters the texture and releases staged pixel memory.
  void Reset();

  /// 返回当前纹理 ID（未注册时为 `-1`）。
  ///
  /// Returns the registered texture ID, or `-1` if unregistered.
  int64_t texture_id() const { return texture_id_.load(std::memory_order_acquire); }

 private:
  flutter::TextureRegistrar* texture_registrar_;
  std::unique_ptr<flutter::TextureVariant> texture_variant_;
  std::atomic<int64_t> texture_id_{-1};
  std::shared_ptr<std::vector<uint8_t>> pixel_buffer_data_;
  uint32_t width_ = 0;
  uint32_t height_ = 0;
  std::mutex pixel_mutex_;
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLAYER_PIXEL_BUFFER_TEXTURE_H_
