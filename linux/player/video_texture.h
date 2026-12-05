#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLAYER_VIDEO_TEXTURE_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLAYER_VIDEO_TEXTURE_H_

#include <flutter_linux/flutter_linux.h>

#include <cstdint>

G_BEGIN_DECLS

/// Linux Flutter 像素缓冲视频纹理对象类型宏。
///
/// GType macro for the Linux `VideoTexture` (`FlPixelBufferTexture` subclass).
#define VIDEO_TEXTURE_TYPE (video_texture_get_type())
G_DECLARE_FINAL_TYPE(VideoTexture, video_texture, VIDEO, TEXTURE, FlPixelBufferTexture)

/// 创建新的 Linux 双缓冲 RGBA `VideoTexture` 实例。
///
/// Allocates a new double-buffered RGBA `VideoTexture` instance.
///
/// - Returns: 新创建的 `VideoTexture` 对象。Newly allocated `VideoTexture`.
VideoTexture* video_texture_new(void);

/// 线程安全地将最新解码的 RGBA 像素数据写入纹理后缓冲区。
///
/// Thread-safely copies decoded RGBA pixels into the back buffer of `tex`.
///
/// - Parameters:
///   - tex: 目标 `VideoTexture` 实例。Target `VideoTexture`.
///   - src: RGBA 像素字节源指针。Source RGBA pixel buffer.
///   - width: 帧宽度（像素）。Frame width in pixels.
///   - height: 帧高度（像素）。Frame height in pixels.
void video_texture_write(VideoTexture* tex,
                         const uint8_t* src,
                         uint32_t width,
                         uint32_t height);

G_END_DECLS

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PLAYER_VIDEO_TEXTURE_H_
