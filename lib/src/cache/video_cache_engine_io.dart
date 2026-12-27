import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../bridge/bridge_env.dart';
import '../bridge/video_player_host_bridge.dart';
import '../core/video_source.dart';
import '../data/enums/video_cache_state.dart';
import '../data/models/video_cache_config.dart';
import '../data/models/video_cache_progress.dart';
import '../data/models/video_cache_status.dart';
import '../pigeon/player_api.g.dart';
import '../utils/temp_paths.dart';
import 'local_video_cache_server_io.dart';
import 'store/cache_eviction_manager.dart';
import 'video_cache_types.dart';

/// 原生 IO 平台缓存引擎统一调度器：
/// - **Android**：同步配置并委托给 Kotlin 原生多线程分片引擎 + Media3 `SimpleCache` (`AndroidMediaCacheManager`)；
/// - **iOS / macOS**：完整文件直通 `file://` 快路径，未完成流委托给 Swift 多线程分片 `AVAssetResourceLoaderDelegate`；
/// - **Windows / Linux**：完整文件直通 `file://` 快路径，未完成流使用 Dart [LocalVideoCacheEngine] 回环 Range 代理。
///
/// Unified native IO cache engine dispatcher routing Android to the native
/// Kotlin segmented + Media3 cache manager, Apple platforms to Swift segmented
/// `AVAssetResourceLoaderDelegate`, and Windows/Linux to [LocalVideoCacheEngine].
class PlatformVideoCacheEngine {
  /// 创建原生 IO 缓存引擎，可选注入自定义桥接实例（便于测试）。
  ///
  /// Creates an IO [PlatformVideoCacheEngine] with an optional custom [bridge].
  ///
  /// - [bridge]：测试用可选宿主桥接实例。Optional host bridge override.
  PlatformVideoCacheEngine({this._bridge});

  final VideoPlayerHostBridge? _bridge;
  final LocalVideoCacheEngine _localEngine = LocalVideoCacheEngine();
  bool _nativeConfigSynced = false;

  StreamController<VideoCacheProgress>? _progressController;
  StreamSubscription<VideoCacheProgress>? _localProgressSub;
  StreamSubscription<CacheProgressData>? _bridgeProgressSub;

  VideoPlayerHostBridge get _resolvedBridge => _bridge ?? VideoPlayerHostBridge.instance;

  /// 暴露内部纯 Dart 多线程分片缓存引擎（便于桌面端与单元测试直接校验）。
  ///
  /// Exposes the internal pure-Dart [LocalVideoCacheEngine] for desktop and tests.
  @visibleForTesting
  LocalVideoCacheEngine get localEngine => _localEngine;

  /// 当前生效的全局缓存配置。
  ///
  /// Currently active [VideoCacheConfig].
  VideoCacheConfig get config => _localEngine.config;

  /// 后台预加载实时进度广播流（汇聚桌面端 Dart 调度器与移动端/macOS 原生事件）。
  ///
  /// Broadcast stream of real-time [VideoCacheProgress] events from both desktop
  /// Dart workers and native mobile/macOS engines.
  Stream<VideoCacheProgress> get precacheProgressStream {
    final existing = _progressController;
    if (existing != null && !existing.isClosed) {
      return existing.stream;
    }
    final ctrl = StreamController<VideoCacheProgress>.broadcast(
      onListen: _attachProgressSubscriptions,
      onCancel: _detachProgressSubscriptions,
    );
    _progressController = ctrl;
    return ctrl.stream;
  }

  void _attachProgressSubscriptions() {
    _localProgressSub ??= _localEngine.precacheProgressStream.listen((event) {
      final ctrl = _progressController;
      if (ctrl != null && !ctrl.isClosed) {
        ctrl.add(event);
      }
    });
    _bridgeProgressSub ??= _resolvedBridge.cacheProgressEvents.listen((data) {
      final ctrl = _progressController;
      if (ctrl != null && !ctrl.isClosed) {
        ctrl.add(_progressFromNative(data));
      }
    });
  }

  void _detachProgressSubscriptions() {
    unawaited(_localProgressSub?.cancel());
    _localProgressSub = null;
    unawaited(_bridgeProgressSub?.cancel());
    _bridgeProgressSub = null;
  }

  bool get _usesDesktopDartProxy {
    final p = defaultTargetPlatform;
    return p == TargetPlatform.windows || p == TargetPlatform.linux || p == TargetPlatform.fuchsia;
  }

  bool get _usesAndroidNativeCache => defaultTargetPlatform == TargetPlatform.android;

  bool get _usesAppleResourceLoader {
    final p = defaultTargetPlatform;
    return p == TargetPlatform.iOS || p == TargetPlatform.macOS;
  }

  bool _isMissingNativeBinding(Object error) {
    return error is MissingPluginException || (isFlutterTestEnvironment && _bridge == null);
  }

  /// 更新缓存策略配置 [config]，并在移动端/macOS 上同步下发至原生缓存层。
  ///
  /// Updates [config] locally and synchronizes it to the native bridge on mobile/macOS.
  ///
  /// - [config]：新的全局缓存配置。Updated [VideoCacheConfig].
  Future<void> configure(VideoCacheConfig config) async {
    _nativeConfigSynced = false;
    await _localEngine.configure(config);
    if (!_usesDesktopDartProxy) {
      await _syncConfigToNative();
    }
  }

  Future<void> _ensureNativeConfigured() async {
    if (_usesDesktopDartProxy || _nativeConfigSynced) return;
    await _syncConfigToNative();
  }

  Future<void> _syncConfigToNative() async {
    final cacheDir = await _localEngine.resolveCacheDir();
    try {
      await _resolvedBridge.configureCache(
        CacheConfigRequest(
          enabled: config.enabled,
          maxCacheBytes: config.maxCacheBytes,
          maxSingleFileBytes: config.maxSingleFileBytes,
          cacheDir: cacheDir,
          enableSegmentedDownload: config.enableSegmentedDownload,
          concurrentDownloadThreads: config.concurrentDownloadThreads,
          segmentSizeBytes: config.segmentSizeBytes,
          minSegmentedFileSizeBytes: config.minSegmentedFileSizeBytes,
          prefetchAheadSegments: config.prefetchAheadSegments,
          connectTimeoutMs: config.connectTimeout.inMilliseconds,
          readTimeoutMs: config.readTimeout.inMilliseconds,
          maxRetryCount: config.maxRetryCount,
          retryBaseDelayMs: config.retryBaseDelay.inMilliseconds,
          maxConcurrentPrecacheTasks: config.maxConcurrentPrecacheTasks,
          defaultHeaders: config.defaultHeaders,
          maxCacheAgeMs: config.maxCacheAge?.inMilliseconds,
          validateContentIntegrity: config.validateContentIntegrity,
        ),
      );
      _nativeConfigSynced = true;
    } on PlatformException {
      // Safe fallback if platform does not implement native cache governance.
    } catch (error) {
      if (!_isMissingNativeBinding(error)) {
        rethrow;
      }
    }
  }

  /// 按当前平台策略为 [source] 解析播放目标（含完整文件直通、原生分片流或回环代理）。
  ///
  /// Resolves [source] into a [ResolvedVideoCacheTarget] according to the active platform strategy.
  ///
  /// - [source]：待播放的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved playback target.
  Future<ResolvedVideoCacheTarget> resolveForPlayback(NetworkVideoSource source) async {
    if (_usesDesktopDartProxy) {
      return _localEngine.resolveForPlayback(source);
    }

    await _ensureNativeConfigured();
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await _localEngine.resolveCacheDir();

    if (_usesAppleResourceLoader) {
      final enabled =
          (source.enableCache ?? config.enabled) &&
          config.maxCacheBytes > 0 &&
          config.maxSingleFileBytes > 0 &&
          !VideoCacheKeyUtils.isStreamingManifestUrl(source.url);

      if (enabled) {
        final complete = await LocalVideoCacheEngine.findCompleteFileInDir(
          cacheDir,
          cacheKey,
          maxCacheAge: config.maxCacheAge,
          isPinned: _localEngine.isPinned,
        );
        if (complete != null) {
          try {
            complete.setLastModifiedSync(DateTime.now());
          } catch (_) {}
          return ResolvedVideoCacheTarget(
            playUrl: Uri.file(complete.path).toString(),
            castUrl: source.url,
            cacheKey: cacheKey,
            headers: source.headers,
            enableCache: true,
            isCompleteFileHit: true,
          );
        }
      }

      return ResolvedVideoCacheTarget(
        playUrl: source.url,
        castUrl: source.url,
        cacheKey: cacheKey,
        headers: source.headers,
        enableCache: enabled,
      );
    }

    // Android (Progressive multi-threaded segmented cache + HLS/DASH SimpleCache).
    final enabled =
        (source.enableCache ?? config.enabled) &&
        config.maxCacheBytes > 0 &&
        config.maxSingleFileBytes > 0;
    var isCompleteHit = false;
    if (enabled) {
      try {
        isCompleteHit = await _resolvedBridge.isCached(
          CacheEntryRequest(url: source.url, cacheKey: cacheKey, cacheDir: cacheDir),
        );
      } catch (_) {}
    }

    return ResolvedVideoCacheTarget(
      playUrl: source.url,
      castUrl: source.url,
      cacheKey: cacheKey,
      headers: source.headers,
      enableCache: enabled,
      isCompleteFileHit: isCompleteHit,
    );
  }

  /// 为媒体探测（时长/封面抽帧）解析 [source] 的缓存目标（严格遵守 `source.enableCache` 开关）。
  ///
  /// Resolves a [ResolvedVideoCacheTarget] for media probing while respecting `source.enableCache`.
  ///
  /// - [source]：待探测的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved probe target.
  Future<ResolvedVideoCacheTarget> resolveForProbe(NetworkVideoSource source) async {
    if (_usesDesktopDartProxy) {
      return _localEngine.resolveForProbe(source);
    }
    await _ensureNativeConfigured();
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await _localEngine.resolveCacheDir();
    final enabled =
        (source.enableCache ?? config.enabled) &&
        config.maxCacheBytes > 0 &&
        config.maxSingleFileBytes > 0;

    // Bug #12 fix: respect `enableCache: false` on Apple before returning cached file://.
    if (_usesAppleResourceLoader && enabled) {
      final complete = await LocalVideoCacheEngine.findCompleteFileInDir(
        cacheDir,
        cacheKey,
        maxCacheAge: config.maxCacheAge,
        isPinned: _localEngine.isPinned,
      );
      if (complete != null) {
        return ResolvedVideoCacheTarget(
          playUrl: Uri.file(complete.path).toString(),
          castUrl: source.url,
          cacheKey: cacheKey,
          headers: source.headers,
          enableCache: true,
          isCompleteFileHit: true,
        );
      }
    }

    return ResolvedVideoCacheTarget(
      playUrl: source.url,
      castUrl: source.url,
      cacheKey: cacheKey,
      headers: source.headers,
      enableCache: enabled,
    );
  }

  /// 固定 [cacheKey]（引用计数加一）防止活跃播放期间被 LRU 淘汰。
  ///
  /// Increments the pin reference count for [cacheKey] across Dart and native layers.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void pin(String cacheKey) {
    _localEngine.pin(cacheKey);
    if (!_usesDesktopDartProxy) {
      _ignoreBestEffort(() => _resolvedBridge.pinCacheKey(cacheKey));
    }
  }

  /// 解除 [cacheKey] 的一次固定计数（引用计数减一）。
  ///
  /// Decrements the pin reference count for [cacheKey] across Dart and native layers.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void unpin(String cacheKey) {
    _localEngine.unpin(cacheKey);
    if (!_usesDesktopDartProxy) {
      _ignoreBestEffort(() => _resolvedBridge.unpinCacheKey(cacheKey));
    }
  }

  /// 查询 [cacheKey] 当前是否处于活跃引用计数固定状态。
  ///
  /// Returns `true` if [cacheKey] currently holds a positive pin reference count.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  bool isPinned(String cacheKey) => _localEngine.isPinned(cacheKey);

  /// 后台预加载网络媒体 [source]，可选通过 [preloadBytes] 限制首包预热字节数。
  ///
  /// Precaches [source] up to [preloadBytes] (or full file when `null`).
  ///
  /// - [source]：待预热的网络视频源。Target network video source.
  /// - [preloadBytes]：可选预加载字节数上限。Optional byte limit.
  Future<void> precache(NetworkVideoSource source, {int? preloadBytes}) async {
    final enabled =
        (source.enableCache ?? config.enabled) &&
        config.maxCacheBytes > 0 &&
        config.maxSingleFileBytes > 0;
    if (!enabled) return;

    if (_usesDesktopDartProxy) {
      await _localEngine.precache(source, preloadBytes: preloadBytes);
      return;
    }

    await _ensureNativeConfigured();
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await _localEngine.resolveCacheDir();
    final forceEnable = source.enableCache == true && !config.enabled;

    try {
      await _resolvedBridge.precache(
        PrecacheRequest(
          url: source.url,
          cacheKey: cacheKey,
          cacheDir: cacheDir,
          headers: source.headers,
          preloadBytes: preloadBytes,
          maxSingleFileBytes: config.maxSingleFileBytes,
          maxCacheBytes: config.maxCacheBytes,
          forceEnable: forceEnable,
        ),
      );
    } on PlatformException {
      // Quietly ignore background precache failures.
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        await _localEngine.precache(source, preloadBytes: preloadBytes);
      } else {
        rethrow;
      }
    }
  }

  /// 取消正在针对 [source] 执行的后台预加载任务。
  ///
  /// Cancels an active background precache task for [source].
  ///
  /// - [source]：目标网络视频源。Target network video source.
  Future<void> cancelPrecache(NetworkVideoSource source) async {
    if (_usesDesktopDartProxy) {
      await _localEngine.cancelPrecache(source);
      return;
    }
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    try {
      await _resolvedBridge.cancelPrecache(cacheKey);
    } on PlatformException {
      // Ignore.
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        await _localEngine.cancelPrecache(source);
      } else {
        rethrow;
      }
    }
  }

  /// 取消全部活跃与排队中的后台预加载任务。
  ///
  /// Cancels all active and queued background precache tasks across engines.
  Future<void> cancelAllPrecaches() async {
    await _localEngine.cancelAllPrecaches();
    if (_usesDesktopDartProxy) return;
    try {
      await _resolvedBridge.cancelAllPrecaches();
    } on PlatformException {
      // Ignore.
    } catch (error) {
      if (!_isMissingNativeBinding(error)) {
        rethrow;
      }
    }
  }

  /// 查询 [source] 是否已完成本地完整缓存（同时检查网络实况照片缓存目录）。
  ///
  /// Returns `true` if [source] is completely cached locally (including network Live Photo cache).
  ///
  /// - [source]：待查询的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：已完成完整缓存返回 `true`，否则返回 `false`。`true` if completely cached.
  Future<bool> isCached(NetworkVideoSource source) async {
    if (await _hasCachedNetworkLivePhoto(source)) {
      return true;
    }
    if (_usesDesktopDartProxy) {
      return _localEngine.isCached(source);
    }

    await _ensureNativeConfigured();
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await _localEngine.resolveCacheDir();

    if (_usesAppleResourceLoader) {
      final complete = await LocalVideoCacheEngine.findCompleteFileInDir(
        cacheDir,
        cacheKey,
        maxCacheAge: config.maxCacheAge,
        isPinned: _localEngine.isPinned,
      );
      if (complete != null) return true;
    }

    try {
      return await _resolvedBridge.isCached(
        CacheEntryRequest(url: source.url, cacheKey: cacheKey, cacheDir: cacheDir),
      );
    } on PlatformException {
      return false;
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        return _localEngine.isCached(source);
      }
      rethrow;
    }
  }

  /// 查询 [source] 的详细磁盘缓存状态与分片进度快照。
  ///
  /// Queries a detailed [VideoCacheStatus] snapshot for [source].
  ///
  /// - [source]：待查询的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：包含缓存状态、字节数与分片数的 [VideoCacheStatus]。Detailed [VideoCacheStatus].
  Future<VideoCacheStatus> getCacheStatus(NetworkVideoSource source) async {
    final livePhotoSize = await _getCachedNetworkLivePhotoSize(source);
    if (livePhotoSize != null) {
      final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
      final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
      return VideoCacheStatus(
        cacheKey: cacheKey,
        state: VideoCacheState.complete,
        cachedBytes: livePhotoSize,
        totalBytes: livePhotoSize,
        completedSegments: 1,
        totalSegments: 1,
        progress: 1.0,
      );
    }
    if (_usesDesktopDartProxy) {
      return _localEngine.getCacheStatus(source);
    }
    await _ensureNativeConfigured();
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await _localEngine.resolveCacheDir();
    try {
      final nativeStatus = await _resolvedBridge.getCacheStatus(
        CacheEntryRequest(url: source.url, cacheKey: cacheKey, cacheDir: cacheDir),
      );
      return _statusFromNative(nativeStatus);
    } on PlatformException {
      if (!_usesAndroidNativeCache) {
        return _localEngine.getCacheStatus(source);
      }
      return VideoCacheStatus(
        cacheKey: cacheKey,
        state: VideoCacheState.notCached,
        cachedBytes: 0,
        completedSegments: 0,
        progress: 0.0,
      );
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        return _localEngine.getCacheStatus(source);
      }
      rethrow;
    }
  }

  /// 统计当前磁盘缓存总字节数（包含网络实况照片缓存体积）。
  ///
  /// Returns total cached disk usage in bytes, including cached network Live Photos.
  ///
  /// 返回值 / Returns：磁盘缓存总字节数。Total cached bytes on disk.
  Future<int> getCacheSize() async {
    final livePhotoBytes = await _getNetworkLivePhotoCacheSize();
    if (_usesDesktopDartProxy) {
      return (await _localEngine.getCacheSize()) + livePhotoBytes;
    }

    await _ensureNativeConfigured();
    final cacheDir = await _localEngine.resolveCacheDir();
    try {
      final nativeSize = await _resolvedBridge.getCacheSize(cacheDir);
      return nativeSize + livePhotoBytes;
    } on PlatformException {
      if (!_usesAndroidNativeCache) {
        return (await _localEngine.getCacheSize()) + livePhotoBytes;
      }
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        return (await _localEngine.getCacheSize()) + livePhotoBytes;
      }
      rethrow;
    }
    return livePhotoBytes;
  }

  /// 删除 [source] 对应的本地缓存条目（含关联的网络实况照片缓存）。
  ///
  /// Deletes cached entries for [source], including any network Live Photo artifacts.
  ///
  /// - [source]：待删除的网络视频源。Target network video source.
  Future<void> removeCache(NetworkVideoSource source) async {
    await cancelPrecache(source);
    await _removeCachedNetworkLivePhoto(source);

    if (_usesDesktopDartProxy) {
      await _localEngine.removeCache(source);
      return;
    }

    await _ensureNativeConfigured();
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    final cacheDir = await _localEngine.resolveCacheDir();
    try {
      await _resolvedBridge.removeCache(
        CacheEntryRequest(url: source.url, cacheKey: cacheKey, cacheDir: cacheDir),
      );
    } on PlatformException {
      if (!_usesAndroidNativeCache) {
        await _localEngine.removeCache(source);
      }
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        await _localEngine.removeCache(source);
      } else {
        rethrow;
      }
    }
  }

  /// 清空所有非活跃的网络视频与网络实况照片磁盘缓存。
  ///
  /// Clears all non-pinned cached network video and Live Photo files from disk.
  Future<void> clearCache() async {
    await _clearNetworkLivePhotoCache();
    if (_usesDesktopDartProxy) {
      await _localEngine.clearCache();
      return;
    }

    await _ensureNativeConfigured();
    final cacheDir = await _localEngine.resolveCacheDir();
    try {
      await _resolvedBridge.clearCache(cacheDir);
    } on PlatformException {
      if (!_usesAndroidNativeCache) {
        await _localEngine.clearCache();
      }
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        await _localEngine.clearCache();
      } else {
        rethrow;
      }
    }
  }

  /// 清理所有超过 `config.maxCacheAge` 且未被固定的过期缓存，返回释放的总字节数。
  ///
  /// Purges all non-pinned cached entries older than `config.maxCacheAge` and returns freed bytes.
  ///
  /// 返回值 / Returns：本次清理释放的磁盘字节总数。Total freed disk space in bytes.
  Future<int> clearExpiredCache() async {
    final maxAge = config.maxCacheAge;
    if (maxAge == null) return 0;

    final livePhotoFreed = await _clearExpiredNetworkLivePhotoCache(maxAge);
    if (_usesDesktopDartProxy) {
      return (await _localEngine.clearExpiredCache()) + livePhotoFreed;
    }

    await _ensureNativeConfigured();
    final cacheDir = await _localEngine.resolveCacheDir();
    try {
      final nativeFreed = await _resolvedBridge.clearExpiredCache(cacheDir);
      return nativeFreed + livePhotoFreed;
    } on PlatformException {
      if (!_usesAndroidNativeCache) {
        return (await _localEngine.clearExpiredCache()) + livePhotoFreed;
      }
    } catch (error) {
      if (_isMissingNativeBinding(error)) {
        return (await _localEngine.clearExpiredCache()) + livePhotoFreed;
      }
      rethrow;
    }
    return livePhotoFreed;
  }

  /// 释放本地回环代理服务、进度订阅与底层缓存引擎资源。
  ///
  /// Disposes the underlying local cache engine, progress subscriptions, and proxy server.
  Future<void> dispose() async {
    _detachProgressSubscriptions();
    final ctrl = _progressController;
    _progressController = null;
    if (ctrl != null && !ctrl.isClosed) {
      await ctrl.close();
    }
    await _localEngine.dispose();
  }

  static VideoCacheState _stateFromNative(NativeCacheState native) {
    return switch (native) {
      NativeCacheState.notCached => VideoCacheState.notCached,
      NativeCacheState.partial => VideoCacheState.partial,
      NativeCacheState.downloading => VideoCacheState.downloading,
      NativeCacheState.complete => VideoCacheState.complete,
    };
  }

  static VideoCacheStatus _statusFromNative(CacheStatusData data) {
    final state = _stateFromNative(data.state);
    final cachedBytes = data.cachedBytes < 0 ? 0 : data.cachedBytes;
    final totalBytes = (data.totalBytes != null && data.totalBytes! > 0) ? data.totalBytes : null;
    final completedSegments = data.completedSegments < 0 ? 0 : data.completedSegments;
    final totalSegments = (data.totalSegments != null && data.totalSegments! > 0)
        ? data.totalSegments
        : null;
    final progress = VideoCacheStatus.computeProgress(
      state: state,
      cachedBytes: cachedBytes,
      totalBytes: totalBytes,
    );
    final lastModifiedAt = (data.lastModifiedMs != null && data.lastModifiedMs! > 0)
        ? DateTime.fromMillisecondsSinceEpoch(data.lastModifiedMs!)
        : null;
    return VideoCacheStatus(
      cacheKey: data.cacheKey,
      state: state,
      cachedBytes: cachedBytes,
      totalBytes: totalBytes,
      completedSegments: completedSegments,
      totalSegments: totalSegments,
      progress: progress,
      lastModifiedAt: lastModifiedAt,
    );
  }

  static VideoCacheProgress _progressFromNative(CacheProgressData data) {
    final state = _stateFromNative(data.state);
    final cachedBytes = data.cachedBytes < 0 ? 0 : data.cachedBytes;
    final totalBytes = (data.totalBytes != null && data.totalBytes! > 0) ? data.totalBytes : null;
    final completedSegments = data.completedSegments < 0 ? 0 : data.completedSegments;
    final totalSegments = (data.totalSegments != null && data.totalSegments! > 0)
        ? data.totalSegments
        : null;
    final progress = VideoCacheStatus.computeProgress(
      state: state,
      cachedBytes: cachedBytes,
      totalBytes: totalBytes,
    );
    return VideoCacheProgress(
      url: data.url,
      cacheKey: data.cacheKey,
      state: state,
      cachedBytes: cachedBytes,
      totalBytes: totalBytes,
      completedSegments: completedSegments,
      totalSegments: totalSegments,
      progress: progress,
      activeThreads: data.activeThreads < 0 ? 0 : data.activeThreads,
      bytesPerSecond: data.bytesPerSecond < 0 ? 0 : data.bytesPerSecond,
      errorMessage: data.errorMessage,
    );
  }

  void _ignoreBestEffort(Future<void> Function() action) {
    try {
      unawaited(action().then((_) {}, onError: (_) {}));
    } catch (_) {}
  }

  String _networkLivePhotoHash(NetworkVideoSource source) {
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    return 'net-${sha1.convert(utf8.encode('net://$rawId'))}';
  }

  bool _isNetworkLivePhotoExpired(FileStat stat, NetworkVideoSource source) {
    final maxAge = config.maxCacheAge;
    if (maxAge == null) return false;
    final rawId = VideoCacheKeyUtils.resolveRawIdentity(source, config);
    final cacheKey = VideoCacheKeyUtils.computeSha1Key(rawId);
    if (_localEngine.isPinned(cacheKey)) return false;
    return CacheEvictionManager.isExpired(stat.modified, maxAge);
  }

  Future<bool> _hasCachedNetworkLivePhoto(NetworkVideoSource source) async {
    try {
      final dirPath = await pluginLivePhotoDir();
      final prefix = _networkLivePhotoHash(source);
      final metaFile = File('$dirPath/$prefix-meta.json');
      if (!await metaFile.exists()) return false;
      final stat = await metaFile.stat();
      if (_isNetworkLivePhotoExpired(stat, source)) return false;
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<int?> _getCachedNetworkLivePhotoSize(NetworkVideoSource source) async {
    try {
      final dirPath = await pluginLivePhotoDir();
      final prefix = _networkLivePhotoHash(source);
      final metaFile = File('$dirPath/$prefix-meta.json');
      if (!await metaFile.exists()) return null;
      final stat = await metaFile.stat();
      if (_isNetworkLivePhotoExpired(stat, source)) return null;
      final dir = Directory(dirPath);
      var total = 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
        if (name.startsWith('$prefix-')) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
      return total;
    } catch (_) {
      return null;
    }
  }

  Future<void> _removeCachedNetworkLivePhoto(NetworkVideoSource source) async {
    try {
      final dir = Directory(await pluginLivePhotoDir());
      if (!await dir.exists()) return;
      final prefix = _networkLivePhotoHash(source);
      await for (final entity in dir.list(followLinks: false)) {
        final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
        if (name.startsWith('$prefix-')) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<int> _getNetworkLivePhotoCacheSize() async {
    var total = 0;
    try {
      final dir = Directory(await pluginLivePhotoDir());
      if (!await dir.exists()) return 0;
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
        if (name.startsWith('net-')) {
          try {
            total += await entity.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return total;
  }

  Future<void> _clearNetworkLivePhotoCache() async {
    try {
      final dir = Directory(await pluginLivePhotoDir());
      if (!await dir.exists()) return;
      await for (final entity in dir.list(followLinks: false)) {
        final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
        if (name.startsWith('net-')) {
          try {
            await entity.delete(recursive: true);
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  Future<int> _clearExpiredNetworkLivePhotoCache(Duration maxAge) async {
    var freed = 0;
    try {
      final dir = Directory(await pluginLivePhotoDir());
      if (!await dir.exists()) return 0;
      final now = DateTime.now();
      await for (final entity in dir.list(followLinks: false)) {
        final name = entity.uri.pathSegments.isEmpty ? '' : entity.uri.pathSegments.last;
        if (!name.startsWith('net-')) continue;
        try {
          final stat = await entity.stat();
          if (CacheEvictionManager.isExpired(stat.modified, maxAge, now: now)) {
            final size = entity is Directory
                ? await CacheEvictionManager.directoryByteSize(entity)
                : stat.size;
            await entity.delete(recursive: true);
            freed += size;
          }
        } catch (_) {}
      }
    } catch (_) {}
    return freed;
  }
}
