#include "player/video_texture.h"

#include <cstring>

struct _VideoTexture {
  FlPixelBufferTexture parent_instance;
  uint8_t* buffer;
  uint8_t* front_buffer;
  size_t front_size;
  uint32_t width;
  uint32_t height;
  GMutex mutex;
};

G_DEFINE_TYPE(VideoTexture, video_texture, fl_pixel_buffer_texture_get_type())

static gboolean video_texture_copy_pixels_cb(FlPixelBufferTexture* tex,
                                             const uint8_t** out_buffer,
                                             uint32_t* width,
                                             uint32_t* height,
                                             GError** /*error*/) {
  static const uint8_t kPlaceholderPixel[4] = {0x00, 0x00, 0x00, 0xFF};

  VideoTexture* self = VIDEO_TEXTURE(tex);
  g_mutex_lock(&self->mutex);
  if (self->buffer != nullptr && self->width > 0 && self->height > 0) {
    const size_t n = static_cast<size_t>(self->width) * self->height * 4;
    if (self->front_size != n) {
      g_free(self->front_buffer);
      self->front_buffer = static_cast<uint8_t*>(g_malloc(n));
      self->front_size = n;
    }
    std::memcpy(self->front_buffer, self->buffer, n);
    *out_buffer = self->front_buffer;
    *width = self->width;
    *height = self->height;
  } else {
    *out_buffer = kPlaceholderPixel;
    *width = 1;
    *height = 1;
  }
  g_mutex_unlock(&self->mutex);
  return TRUE;
}

static void video_texture_dispose(GObject* obj) {
  VideoTexture* self = VIDEO_TEXTURE(obj);
  g_mutex_lock(&self->mutex);
  g_free(self->buffer);
  self->buffer = nullptr;
  g_free(self->front_buffer);
  self->front_buffer = nullptr;
  self->front_size = 0;
  self->width = 0;
  self->height = 0;
  g_mutex_unlock(&self->mutex);
  G_OBJECT_CLASS(video_texture_parent_class)->dispose(obj);
}

static void video_texture_finalize(GObject* obj) {
  VideoTexture* self = VIDEO_TEXTURE(obj);
  g_mutex_clear(&self->mutex);
  G_OBJECT_CLASS(video_texture_parent_class)->finalize(obj);
}

static void video_texture_class_init(VideoTextureClass* klass) {
  G_OBJECT_CLASS(klass)->dispose = video_texture_dispose;
  G_OBJECT_CLASS(klass)->finalize = video_texture_finalize;
  FL_PIXEL_BUFFER_TEXTURE_CLASS(klass)->copy_pixels = video_texture_copy_pixels_cb;
}

static void video_texture_init(VideoTexture* self) {
  g_mutex_init(&self->mutex);
  self->buffer = nullptr;
  self->front_buffer = nullptr;
  self->front_size = 0;
  self->width = 0;
  self->height = 0;
}

VideoTexture* video_texture_new(void) {
  return VIDEO_TEXTURE(g_object_new(VIDEO_TEXTURE_TYPE, nullptr));
}

void video_texture_write(VideoTexture* tex,
                         const uint8_t* src,
                         uint32_t width,
                         uint32_t height) {
  if (!tex || !src || width == 0 || height == 0) return;
  g_mutex_lock(&tex->mutex);
  if (tex->width != width || tex->height != height) {
    g_free(tex->buffer);
    tex->buffer = static_cast<uint8_t*>(g_malloc(static_cast<size_t>(width) * height * 4));
    tex->width = width;
    tex->height = height;
  }
  std::memcpy(tex->buffer, src, static_cast<size_t>(width) * height * 4);
  g_mutex_unlock(&tex->mutex);
}
