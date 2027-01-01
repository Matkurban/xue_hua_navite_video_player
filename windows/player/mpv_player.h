#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLAYER_MPV_PLAYER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLAYER_MPV_PLAYER_H_

#include <mpv/client.h>
#include <mpv/render.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <vector>

namespace xue_hua_navite_video_player {

/// 单张抽取出的视频封面候选帧结构体。
///
/// Metadata and disk path of a single extracted candidate video cover frame.
struct CoverFrame {
  /// 写入磁盘的 PNG 封面文件绝对路径。Absolute path of the PNG written to disk.
  std::string path;
  /// 帧采样时间戳（毫秒）。Requested sample position in milliseconds.
  int64_t position_ms;
  /// 画面平均亮度（Rec.601，范围 `0.0..1.0`）。Average Rec.601 luma (`0.0..1.0`).
  double brightness;
};

/// 跨桌面端（Windows / Linux）共享的 `libmpv` 软件渲染播放与媒体探测引擎封装。
///
/// Shared `libmpv` software-rendering playback and media probing engine for Windows
/// and Linux, supporting custom HTTP headers (`http-header-fields` / `user-agent`),
/// 100ms (10Hz) position throttling, rotation workaround via `vf` filters, frame
/// snapshots, duration probing, and cover extraction.
class MpvPlayer {
 public:
  /// 播放位置回调类型（毫秒）。Position callback type in milliseconds.
  using PositionCb = std::function<void(int64_t ms)>;
  /// 已缓冲位置回调类型（毫秒）。Buffered position callback type in milliseconds.
  using BufferedCb = std::function<void(int64_t ms)>;
  /// 媒体总时长回调类型（毫秒）。Duration callback type in milliseconds.
  using DurationCb = std::function<void(int64_t ms)>;
  /// 播放状态回调类型。Playing state callback type.
  using PlayingCb = std::function<void(bool playing)>;
  /// 缓冲状态回调类型。Buffering state callback type.
  using BufferingCb = std::function<void(bool buffering)>;
  /// 播放完成回调类型。Playback completion callback type.
  using CompletedCb = std::function<void()>;
  /// 错误回调类型。Error callback type.
  using ErrorCb = std::function<void(const std::string& msg)>;
  /// 解码 RGBA 帧回调类型。Decoded RGBA frame callback type.
  using FrameCb =
      std::function<void(const uint8_t* rgba, uint32_t width, uint32_t height)>;
  /// 视频分辨率变更回调类型。Video dimensions callback type.
  using VideoSizeCb = std::function<void(int64_t width, int64_t height)>;
  /// `libmpv` 事件唤醒回调类型（可从任意后台线程触发）。Wakeup callback type.
  using WakeupHandler = std::function<void()>;
  /// `libmpv` 渲染更新回调类型（可从任意后台线程触发）。Render-update callback type.
  using UpdateHandler = std::function<void()>;

  /// 构造 `MpvPlayer` 实例。
  ///
  /// Constructs an uninitialized `MpvPlayer`.
  MpvPlayer();

  /// 析构时释放底层 `libmpv` 实例与渲染上下文。
  ///
  /// Destroys the `libmpv` handle and software render context.
  ~MpvPlayer();

  MpvPlayer(const MpvPlayer&) = delete;
  MpvPlayer& operator=(const MpvPlayer&) = delete;

  /// 初始化 `libmpv` 句柄、软件渲染上下文并订阅核心属性。
  ///
  /// Initializes the `libmpv` instance, SW render context, and observed properties.
  ///
  /// - Parameter error: 失败时输出错误原因的可选指针。Optional output error string.
  /// - Returns: 初始化成功返回 `true`。`true` on success.
  bool Initialize(std::string* error = nullptr);

  /// 应用自定义 HTTP 请求头（并在为空时清理上次残留头）后打开目标媒体地址 `url`。
  ///
  /// Applies optional custom HTTP `headers` (clearing stale headers when absent) and
  /// opens `url` in `libmpv`.
  ///
  /// - Parameters:
  ///   - url: 目标媒体地址或本地文件路径。Target media URL or local file path.
  ///   - headers: 可选自定义 HTTP 请求头键值表。Optional custom HTTP request headers.
  void Open(const std::string& url,
            const std::map<std::string, std::string>& headers = {});

  /// 开始或恢复播放；若已播放到末尾则自动从 `0` 重播。
  ///
  /// Starts or resumes playback, rewinding to `0` if EOF was reached.
  void Play();

  /// 暂停播放。
  ///
  /// Pauses playback.
  void Pause();

  /// 精确跳转至 `ms` 毫秒位置。
  ///
  /// Seeks accurately to `ms` milliseconds.
  ///
  /// - Parameter ms: 目标毫秒时间戳。Target position in milliseconds.
  void Seek(int64_t ms);

  /// 设置播放音量（`0.0..1.0`）。
  ///
  /// Sets playback volume (`0.0..1.0`).
  ///
  /// - Parameter volume: 归一化音量。Normalized volume (`0.0..1.0`).
  void SetVolume(double volume);

  /// 设置播放倍速（钳制至 `0.1..4.0`）。
  ///
  /// Sets playback speed clamped to `[0.1, 4.0]`.
  ///
  /// - Parameter speed: 目标倍速。Target playback speed.
  void SetSpeed(double speed);

  /// 设置视频画面填充模式（`"fit"` / `"fill"` / `"stretch"`）。
  ///
  /// Sets aspect-ratio scaling mode (`"fit"`, `"fill"`, or `"stretch"`).
  ///
  /// - Parameter mode: 模式字符串。Scaling mode string.
  void SetAspectRatioMode(const std::string& mode);

  /// 更新目标视图物理像素尺寸（用于软件渲染输出分辨率适配）。
  ///
  /// Updates target view dimensions in physical pixels for SW rendering.
  ///
  /// - Parameters:
  ///   - width: 视图物理宽度。View width in physical pixels.
  ///   - height: 视图物理高度。View height in physical pixels.
  void SetVideoViewSize(uint32_t width, uint32_t height);

  /// 释放 `libmpv` 句柄与渲染上下文。
  ///
  /// Disposes the `libmpv` render context and handle.
  void Dispose();

  /// 非阻塞排空当前所有待处理的 `libmpv` 事件并分发回调。
  ///
  /// Drains all pending `libmpv` events and invokes registered callbacks.
  void DrainEvents();

  /// 若存在待渲染帧则执行一次软件渲染并更新 RGBA 像素缓冲。
  ///
  /// Renders a pending frame into the RGBA buffer if one is queued.
  ///
  /// - Returns: 实际输出新帧返回 `true`。`true` if a new frame was rendered.
  bool Render();

  /// 截取当前播放画面为 PNG 字节数组。
  ///
  /// Captures the current video frame as PNG bytes.
  ///
  /// - Parameters:
  ///   - out: 输出 PNG 字节数组指针。Destination buffer for PNG bytes.
  ///   - error: 失败时输出错误描述的可选指针。Optional error output string.
  /// - Returns: 截图成功返回 `true`。`true` on success.
  bool TakeSnapshot(std::vector<uint8_t>* out, std::string* error = nullptr);

  /// 使用短生命周期独立 `libmpv` 实例抽取非黑候选封面帧列表。
  ///
  /// Extracts non-black candidate cover frames using an isolated short-lived `libmpv` handle.
  ///
  /// - Parameters:
  ///   - url: 目标媒体地址。Target media URL or file path.
  ///   - count: 期望返回的封面帧数量。Desired number of returned covers.
  ///   - candidates: 内部采样候选帧总数。Total candidate timestamps to sample.
  ///   - min_brightness: 过滤暗帧的最小平均亮度阈值（`0.0..1.0`）。Minimum brightness threshold.
  ///   - output_dir: 封面 PNG 输出目录。Output directory for PNG covers.
  ///   - headers: 可选自定义 HTTP 请求头。Optional custom HTTP request headers.
  ///   - error: 可选错误输出指针。Optional error output string.
  /// - Returns: 按亮度降序排列的候选封面列表。List of extracted `CoverFrame`s sorted by brightness.
  static std::vector<CoverFrame> ExtractCovers(
      const std::string& url,
      int count,
      int candidates,
      double min_brightness,
      const std::string& output_dir,
      const std::map<std::string, std::string>& headers = {},
      std::string* error = nullptr);

  /// 使用短生命周期独立 `libmpv` 实例探测媒体总时长（毫秒）。
  ///
  /// Probes total media duration in milliseconds using an isolated short-lived `libmpv` handle.
  ///
  /// - Parameters:
  ///   - url: 目标媒体地址。Target media URL or file path.
  ///   - timeout_ms: 探测超时（毫秒，默认 `15000`）。Probe timeout in milliseconds.
  ///   - headers: 可选自定义 HTTP 请求头。Optional custom HTTP request headers.
  ///   - error: 可选错误输出指针。Optional error output string.
  /// - Returns: 成功返回 `> 0` 毫秒时长，失败或直播流返回 `0`。Duration in ms, or `0` on failure.
  static int64_t GetDurationMs(
      const std::string& url,
      int timeout_ms = 15000,
      const std::map<std::string, std::string>& headers = {},
      std::string* error = nullptr);

  /// 向指定 `mpv_handle` 写入 `http-header-fields` 与 `user-agent`（并清除残留旧请求头）。
  ///
  /// Applies `http-header-fields` and `user-agent` to `handle`, clearing any stale
  /// headers from previous opens when `headers` is empty.
  ///
  /// - Parameters:
  ///   - handle: 目标 `mpv_handle` 实例。Target `mpv_handle`.
  ///   - headers: 自定义 HTTP 请求头键值表。Custom HTTP request headers.
  static void ApplyHttpHeaders(
      mpv_handle* handle,
      const std::map<std::string, std::string>& headers);

  /// 注册播放位置回调。Sets the position callback.
  void SetOnPosition(PositionCb cb) { on_position_ = std::move(cb); }
  /// 注册已缓冲位置回调。Sets the buffered position callback.
  void SetOnBuffered(BufferedCb cb) { on_buffered_ = std::move(cb); }
  /// 注册总时长回调。Sets the duration callback.
  void SetOnDuration(DurationCb cb) { on_duration_ = std::move(cb); }
  /// 注册播放状态回调。Sets the playing state callback.
  void SetOnPlaying(PlayingCb cb) { on_playing_ = std::move(cb); }
  /// 注册缓冲状态回调。Sets the buffering state callback.
  void SetOnBuffering(BufferingCb cb) { on_buffering_ = std::move(cb); }
  /// 注册播放完成回调。Sets the completion callback.
  void SetOnCompleted(CompletedCb cb) { on_completed_ = std::move(cb); }
  /// 注册错误回调。Sets the error callback.
  void SetOnError(ErrorCb cb) { on_error_ = std::move(cb); }
  /// 注册 RGBA 帧回调。Sets the decoded RGBA frame callback.
  void SetOnFrame(FrameCb cb) { on_frame_ = std::move(cb); }
  /// 注册视频尺寸回调。Sets the video size callback.
  void SetOnVideoSize(VideoSizeCb cb) { on_video_size_ = std::move(cb); }
  /// 注册事件唤醒回调。Sets the libmpv wakeup trampoline.
  void SetWakeupHandler(WakeupHandler cb) { wakeup_handler_ = std::move(cb); }
  /// 注册渲染更新回调。Sets the libmpv render update trampoline.
  void SetUpdateHandler(UpdateHandler cb) { update_handler_ = std::move(cb); }

  /// 返回内部软件渲染 RGBA 缓冲指针。Returns pointer to internal SW RGBA buffer.
  const uint8_t* sw_buffer();
  /// 返回最近一次渲染的帧宽度。Returns last rendered frame width.
  uint32_t sw_width() const { return sw_w_.load(); }
  /// 返回最近一次渲染的帧高度。Returns last rendered frame height.
  uint32_t sw_height() const { return sw_h_.load(); }
  /// 返回保护内部 RGBA 缓冲的互斥锁引用。Returns mutex guarding the SW RGBA buffer.
  std::mutex& sw_mutex() { return sw_mutex_; }

 private:
  static void OnMpvWakeup(void* ctx);
  static void OnMpvRenderUpdate(void* ctx);
  void HandleMpvEvent(mpv_event* ev);
  bool PerformRender(uint32_t w, uint32_t h);
  void EmitBuffering();
  void ResetProgressThrottle(bool reset_buffered = true);
  void MaybeEmitPosition(int64_t pos_ms, bool force);
  void EmitCurrentPositionForced();
  void MaybeEmitBuffered(int64_t buffered_ms, bool force);

  mpv_handle* mpv_ = nullptr;
  mpv_render_context* render_ctx_ = nullptr;

  std::vector<uint8_t> sw_buffer_;
  std::atomic<uint32_t> sw_w_{0};
  std::atomic<uint32_t> sw_h_{0};
  std::mutex sw_mutex_;

  std::atomic<int64_t> video_w_{0};
  std::atomic<int64_t> video_h_{0};
  std::atomic<int64_t> src_w_{0};
  std::atomic<int64_t> src_h_{0};

  std::atomic<uint32_t> view_w_{0};
  std::atomic<uint32_t> view_h_{0};

  std::atomic<bool> render_pending_{false};
  std::atomic<bool> seeking_{false};
  std::atomic<bool> cache_paused_{false};
  std::atomic<bool> eof_emitted_{false};

  std::mutex throttle_mutex_;
  bool has_emitted_position_ = false;
  int64_t last_emitted_position_ms_ = 0;
  std::chrono::steady_clock::time_point last_position_emit_time_{};
  bool has_emitted_buffered_ = false;
  int64_t last_emitted_buffered_ms_ = -1;
  std::chrono::steady_clock::time_point last_buffered_emit_time_{};

  PositionCb on_position_;
  BufferedCb on_buffered_;
  DurationCb on_duration_;
  PlayingCb on_playing_;
  BufferingCb on_buffering_;
  CompletedCb on_completed_;
  ErrorCb on_error_;
  FrameCb on_frame_;
  VideoSizeCb on_video_size_;
  WakeupHandler wakeup_handler_;
  UpdateHandler update_handler_;
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PLAYER_MPV_PLAYER_H_
