import 'package:flutter/foundation.dart';

import '../enums/video_cache_state.dart';

/// 单个媒体源当前本地缓存状态的不可变快照模型。
///
/// Immutable snapshot describing the current on-disk or in-memory cache status
/// of a single media source.
@immutable
class VideoCacheStatus {
  /// 规范化后的 40 位十六进制 SHA-1 缓存键。
  ///
  /// Normalized 40-character hexadecimal SHA-1 cache key.
  final String cacheKey;

  /// 当前缓存生命周期状态。
  ///
  /// Current [VideoCacheState] lifecycle value.
  final VideoCacheState state;

  /// 当前已落盘或已缓存的有效字节数。
  ///
  /// Number of valid cached bytes currently stored.
  final int cachedBytes;

  /// 媒体总字节数（未知时为 `null`）。
  ///
  /// Total media size in bytes, or `null` if unknown.
  final int? totalBytes;

  /// 已完成校验并落盘的分片数量。
  ///
  /// Count of completed segments persisted to storage.
  final int completedSegments;

  /// 媒体总分片数量（未知时为 `null`）。
  ///
  /// Total number of segments, or `null` if unknown.
  final int? totalSegments;

  /// 缓存进度比例（范围 `0.0..1.0`）。
  ///
  /// Normalized cache completion ratio clamped to `0.0..1.0`.
  final double progress;

  /// 缓存条目最近一次写入或访问时间（未知时为 `null`）。
  ///
  /// Timestamp when the cached entry was last modified or touched, or `null` if unavailable.
  final DateTime? lastModifiedAt;

  /// 创建媒体缓存状态快照对象。
  ///
  /// Creates a [VideoCacheStatus] snapshot.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [state]：当前缓存状态。Current [VideoCacheState].
  /// - [cachedBytes]：已缓存字节数（必须 `>= 0`）。Cached byte count (`>= 0`).
  /// - [totalBytes]：可选总字节数。Optional total byte count.
  /// - [completedSegments]：已完成分片数（必须 `>= 0`）。Completed segment count (`>= 0`).
  /// - [totalSegments]：可选总分片数。Optional total segment count.
  /// - [progress]：缓存完成进度（`0.0..1.0`）。Completion ratio in `0.0..1.0`.
  /// - [lastModifiedAt]：可选最近修改时间。Optional last modification timestamp.
  const VideoCacheStatus({
    required this.cacheKey,
    required this.state,
    required this.cachedBytes,
    this.totalBytes,
    required this.completedSegments,
    this.totalSegments,
    required this.progress,
    this.lastModifiedAt,
  }) : assert(cachedBytes >= 0, 'cachedBytes must be >= 0'),
       assert(completedSegments >= 0, 'completedSegments must be >= 0'),
       assert(progress >= 0.0 && progress <= 1.0, 'progress must be within 0.0..1.0');

  /// 该媒体是否已完成 100% 本地缓存。
  ///
  /// Whether this media entry is 100% cached ([state] == [VideoCacheState.complete]).
  bool get isComplete => state == VideoCacheState.complete;

  /// 创建替换部分字段后的新 [VideoCacheStatus] 实例。
  ///
  /// Returns a copy of this status with the specified fields replaced.
  ///
  /// - [cacheKey]：替换后的缓存键。Updated cache key.
  /// - [state]：替换后的缓存状态。Updated cache state.
  /// - [cachedBytes]：替换后的已缓存字节数。Updated cached bytes.
  /// - [totalBytes]：替换后的总字节数。Updated total bytes.
  /// - [clearTotalBytes]：为 `true` 时将 [totalBytes] 置为 `null`。Clears [totalBytes] when `true`.
  /// - [completedSegments]：替换后的已完成分片数。Updated completed segments.
  /// - [totalSegments]：替换后的总分片数。Updated total segments.
  /// - [clearTotalSegments]：为 `true` 时将 [totalSegments] 置为 `null`。Clears [totalSegments] when `true`.
  /// - [progress]：替换后的进度比例。Updated progress ratio.
  /// - [lastModifiedAt]：替换后的最近修改时间。Updated last modified timestamp.
  /// - [clearLastModifiedAt]：为 `true` 时将 [lastModifiedAt] 置为 `null`。Clears [lastModifiedAt] when `true`.
  ///
  /// 返回值 / Returns：合并后的新 [VideoCacheStatus] 对象。Updated [VideoCacheStatus] copy.
  VideoCacheStatus copyWith({
    String? cacheKey,
    VideoCacheState? state,
    int? cachedBytes,
    int? totalBytes,
    bool clearTotalBytes = false,
    int? completedSegments,
    int? totalSegments,
    bool clearTotalSegments = false,
    double? progress,
    DateTime? lastModifiedAt,
    bool clearLastModifiedAt = false,
  }) {
    return VideoCacheStatus(
      cacheKey: cacheKey ?? this.cacheKey,
      state: state ?? this.state,
      cachedBytes: cachedBytes ?? this.cachedBytes,
      totalBytes: clearTotalBytes ? null : (totalBytes ?? this.totalBytes),
      completedSegments: completedSegments ?? this.completedSegments,
      totalSegments: clearTotalSegments ? null : (totalSegments ?? this.totalSegments),
      progress: progress ?? this.progress,
      lastModifiedAt: clearLastModifiedAt ? null : (lastModifiedAt ?? this.lastModifiedAt),
    );
  }

  /// 根据字节数与状态计算规范化的进度比例（`0.0..1.0`）。
  ///
  /// Computes a clamped normalized progress ratio (`0.0..1.0`) from [state],
  /// [cachedBytes], and optional [totalBytes].
  ///
  /// - [state]：当前缓存状态。Current cache state.
  /// - [cachedBytes]：已缓存字节数。Cached bytes so far.
  /// - [totalBytes]：总字节数（未知时为 `null`）。Total byte length, or `null`.
  ///
  /// 返回值 / Returns：落在 `0.0..1.0` 范围内的进度浮点数。Normalized progress value in `0.0..1.0`.
  static double computeProgress({
    required VideoCacheState state,
    required int cachedBytes,
    int? totalBytes,
  }) {
    if (state == VideoCacheState.complete) return 1.0;
    if (totalBytes == null || totalBytes <= 0) return 0.0;
    return (cachedBytes / totalBytes).clamp(0.0, 1.0);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VideoCacheStatus &&
          other.cacheKey == cacheKey &&
          other.state == state &&
          other.cachedBytes == cachedBytes &&
          other.totalBytes == totalBytes &&
          other.completedSegments == completedSegments &&
          other.totalSegments == totalSegments &&
          other.progress == progress &&
          other.lastModifiedAt == lastModifiedAt;

  @override
  int get hashCode => Object.hash(
    cacheKey,
    state,
    cachedBytes,
    totalBytes,
    completedSegments,
    totalSegments,
    progress,
    lastModifiedAt,
  );

  @override
  String toString() =>
      'VideoCacheStatus(cacheKey: $cacheKey, state: $state, '
      'cachedBytes: $cachedBytes, totalBytes: $totalBytes, '
      'completedSegments: $completedSegments, totalSegments: $totalSegments, '
      'progress: ${progress.toStringAsFixed(3)}, lastModifiedAt: $lastModifiedAt)';
}
