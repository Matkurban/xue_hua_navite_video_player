#include "probe/media_probe_worker.h"

namespace xue_hua_navite_video_player {

MediaProbeWorker::~MediaProbeWorker() {
  JoinAll();
}

void MediaProbeWorker::Launch(std::function<void()> fn) {
  std::vector<WorkerEntry> finished;
  auto done = std::make_shared<std::atomic<bool>>(false);
  {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = workers_.begin();
    while (it != workers_.end()) {
      if (it->done->load(std::memory_order_acquire)) {
        finished.push_back(std::move(*it));
        it = workers_.erase(it);
      } else {
        ++it;
      }
    }
    workers_.push_back(WorkerEntry{
        done,
        std::thread([done, fn = std::move(fn)]() mutable {
          fn();
          done->store(true, std::memory_order_release);
        }),
    });
  }
  for (auto& entry : finished) {
    if (entry.thread.joinable()) entry.thread.join();
  }
}

void MediaProbeWorker::JoinAll() {
  std::vector<WorkerEntry> entries;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    entries.swap(workers_);
  }
  for (auto& entry : entries) {
    if (entry.thread.joinable()) entry.thread.join();
  }
}

}  // namespace xue_hua_navite_video_player
