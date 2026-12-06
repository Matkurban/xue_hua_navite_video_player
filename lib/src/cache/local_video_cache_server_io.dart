import 'dart:async';
import 'dart:io';

import '../core/video_source.dart';
import '../data/models/video_cache_config.dart';
import '../data/models/video_cache_progress.dart';
import '../data/models/video_cache_status.dart';
import '../utils/temp_paths.dart';
import 'downloader/segmented_download_scheduler.dart';
import 'proxy/local_video_cache_proxy_server.dart';
import 'store/cache_eviction_manager.dart';
import 'store/chunked_disk_store.dart';
import 'video_cache_types.dart';

/// 纯 Dart 多线程分片磁盘缓存引擎与本机回环 (`127.0.0.1`) HTTP Range 代理门面。
///
/// 内部协调模块化子组件：
/// - [ChunkedDiskStore]：统一 Schema v2 分片落盘、断点续传与原子提升；
/// - [CachePinRegistry] & [CacheEvictionManager]：引用计数固定保护、TTL 过期清理与 LRU 淘汰；
/// - [SegmentedDownloadScheduler]：多线程分片并发调度、Seek 抢占与预加载并发队列；
/// - [LocalVideoCacheProxyServer]：本机回环 HTTP 206 Range 代理服务。
///
/// Pure-Dart multi-threaded segmented disk cache engine and loopback HTTP Range
/// proxy facade coordinating [ChunkedDiskStore], [CacheEvictionManager],
/// [SegmentedDownloadScheduler], and [LocalVideoCacheProxyServer].
class LocalVideoCacheEngine {
  VideoCacheConfig _config = VideoCacheConfig();
  final ChunkedDiskStore _store = ChunkedDiskStore();
  final CachePinRegistry _pinRegistry = CachePinRegistry();
  late final CacheEvictionManager _eviction = CacheEvictionManager(pinRegistry: _pinRegistry);
  late final SegmentedDownloadScheduler _scheduler = SegmentedDownloadScheduler(
    store: _store,
    eviction: _eviction,
    configProvider: () => _config,
  );
  late final LocalVideoCacheProxyServer _proxy = LocalVideoCacheProxyServer(
    store: _store,
    eviction: _eviction,
    scheduler: _scheduler,
    resolveCacheDir: resolveCacheDir,
    configProvider: () => _config,
  );

  /// 当前生效的全局缓存配置。
  ///
  /// Currently active [VideoCacheConfig].
  VideoCacheConfig get config => _config;

  /// 后台预加载实时进度广播流。
  ///
  /// Broadcast stream emitting real-time [VideoCacheProgress] events.
  Stream<VideoCacheProgress> get precacheProgressStream => _scheduler.progressStream;

  /// 解析当前生效的磁盘缓存根目录路径（若不存在会自动创建）。
  ///
  /// Resolves the active on-disk cache root directory, creating it if missing.
  ///
  /// 返回值 / Returns：缓存根目录绝对路径字符串。Absolute cache root directory path.
  Future<String> resolveCacheDir() async {
    final custom = _config.cacheDirectory?.trim();
    if (custom != null && custom.isNotEmpty) {
      final dir = Directory(custom);
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir.path;
    }
    return pluginMediaCacheDir();
  }

  /// 更新缓存策略配置 [config]，并在必要时执行 TTL/LRU 淘汰或清空缓存。
  ///
  /// Applies [config] and triggers TTL/LRU eviction or cache clearance as needed.
  ///
  /// - [config]：新的全局 [VideoCacheConfig] 配置对象。Updated global cache configuration.
  Future<void> configure(VideoCacheConfig config) async {
    _config = config;
    if (config.enabled && config.maxCacheBytes > 0) {
      await evictIfNeeded();
    } else if (config.maxCacheBytes == 0) {
      await clearCache();
    }
  }

  /// 引用计数加一，固定 [cacheKey] 防止活跃会话期间被 LRU 淘汰或清理。
  ///
  /// Increments the pin reference count for [cacheKey] to protect it from eviction.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void pin(String cacheKey) {
    _pinRegistry.pin(cacheKey);
  }

  /// 引用计数减一，归零后解除 [cacheKey] 的活跃固定保护。
  ///
  /// Decrements the pin reference count for [cacheKey], unpinning when zero.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void unpin(String cacheKey) {
    _pinRegistry.unpin(cacheKey);
  }

  /// 查询指定 [cacheKey] 当前是否处于活跃固定保护状态。
  ///
  /// Returns `true` if [cacheKey] currently has an active pin reference.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：处于固定状态返回 `true`，否则返回 `false`。`true` if pinned.
  bool isPinned(String cacheKey) => _pinRegistry.isPinned(cacheKey);

  /// 在 [cacheDir] 中查找 [cacheKey] 对应的 100% 完整缓存文件（严格过滤临时与分片文件）。
  ///
  /// Locates a complete non-empty cached media file for [cacheKey] in [cacheDir],
  /// ignoring `.tmp`, `.promoting`, `.part`, and `.json` files.
  ///
  /// - [cacheDir]：缓存根目录路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [maxCacheAge]：可选缓存 TTL 有效期。Optional cache TTL.
  /// - [isPinned]：可选固定状态查询回调。Optional pin-check callback.
  ///
  /// 返回值 / Returns：命中的完整缓存 [File]，未命中或已过期返回 `null`。
  /// Complete cached [File], or `null` on miss/expiration.
  static Future<File?> findCompleteFileInDir(
    String cacheDir,
    String cacheKey, {
    Duration? maxCacheAge,
    bool Function(String key)? isPinned,
  }) {
    return ChunkedDiskStore.findCompleteFileInDir(
      cacheDir,
      cacheKey,
      maxCacheAge: maxCacheAge,
      isPinned: isPinned,
    );
  }

  /// 为桌面端播放器解析 [source] 的播放目标（完整命中直返 `file://`，未完成返回本机回环代理地址）。
  ///
  /// Resolves [source] to a `file://` path on a complete hit or a `127.0.0.1` proxy URL otherwise.
  ///
  /// - [source]：待播放的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved playback target.
  Future<ResolvedVideoCacheTarget> resolveForPlayback(NetworkVideoSource source) async {
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, _config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final enabled =
        (source.enableCache ?? _config.enabled) &&
        _config.maxCacheBytes > 0 &&
        _config.maxSingleFileBytes > 0 &&
        !VideoCacheKeyUtils.isStreamingManifestUrl(source.url);

    final directHeaders = _mergeDirectHeaders(_config.defaultHeaders, source.headers);
    if (!enabled) {
      return ResolvedVideoCacheTarget(
        playUrl: source.url,
        castUrl: source.url,
        cacheKey: cacheKey,
        headers: directHeaders,
        enableCache: false,
      );
    }

    final cacheDir = await resolveCacheDir();
    final complete = await findCompleteFileInDir(
      cacheDir,
      cacheKey,
      maxCacheAge: _config.maxCacheAge,
      isPinned: _pinRegistry.isPinned,
    );
    if (complete != null) {
      ChunkedDiskStore.touchFileBestEffort(complete);
      return ResolvedVideoCacheTarget(
        playUrl: Uri.file(complete.path).toString(),
        castUrl: source.url,
        cacheKey: cacheKey,
        headers: directHeaders,
        enableCache: true,
        isCompleteFileHit: true,
      );
    }

    try {
      final ext = VideoCacheKeyUtils.inferExtension(source.url);
      final proxyUrl = await _proxy.registerAndBuildProxyUrl(
        RegisteredProxySource(url: source.url, cacheKey: cacheKey, headers: source.headers),
        ext,
      );
      if (proxyUrl != null) {
        return ResolvedVideoCacheTarget(
          playUrl: proxyUrl,
          castUrl: source.url,
          cacheKey: cacheKey,
          headers: source.headers,
          enableCache: true,
        );
      }
    } catch (_) {
      // Fallback to direct remote URL if loopback server bind is restricted.
    }

    return ResolvedVideoCacheTarget(
      playUrl: source.url,
      castUrl: source.url,
      cacheKey: cacheKey,
      headers: directHeaders,
      enableCache: false,
    );
  }

  /// 为媒体探测（时长/封面抽帧）解析 [source] 目标（遵守 `enableCache` 开关与 TTL 规则）。
  ///
  /// Resolves [source] for media probing (`file://` on complete hit when enabled, raw URL otherwise).
  ///
  /// - [source]：待探测的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved probe target.
  Future<ResolvedVideoCacheTarget> resolveForProbe(NetworkVideoSource source) async {
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, _config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final directHeaders = _mergeDirectHeaders(_config.defaultHeaders, source.headers);
    final enabled =
        (source.enableCache ?? _config.enabled) &&
        _config.maxCacheBytes > 0 &&
        _config.maxSingleFileBytes > 0;
    if (enabled) {
      final cacheDir = await resolveCacheDir();
      final complete = await findCompleteFileInDir(
        cacheDir,
        cacheKey,
        maxCacheAge: _config.maxCacheAge,
        isPinned: _pinRegistry.isPinned,
      );
      if (complete != null) {
        ChunkedDiskStore.touchFileBestEffort(complete);
        return ResolvedVideoCacheTarget(
          playUrl: Uri.file(complete.path).toString(),
          castUrl: source.url,
          cacheKey: cacheKey,
          headers: directHeaders,
          enableCache: true,
          isCompleteFileHit: true,
        );
      }
    }
    return ResolvedVideoCacheTarget(
      playUrl: source.url,
      castUrl: source.url,
      cacheKey: cacheKey,
      headers: directHeaders,
      enableCache: false,
    );
  }

  static Map<String, String>? _mergeDirectHeaders(
    Map<String, String>? defaultHeaders,
    Map<String, String>? sourceHeaders,
  ) {
    if (defaultHeaders == null || defaultHeaders.isEmpty) {
      return sourceHeaders;
    }
    if (sourceHeaders == null || sourceHeaders.isEmpty) {
      return Map<String, String>.of(defaultHeaders);
    }
    final merged = <String, String>{};
    final lowerToKey = <String, String>{};
    void putAll(Map<String, String> map) {
      map.forEach((key, value) {
        final lower = key.toLowerCase();
        final prev = lowerToKey[lower];
        if (prev != null && prev != key) {
          merged.remove(prev);
        }
        lowerToKey[lower] = key;
        merged[key] = value;
      });
    }

    putAll(defaultHeaders);
    putAll(sourceHeaders);
    return merged;
  }

  /// 后台预加载 [source] 的指定字节数（支持多线程分片并发、断点续传与实时进度推送）。
  ///
  /// Precaches [source] up to [preloadBytes] (or full file when `null`) using the
  /// multi-threaded segmented scheduler.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  /// - [preloadBytes]：可选预加载字节数上限。Optional byte limit.
  Future<void> precache(NetworkVideoSource source, {int? preloadBytes}) async {
    final enabled =
        (source.enableCache ?? _config.enabled) &&
        _config.maxCacheBytes > 0 &&
        _config.maxSingleFileBytes > 0 &&
        !VideoCacheKeyUtils.isStreamingManifestUrl(source.url);
    if (!enabled) return;

    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, _config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await resolveCacheDir();

    await _scheduler.precache(
      url: source.url,
      cacheKey: cacheKey,
      cacheDir: cacheDir,
      headers: source.headers,
      preloadBytes: preloadBytes,
    );
  }

  /// 取消正在针对 [source] 进行的后台预加载任务。
  ///
  /// Cancels an active or queued background precache task for [source].
  ///
  /// - [source]：待取消的网络视频源。Target network video source.
  Future<void> cancelPrecache(NetworkVideoSource source) async {
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, _config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    _scheduler.cancelPrecacheTasks(cacheKey);
  }

  /// 取消全部活跃与排队中的后台预加载任务。
  ///
  /// Cancels all active and queued background precache tasks.
  Future<void> cancelAllPrecaches() async {
    _scheduler.cancelAllPrecaches();
  }

  /// 查询 [source] 是否已完成 100% 磁盘落盘（只读查询，不修改 LRU 时间戳）。
  ///
  /// Returns `true` if [source] is completely cached on disk without mutating LRU timestamps.
  ///
  /// - [source]：待查询的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：已完成完整缓存返回 `true`，否则返回 `false`。`true` if completely cached.
  Future<bool> isCached(NetworkVideoSource source) async {
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, _config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await resolveCacheDir();
    var complete = await findCompleteFileInDir(
      cacheDir,
      cacheKey,
      maxCacheAge: _config.maxCacheAge,
      isPinned: _pinRegistry.isPinned,
    );
    if (complete == null) {
      await _store.tryPromoteIfComplete(
        cacheDir: cacheDir,
        cacheKey: cacheKey,
        hasActiveWriter: _hasAnyWriter,
      );
      complete = await findCompleteFileInDir(
        cacheDir,
        cacheKey,
        maxCacheAge: _config.maxCacheAge,
        isPinned: _pinRegistry.isPinned,
      );
    }
    return complete != null;
  }

  /// 查询 [source] 的详细磁盘缓存状态与分片进度快照。
  ///
  /// Returns a detailed [VideoCacheStatus] snapshot for [source].
  ///
  /// - [source]：待查询的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：包含缓存状态、字节数与分片数的 [VideoCacheStatus]。[VideoCacheStatus] snapshot.
  Future<VideoCacheStatus> getCacheStatus(NetworkVideoSource source) async {
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, _config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await resolveCacheDir();
    return _store.getCacheStatus(
      cacheDir: cacheDir,
      cacheKey: cacheKey,
      maxCacheAge: _config.maxCacheAge,
      isDownloading: _scheduler.hasActiveWriter(cacheKey),
      isPinned: _pinRegistry.isPinned,
    );
  }

  /// 递归计算当前缓存目录占用的总磁盘字节数。
  ///
  /// Computes the total disk space in bytes used inside the cache directory.
  ///
  /// 返回值 / Returns：当前缓存目录总字节数。Total cached disk usage in bytes.
  Future<int> getCacheSize() async {
    final cacheDir = await resolveCacheDir();
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return 0;
    return CacheEvictionManager.directoryByteSize(dir);
  }

  /// 取消 [source] 的预加载并删除其全部完整文件、分片目录与代理注册映射。
  ///
  /// Cancels any precache and deletes all cached artifacts and proxy registrations for [source].
  ///
  /// - [source]：待删除缓存的网络视频源。Target network video source.
  Future<void> removeCache(NetworkVideoSource source) async {
    await cancelPrecache(source);
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, _config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    await removeCacheByKey(cacheKey);
  }

  /// 按 40 位 SHA-1 [cacheKey] 原子删除对应的完整缓存文件、分片目录及代理映射。
  ///
  /// Removes all complete files, `.part` directories, and proxy source entries for [cacheKey].
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  Future<void> removeCacheByKey(String cacheKey) async {
    _scheduler.cancelKeyTasks(cacheKey);
    _proxy.unregisterSource(cacheKey);
    final cacheDir = await resolveCacheDir();
    await _store.removeCacheByKey(cacheDir, cacheKey);
  }

  /// 中止所有预下载任务并清空缓存目录中所有未被固定（unpinned）的条目。
  ///
  /// Aborts active precaches and deletes all non-pinned entries in the cache directory.
  Future<void> clearCache() async {
    _scheduler.cancelAllPrecaches();
    _proxy.clearUnpinnedSources();

    final cacheDir = await resolveCacheDir();
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        final name = CacheEvictionManager.basename(entity.path);
        final key = CacheEvictionManager.extractKeyFromEntryName(name);
        if (key != null && _pinRegistry.isPinned(key)) {
          continue;
        }
        try {
          await entity.delete(recursive: true);
        } catch (_) {}
      }
    } on FileSystemException catch (_) {}
  }

  /// 清理所有超过 `config.maxCacheAge` 且未被固定的过期缓存条目，返回释放的总字节数。
  ///
  /// Purges all non-pinned cached entries older than `config.maxCacheAge` and returns freed bytes.
  ///
  /// 返回值 / Returns：本次清理释放的磁盘字节总数。Total freed disk space in bytes.
  Future<int> clearExpiredCache() async {
    final cacheDir = await resolveCacheDir();
    return _eviction.clearExpiredCache(cacheDir, _config, hasActiveWriter: _hasAnyWriter);
  }

  /// 执行孤儿临时文件回收、TTL 过期清理与基于最近修改时间的 LRU 容量淘汰。
  ///
  /// Runs orphan temp-file GC, TTL cleanup, and LRU eviction when exceeding `maxCacheBytes`.
  Future<void> evictIfNeeded() async {
    final cacheDir = await resolveCacheDir();
    await _eviction.evictIfNeeded(cacheDir, _config, hasActiveWriter: _hasAnyWriter);
  }

  /// 关闭调度器、本机回环代理服务器并清理全部内部状态。
  ///
  /// Disposes the scheduler, loopback proxy server, and internal pin registry.
  Future<void> dispose() async {
    await _scheduler.dispose();
    await _proxy.dispose();
    _pinRegistry.clear();
  }

  bool _hasAnyWriter(String cacheKey) {
    return _proxy.hasActiveProxyWriter(cacheKey) || _scheduler.hasActiveWriter(cacheKey);
  }
}
