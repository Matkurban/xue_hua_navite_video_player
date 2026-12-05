/// 网络媒体磁盘缓存状态枚举。
///
/// Lifecycle state of a network media entry in the local cache.
enum VideoCacheState {
  /// 本地磁盘或内存中尚未存在任何缓存数据。
  ///
  /// No cached data exists on disk or in memory for this media entry.
  notCached,

  /// 已缓存部分分片数据，尚未达到 100% 完成，且当前无活跃下载任务。
  ///
  /// One or more segments are cached locally, not yet complete, and not actively downloading.
  partial,

  /// 正在通过单连接或多线程分片调度器活跃下载/预热中。
  ///
  /// Actively downloading or precaching via single-connection or segmented workers.
  downloading,

  /// 已 100% 完整落盘（或生成完整 Web Blob），可直接零网络离线播放。
  ///
  /// 100% cached and promoted to a complete playable file (or complete Web Blob).
  complete,
}
