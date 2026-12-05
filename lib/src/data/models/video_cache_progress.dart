import 'package:flutter/foundation.dart';

import '../enums/video_cache_state.dart';

/// 后台预加载任务的实时进度事件模型。
///
/// Immutable real-time progress event emitted during background media precaching.
@immutable
class VideoCacheProgress {
  /// 目标网络媒体的原始 URL。
  ///
  /// Original target network media URL.
  final String url;

  /// 规范化后的 40 位十六进制 SHA-1 缓存键。
  ///
  /// Normalized 40-character hexadecimal SHA-1 cache key.
  final String cacheKey;

  /// 当前缓存任务所处的生命周期状态。
  ///
  /// Current [VideoCacheState] of the precache task.
  final VideoCacheState state;

  /// 截至当前已写入的有效字节总数。
  ///
  /// Cumulative valid bytes cached so far.
  final int cachedBytes;

  /// 目标媒体总字节数（未知时为 `null`）。
  ///
  /// Total target media size in bytes, or `null` if unknown.
  final int? totalBytes;

  /// 已完成落盘的分片数量。
  ///
  /// Number of completed segments persisted so far.
  final int completedSegments;

  /// 总分片数量（未知时为 `null`）。
  ///
  /// Total segment count, or `null` if unknown.
  final int? totalSegments;

  /// 规范化下载进度比例（范围 `0.0..1.0`）。
  ///
  /// Normalized download completion ratio in `0.0..1.0`.
  final double progress;

  /// 当前正在并发工作的下载线程数。
  ///
  /// Number of currently active concurrent download worker threads.
  final int activeThreads;

  /// 实时估算下载速率（字节/秒）。
  ///
  /// Rolling download throughput in bytes per second.
  final double bytesPerSecond;

  /// 任务失败或被异常中断时的错误描述信息（正常时为 `null`）。
  ///
  /// Optional error message when a precache task fails, or `null` otherwise.
  final String? errorMessage;

  /// 创建预加载实时进度事件对象。
  ///
  /// Creates a [VideoCacheProgress] event.
  ///
  /// - [url]：目标网络媒体 URL。Target network media URL.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [state]：当前缓存状态。Current [VideoCacheState].
  /// - [cachedBytes]：已缓存字节数（必须 `>= 0`）。Cached byte count (`>= 0`).
  /// - [totalBytes]：可选总字节数。Optional total byte count.
  /// - [completedSegments]：已完成分片数（必须 `>= 0`）。Completed segment count (`>= 0`).
  /// - [totalSegments]：可选总分片数。Optional total segment count.
  /// - [progress]：进度比例（`0.0..1.0`）。Completion ratio in `0.0..1.0`.
  /// - [activeThreads]：活跃并发线程数（必须 `>= 0`）。Active thread count (`>= 0`).
  /// - [bytesPerSecond]：下载速率（字节/秒，必须 `>= 0`）。Throughput in bytes/sec (`>= 0`).
  /// - [errorMessage]：可选错误信息。Optional error message.
  const VideoCacheProgress({
    required this.url,
    required this.cacheKey,
    required this.state,
    required this.cachedBytes,
    this.totalBytes,
    required this.completedSegments,
    this.totalSegments,
    required this.progress,
    required this.activeThreads,
    required this.bytesPerSecond,
    this.errorMessage,
  }) : assert(cachedBytes >= 0, 'cachedBytes must be >= 0'),
       assert(completedSegments >= 0, 'completedSegments must be >= 0'),
       assert(progress >= 0.0 && progress <= 1.0, 'progress must be within 0.0..1.0'),
       assert(activeThreads >= 0, 'activeThreads must be >= 0'),
       assert(bytesPerSecond >= 0.0, 'bytesPerSecond must be >= 0');

  /// 创建替换部分字段后的新 [VideoCacheProgress] 实例。
  ///
  /// Returns a copy of this progress snapshot with the given fields replaced.
  ///
  /// - [url]：替换后的 URL。Updated URL.
  /// - [cacheKey]：替换后的缓存键。Updated cache key.
  /// - [state]：替换后的状态。Updated state.
  /// - [cachedBytes]：替换后的已缓存字节数。Updated cached bytes.
  /// - [totalBytes]：替换后的总字节数。Updated total bytes.
  /// - [clearTotalBytes]：为 `true` 时将 [totalBytes] 置为 `null`。Clears [totalBytes] when `true`.
  /// - [completedSegments]：替换后的已完成分片数。Updated completed segments.
  /// - [totalSegments]：替换后的总分片数。Updated total segments.
  /// - [clearTotalSegments]：为 `true` 时将 [totalSegments] 置为 `null`。Clears [totalSegments] when `true`.
  /// - [progress]：替换后的进度比例。Updated progress ratio.
  /// - [activeThreads]：替换后的活跃线程数。Updated active thread count.
  /// - [bytesPerSecond]：替换后的下载速率。Updated throughput in bytes/sec.
  /// - [errorMessage]：替换后的错误信息。Updated error message.
  /// - [clearErrorMessage]：为 `true` 时将 [errorMessage] 置为 `null`。Clears [errorMessage] when `true`.
  ///
  /// 返回值 / Returns：合并后的新 [VideoCacheProgress] 对象。Updated [VideoCacheProgress] copy.
  VideoCacheProgress copyWith({
    String? url,
    String? cacheKey,
    VideoCacheState? state,
    int? cachedBytes,
    int? totalBytes,
    bool clearTotalBytes = false,
    int? completedSegments,
    int? totalSegments,
    bool clearTotalSegments = false,
    double? progress,
    int? activeThreads,
    double? bytesPerSecond,
    String? errorMessage,
    bool clearErrorMessage = false,
  }) {
    return VideoCacheProgress(
      url: url ?? this.url,
      cacheKey: cacheKey ?? this.cacheKey,
      state: state ?? this.state,
      cachedBytes: cachedBytes ?? this.cachedBytes,
      totalBytes: clearTotalBytes ? null : (totalBytes ?? this.totalBytes),
      completedSegments: completedSegments ?? this.completedSegments,
      totalSegments: clearTotalSegments ? null : (totalSegments ?? this.totalSegments),
      progress: progress ?? this.progress,
      activeThreads: activeThreads ?? this.activeThreads,
      bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
      errorMessage: clearErrorMessage ? null : (errorMessage ?? this.errorMessage),
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VideoCacheProgress &&
          other.url == url &&
          other.cacheKey == cacheKey &&
          other.state == state &&
          other.cachedBytes == cachedBytes &&
          other.totalBytes == totalBytes &&
          other.completedSegments == completedSegments &&
          other.totalSegments == totalSegments &&
          other.progress == progress &&
          other.activeThreads == activeThreads &&
          other.bytesPerSecond == bytesPerSecond &&
          other.errorMessage == errorMessage;

  @override
  int get hashCode => Object.hash(
    url,
    cacheKey,
    state,
    cachedBytes,
    totalBytes,
    completedSegments,
    totalSegments,
    progress,
    activeThreads,
    bytesPerSecond,
    errorMessage,
  );

  @override
  String toString() =>
      'VideoCacheProgress(url: $url, cacheKey: $cacheKey, state: $state, '
      'cachedBytes: $cachedBytes, totalBytes: $totalBytes, '
      'completedSegments: $completedSegments, totalSegments: $totalSegments, '
      'progress: ${progress.toStringAsFixed(3)}, activeThreads: $activeThreads, '
      'bytesPerSecond: ${bytesPerSecond.toStringAsFixed(1)}, errorMessage: $errorMessage)';
}
