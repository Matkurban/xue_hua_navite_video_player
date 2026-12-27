import 'dart:async';

import '../core/live_photo_source.dart';
import '../core/video_source.dart';
import '../data/enums/video_cache_state.dart';
import '../data/models/video_cache_config.dart';
import '../data/models/video_cache_progress.dart';
import '../data/models/video_cache_status.dart';
import '../utils/live_photo_extractor.dart';
import '../utils/mime_detector.dart';
import 'video_cache_engine.dart';
import 'video_cache_types.dart';

/// 全局统一媒体缓存管理器。
///
/// 负责维护全局 [VideoCacheConfig]、生成稳定 `cacheKey`、协调各平台缓存引擎、
/// 并向上提供预热（[precache]）、状态查询（[getCacheStatus] / [isCached]）、
/// 实时进度流（[precacheProgressStream]）、体积统计（[getCacheSize]）与缓存清理能力。
///
/// Global singleton coordinator for media caching across all six platforms.
/// Manages [VideoCacheConfig], deterministic cache key generation, playback/probe
/// resolution, reference-counted pinning, segmented precaching, and eviction/cleanup.
class VideoCacheManager {
  VideoCacheManager._();

  /// 全局唯一的 [VideoCacheManager] 单例实例。
  ///
  /// Global singleton instance of [VideoCacheManager].
  static final VideoCacheManager instance = VideoCacheManager._();

  final PlatformVideoCacheEngine _engine = PlatformVideoCacheEngine();

  /// 当前生效的缓存全局配置。
  ///
  /// Currently active global [VideoCacheConfig].
  VideoCacheConfig get config => _engine.config;

  /// 平台底层缓存引擎（仅供包内调试与测试使用）。
  ///
  /// Underlying platform-specific [PlatformVideoCacheEngine] (for internal/testing use).
  PlatformVideoCacheEngine get engine => _engine;

  /// 后台预加载实时进度广播流（跨六端统一推送 [VideoCacheProgress]）。
  ///
  /// Broadcast stream emitting real-time throttled [VideoCacheProgress] updates across all platforms.
  Stream<VideoCacheProgress> get precacheProgressStream => _engine.precacheProgressStream;

  /// 更新缓存策略配置并同步至底层引擎。
  ///
  /// Applies a new [VideoCacheConfig] and synchronizes it to the backing engine.
  ///
  /// - [config]：新的全局缓存配置。Updated global cache configuration.
  Future<void> configure(VideoCacheConfig config) => _engine.configure(config);

  /// 解析网络媒体源 [source] 对应的原始业务去重标识（未哈希）。
  ///
  /// Resolves the raw pre-hash cache identity string for [source].
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：原始去重标识字符串。Raw cache identity string.
  String resolveRawCacheIdentity(NetworkVideoSource source) {
    return VideoCacheKeyUtils.resolveRawIdentity(source, _engine.config);
  }

  /// 计算网络媒体源 [source] 对应的 40 位十六进制 SHA-1 缓存键。
  ///
  /// Computes the 40-character hexadecimal SHA-1 cache key for [source].
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：40 位十六进制 SHA-1 缓存键。40-character SHA-1 cache key.
  String computeCacheKey(NetworkVideoSource source) {
    return VideoCacheKeyUtils.computeSha1Key(resolveRawCacheIdentity(source));
  }

  /// 为播放会话解析缓存目标（自动处理完整文件快路径、平台分片流与 `castUrl` 隔离）。
  ///
  /// Resolves a [ResolvedVideoCacheTarget] for playback, handling complete-file
  /// fast paths, segmented proxy/resource-loader routing, and `castUrl` isolation.
  ///
  /// - [source]：待播放的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：包含本地播放地址、投屏地址及缓存元信息的 [ResolvedVideoCacheTarget]。
  /// Resolved [ResolvedVideoCacheTarget] for playback.
  Future<ResolvedVideoCacheTarget> resolveForPlayback(NetworkVideoSource source) {
    return _engine.resolveForPlayback(source);
  }

  /// 为媒体探测（时长探测 / 封面抽帧）解析缓存目标。
  ///
  /// Resolves a [ResolvedVideoCacheTarget] for media probing (duration/covers).
  ///
  /// - [source]：待探测的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved probe target.
  Future<ResolvedVideoCacheTarget> resolveForProbe(NetworkVideoSource source) {
    return _engine.resolveForProbe(source);
  }

  /// 引用计数加一，标记指定 [cacheKey] 正在被活跃会话读取，防止被 LRU 淘汰。
  ///
  /// Increments the pin reference count for [cacheKey] to protect it from LRU eviction.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void pin(String cacheKey) => _engine.pin(cacheKey);

  /// 引用计数减一，归零后解除指定 [cacheKey] 的活跃引用保护。
  ///
  /// Decrements the pin reference count for [cacheKey], unpinning when zero.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void unpin(String cacheKey) => _engine.unpin(cacheKey);

  /// 查询 [cacheKey] 当前是否处于活跃引用计数固定状态。
  ///
  /// Returns `true` if [cacheKey] is currently pinned by an active session or probe.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  bool isPinned(String cacheKey) => _engine.isPinned(cacheKey);

  bool _isNetworkCachingEnabled(NetworkVideoSource source) {
    final cfg = _engine.config;
    return (source.enableCache ?? cfg.enabled) &&
        cfg.maxCacheBytes > 0 &&
        cfg.maxSingleFileBytes > 0;
  }

  /// 后台预热 [source] 的网络媒体数据（支持单文件实况照片自动拆分缓存），并可通过 [onProgress] 监听进度。
  ///
  /// Precaches [source] in the background, optionally limiting download to [preloadBytes]
  /// and forwarding real-time [VideoCacheProgress] updates to [onProgress].
  ///
  /// - [source]：待预加载的媒体源（非网络源或流媒体清单将安全跳过）。Target media source.
  /// - [preloadBytes]：可选预加载字节数上限；为 `null` 时预加载完整媒体。Optional byte cap.
  /// - [onProgress]：可选的实时进度回调（按该源的 `cacheKey` 过滤并在结束时自动退订）。
  ///   Optional real-time progress callback scoped to this source's `cacheKey`.
  Future<void> precache(
    VideoSource source, {
    int? preloadBytes,
    void Function(VideoCacheProgress progress)? onProgress,
  }) async {
    NetworkVideoSource? networkTarget;
    switch (source) {
      case NetworkVideoSource():
        if (!_isNetworkCachingEnabled(source)) return;
        if (MimeDetector.isCandidateLivePhotoContainer(source.identity)) {
          final extracted = await LivePhotoExtractor.tryExtractFromVideoSource(source);
          if (extracted != null) return;
        }
        networkTarget = source;
      case LivePhotoVideoSource(:final livePhoto):
        switch (livePhoto) {
          case PairedLivePhotoSource(:final video):
            if (video is NetworkVideoSource && _isNetworkCachingEnabled(video)) {
              networkTarget = video;
            }
          case SingleFileLivePhotoSource(:final source):
            if (source is NetworkVideoSource && _isNetworkCachingEnabled(source)) {
              await LivePhotoExtractor.resolve(livePhoto);
            }
            return;
          case BytesLivePhotoSource():
            await LivePhotoExtractor.resolve(livePhoto);
            return;
        }
      case FileVideoSource():
      case AssetVideoSource():
        return;
    }

    if (networkTarget == null) return;
    final key = computeCacheKey(networkTarget);
    StreamSubscription<VideoCacheProgress>? sub;
    if (onProgress != null) {
      sub = precacheProgressStream.listen((event) {
        if (event.cacheKey == key) {
          onProgress(event);
        }
      });
    }
    try {
      await _engine.precache(networkTarget, preloadBytes: preloadBytes);
    } finally {
      await sub?.cancel();
    }
  }

  /// 取消正在针对 [source] 进行的后台预加载任务。
  ///
  /// Cancels an active or queued background [precache] task for [source], if any.
  ///
  /// - [source]：目标媒体源。Target media source.
  Future<void> cancelPrecache(VideoSource source) async {
    switch (source) {
      case NetworkVideoSource():
        await _engine.cancelPrecache(source);
      case LivePhotoVideoSource(:final livePhoto):
        if (livePhoto is PairedLivePhotoSource && livePhoto.video is NetworkVideoSource) {
          await _engine.cancelPrecache(livePhoto.video as NetworkVideoSource);
        } else if (livePhoto is SingleFileLivePhotoSource &&
            livePhoto.source is NetworkVideoSource) {
          await _engine.cancelPrecache(livePhoto.source as NetworkVideoSource);
        }
      case FileVideoSource():
      case AssetVideoSource():
        return;
    }
  }

  /// 取消全部活跃与排队中的后台预加载任务。
  ///
  /// Cancels all active and queued background precache tasks.
  Future<void> cancelAllPrecaches() => _engine.cancelAllPrecaches();

  /// 查询 [source] 是否已在本地完成完整缓存。
  ///
  /// 本地文件、Asset 与内存字节实况照片始终视为已就绪并返回 `true`。
  ///
  /// Returns `true` if [source] is completely cached locally (always `true` for
  /// local files, bundled assets, and in-memory Live Photo bytes).
  ///
  /// - [source]：待查询的媒体源。Target media source.
  ///
  /// 返回值 / Returns：已完成完整缓存返回 `true`，否则返回 `false`。`true` if completely cached.
  Future<bool> isCached(VideoSource source) async {
    switch (source) {
      case NetworkVideoSource():
        return _engine.isCached(source);
      case FileVideoSource():
      case AssetVideoSource():
        return true;
      case LivePhotoVideoSource(:final livePhoto):
        return switch (livePhoto) {
          PairedLivePhotoSource(:final video) => isCached(video),
          SingleFileLivePhotoSource(:final source) => isCached(source),
          BytesLivePhotoSource() => true,
        };
    }
  }

  /// 查询 [source] 的详细本地缓存状态与分片进度快照。
  ///
  /// 本地文件、Asset 与内存字节实况照片直接返回 [VideoCacheState.complete]。
  ///
  /// Queries a detailed [VideoCacheStatus] snapshot for [source] (local files,
  /// assets, and in-memory Live Photos always report [VideoCacheState.complete]).
  ///
  /// - [source]：待查询的媒体源。Target media source.
  ///
  /// 返回值 / Returns：包含缓存状态、已缓存字节与分片数的 [VideoCacheStatus]。
  /// Detailed [VideoCacheStatus] snapshot.
  Future<VideoCacheStatus> getCacheStatus(VideoSource source) async {
    switch (source) {
      case NetworkVideoSource():
        return _engine.getCacheStatus(source);
      case FileVideoSource():
      case AssetVideoSource():
        return VideoCacheStatus(
          cacheKey: VideoCacheKeyUtils.computeSha1Key(source.identity),
          state: VideoCacheState.complete,
          cachedBytes: 0,
          completedSegments: 1,
          totalSegments: 1,
          progress: 1.0,
        );
      case LivePhotoVideoSource(:final livePhoto):
        return switch (livePhoto) {
          PairedLivePhotoSource(:final video) => getCacheStatus(video),
          SingleFileLivePhotoSource(:final source) => getCacheStatus(source),
          BytesLivePhotoSource() => VideoCacheStatus(
            cacheKey: VideoCacheKeyUtils.computeSha1Key(source.identity),
            state: VideoCacheState.complete,
            cachedBytes: 0,
            completedSegments: 1,
            totalSegments: 1,
            progress: 1.0,
          ),
        };
    }
  }

  /// 获取当前所有已缓存媒体占用的磁盘总字节数。
  ///
  /// Returns the total cached disk usage in bytes.
  ///
  /// 返回值 / Returns：当前缓存目录总字节数。Total cached bytes on disk.
  Future<int> getCacheSize() => _engine.getCacheSize();

  /// 删除指定 [source] 对应的本地缓存数据。
  ///
  /// Removes cached files associated with [source].
  ///
  /// - [source]：待清理的媒体源。Target media source.
  Future<void> removeCache(VideoSource source) async {
    switch (source) {
      case NetworkVideoSource():
        await _engine.removeCache(source);
      case LivePhotoVideoSource(:final livePhoto):
        if (livePhoto is PairedLivePhotoSource && livePhoto.video is NetworkVideoSource) {
          await _engine.removeCache(livePhoto.video as NetworkVideoSource);
        } else if (livePhoto is SingleFileLivePhotoSource &&
            livePhoto.source is NetworkVideoSource) {
          await _engine.removeCache(livePhoto.source as NetworkVideoSource);
        }
      case FileVideoSource():
      case AssetVideoSource():
        return;
    }
  }

  /// 清空所有非活跃（未被固定）的网络媒体缓存。
  ///
  /// Clears all non-pinned cached network media entries.
  Future<void> clearCache() => _engine.clearCache();

  /// 清理所有超过 `config.maxCacheAge` 且未被固定的过期缓存条目，返回释放的总字节数。
  ///
  /// Purges all non-pinned cached entries older than `config.maxCacheAge` and
  /// returns total freed bytes (`0` when `maxCacheAge == null`).
  ///
  /// 返回值 / Returns：本次清理共释放的字节总数。Total freed bytes.
  Future<int> clearExpiredCache() => _engine.clearExpiredCache();
}
