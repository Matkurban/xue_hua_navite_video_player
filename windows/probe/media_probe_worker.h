#ifndef XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PROBE_MEDIA_PROBE_WORKER_H_
#define XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PROBE_MEDIA_PROBE_WORKER_H_

#include <atomic>
#include <functional>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>

namespace xue_hua_navite_video_player {

/// Windows 后台媒体探测与截图工作线程管理器：追踪全部派发的异步任务线程，
/// 自动回收已完成线程，并在插件销毁时安全等待所有线程退出。
///
/// Windows background worker manager for media probing and snapshot I/O that tracks
/// dispatched threads, reaps completed ones, and joins all active threads on shutdown.
class MediaProbeWorker {
 public:
  /// 构造后台工作线程管理器。
  ///
  /// Constructs a `MediaProbeWorker`.
  MediaProbeWorker() = default;

  /// 析构时等待全部活跃后台线程安全退出。
  ///
  /// Joins all remaining worker threads on destruction.
  ~MediaProbeWorker();

  MediaProbeWorker(const MediaProbeWorker&) = delete;
  MediaProbeWorker& operator=(const MediaProbeWorker&) = delete;

  /// 在独立后台线程中派发任务 `fn`，并顺带回收已完成的历史线程。
  ///
  /// Launches `fn` on a tracked background thread and reaps previously finished threads.
  ///
  /// - Parameter fn: 待在后台执行的任务闭包。Task closure to execute off the UI thread.
  void Launch(std::function<void()> fn);

  /// 阻塞等待当前所有已派发的后台线程执行完成并回收句柄。
  ///
  /// Joins and clears all currently tracked worker threads.
  void JoinAll();

 private:
  struct WorkerEntry {
    std::shared_ptr<std::atomic<bool>> done;
    std::thread thread;
  };

  std::mutex mutex_;
  std::vector<WorkerEntry> workers_;
};

}  // namespace xue_hua_navite_video_player

#endif  // XUE_HUA_NAVITE_VIDEO_PLAYER_WINDOWS_PROBE_MEDIA_PROBE_WORKER_H_
