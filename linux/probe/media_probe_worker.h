#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PROBE_MEDIA_PROBE_WORKER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PROBE_MEDIA_PROBE_WORKER_H_

#include <flutter_linux/flutter_linux.h>

#include <map>
#include <memory>
#include <string>

#include "player/mpv_player.h"
#include "player_api.g.h"

namespace xue_hua_navite_video_player {

/// Linux 后台媒体探测与截图工作调度器（基于 `GTask` 线程池异步执行 `TakeSnapshot`、
/// `GetDuration` 与 `ExtractCovers`，避免阻塞 GTK 主线程）。
///
/// Linux asynchronous media probe and snapshot dispatcher built on `GTask` worker
/// threads so blocking `libmpv` I/O never stalls the GTK main loop.
class LinuxMediaProbeWorker {
 public:
  /// 将 Pigeon `FlValue` 字典归一化为 `std::map<std::string, std::string>` 请求头表。
  ///
  /// Normalizes a nullable `FlValue*` map into a trimmed string header map.
  ///
  /// - Parameter raw_headers: Pigeon 传入的可选 `FlValue*` 请求头字典。Optional `FlValue*` map.
  /// - Returns: 归一化后的 HTTP 请求头表。Normalized HTTP header key-value map.
  static std::map<std::string, std::string> ExtractHeaders(FlValue* raw_headers);

  /// 获取并确保存在默认的临时封面帧输出目录路径。
  ///
  /// Returns and creates the default temporary directory for extracted cover PNGs.
  ///
  /// - Returns: 封面输出目录绝对路径。Absolute cover output directory path.
  static std::string DefaultCoverDir();

  /// 在后台线程异步截取当前播放画面并返回 Pigeon 响应。
  ///
  /// Offloads `TakeSnapshot` onto a `GTask` thread and replies via `response_handle`.
  ///
  /// - Parameters:
  ///   - player: 活跃 `MpvPlayer` 智能指针。Active `MpvPlayer` shared pointer.
  ///   - response_handle: Pigeon 异步响应句柄。Pigeon async response handle.
  static void DispatchSnapshot(
      std::shared_ptr<MpvPlayer> player,
      XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle);

  /// 在后台线程异步探测媒体总时长（透传自定义 HTTP 请求头）并返回 Pigeon 响应。
  ///
  /// Offloads `GetDuration` (forwarding HTTP headers) onto a `GTask` thread.
  ///
  /// - Parameters:
  ///   - request: 时长探测请求对象。Duration probe request payload.
  ///   - response_handle: Pigeon 异步响应句柄。Pigeon async response handle.
  static void DispatchGetDuration(
      XueHuaNaviteVideoPlayerDurationProbeRequest* request,
      XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle);

  /// 在后台线程异步抽取非黑候选封面帧（透传自定义 HTTP 请求头）并返回 Pigeon 响应。
  ///
  /// Offloads `ExtractCovers` (forwarding HTTP headers) onto a `GTask` thread.
  ///
  /// - Parameters:
  ///   - request: 封面抽取请求对象。Cover extraction request payload.
  ///   - response_handle: Pigeon 异步响应句柄。Pigeon async response handle.
  static void DispatchExtractCovers(
      XueHuaNaviteVideoPlayerCoverExtractRequest* request,
      XueHuaNaviteVideoPlayerPlayerHostApiResponseHandle* response_handle);
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_LINUX_PROBE_MEDIA_PROBE_WORKER_H_
