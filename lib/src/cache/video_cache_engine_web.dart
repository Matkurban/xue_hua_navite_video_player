import 'dart:async';
import 'dart:collection';
import 'dart:js_interop';
import 'dart:math';
import 'dart:typed_data';

import 'package:web/web.dart' as html;

import '../bridge/video_player_host_bridge.dart';
import '../core/video_source.dart';
import '../data/enums/video_cache_state.dart';
import '../data/models/video_cache_config.dart';
import '../data/models/video_cache_progress.dart';
import '../data/models/video_cache_status.dart';
import 'video_cache_types.dart';

class _WebCachedBlobEntry {
  final String blobUrl;
  final int byteLength;
  final int totalBytes;
  final bool isComplete;
  int lastTouchedMs;

  _WebCachedBlobEntry({
    required this.blobUrl,
    required this.byteLength,
    required this.totalBytes,
    required this.isComplete,
    required this.lastTouchedMs,
  });
}

class _WebPrecacheJob {
  final NetworkVideoSource source;
  final String cacheKey;
  int? preloadBytes;
  final Completer<void> completer = Completer<void>();
  final List<html.AbortController> controllers = <html.AbortController>[];
  bool cancelled = false;
  int cachedBytes = 0;
  int? totalBytes;
  int completedSegments = 0;
  int? totalSegments;

  _WebPrecacheJob({required this.source, required this.cacheKey, this.preloadBytes});

  html.AbortController createController() {
    final c = html.AbortController();
    controllers.add(c);
    return c;
  }

  void cancel() {
    cancelled = true;
    for (final c in List<html.AbortController>.of(controllers)) {
      try {
        c.abort();
      } catch (_) {}
    }
    controllers.clear();
  }
}

/// Web / WASM 平台多线程分片预加载与内存 LRU `Blob` 缓存引擎。
///
/// 核心能力：
/// - 支持并发 `window.fetch` Range 分片下载（由 `enableSegmentedDownload` 与 `concurrentDownloadThreads` 控制），
///   当跨域未暴露 `Accept-Ranges`/`Content-Range` 或文件小于 `minSegmentedFileSizeBytes` 时自动回退单连接 `fetch`；
/// - 严格校验 `Content-Length` 与 `maxSingleFileBytes`，遵循 `preloadBytes` 上限与 `maxConcurrentPrecacheTasks` 队列；
/// - 采用引用计数 `pin/unpin` 保护活跃 `<video>` 播放中的 `Blob`（`clearCache` 与 `clearExpiredCache` 均跳过已固定条目）。
///
/// Web / WASM cache engine supporting concurrent `window.fetch` Range segmented
/// precaching, in-memory LRU `Blob` storage, TTL expiration, reference-counted
/// pinning, and throttled [VideoCacheProgress] streaming.
class PlatformVideoCacheEngine {
  /// 创建 Web 平台缓存引擎实例。
  ///
  /// Creates a Web [PlatformVideoCacheEngine] instance.
  ///
  /// - [bridge]：可选宿主桥接实例（Web 端未使用）。Optional host bridge (unused on Web).
  PlatformVideoCacheEngine({VideoPlayerHostBridge? bridge});

  VideoCacheConfig _config = VideoCacheConfig();
  final Map<String, _WebCachedBlobEntry> _entries = <String, _WebCachedBlobEntry>{};
  final Map<String, int> _pinCounts = <String, int>{};
  final Map<String, _WebPrecacheJob> _activeJobs = <String, _WebPrecacheJob>{};
  final Queue<_WebPrecacheJob> _pendingJobs = Queue<_WebPrecacheJob>();
  final StreamController<VideoCacheProgress> _progressController =
      StreamController<VideoCacheProgress>.broadcast();

  /// 当前生效的全局缓存配置。
  ///
  /// Currently active [VideoCacheConfig].
  VideoCacheConfig get config => _config;

  /// 后台预加载实时进度广播流。
  ///
  /// Broadcast stream of real-time [VideoCacheProgress] events.
  Stream<VideoCacheProgress> get precacheProgressStream => _progressController.stream;

  /// 更新缓存配置 [config]，并在关闭缓存或容量缩小时触发清理或 LRU/TTL 淘汰。
  ///
  /// Applies [config], clearing unpinned entries if disabled or evicting excess blobs.
  ///
  /// - [config]：新的全局缓存配置。Updated [VideoCacheConfig].
  Future<void> configure(VideoCacheConfig config) async {
    _config = config;
    if (!config.enabled || config.maxCacheBytes == 0) {
      await clearCache();
    } else {
      _evictIfNeeded();
    }
  }

  /// 为播放会话解析缓存目标：若命中有效且未过期的完整 `Blob` 缓存则返回 `blob:` 地址。
  ///
  /// Resolves [source] to a cached `blob:` URL when complete and non-expired,
  /// otherwise falls back to the original network URL while preserving `castUrl`.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved playback target.
  Future<ResolvedVideoCacheTarget> resolveForPlayback(NetworkVideoSource source) async {
    final enabled =
        (source.enableCache ?? _config.enabled) &&
        _config.maxCacheBytes > 0 &&
        _config.maxSingleFileBytes > 0;
    final key = VideoCacheKeyUtils.computeSha1Key(
      VideoCacheKeyUtils.resolveRawIdentity(source, _config),
    );
    if (enabled) {
      final hit = _getValidEntry(key);
      if (hit != null && hit.isComplete) {
        hit.lastTouchedMs = DateTime.now().millisecondsSinceEpoch;
        return ResolvedVideoCacheTarget(
          playUrl: hit.blobUrl,
          castUrl: source.url,
          cacheKey: key,
          headers: source.headers,
          enableCache: true,
          isCompleteFileHit: true,
        );
      }
    }
    return ResolvedVideoCacheTarget(
      playUrl: source.url,
      castUrl: source.url,
      cacheKey: key,
      headers: source.headers,
      enableCache: enabled,
    );
  }

  /// 为媒体探测解析目标（委托至 [resolveForPlayback]）。
  ///
  /// Resolves a probe target via [resolveForPlayback].
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved probe target.
  Future<ResolvedVideoCacheTarget> resolveForProbe(NetworkVideoSource source) {
    return resolveForPlayback(source);
  }

  /// 引用计数加一，固定 [cacheKey] 防止活跃播放中的 `Blob` 被淘汰或清空。
  ///
  /// Increments the pin reference count for [cacheKey] to protect its `Blob` URL.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void pin(String cacheKey) {
    _pinCounts[cacheKey] = (_pinCounts[cacheKey] ?? 0) + 1;
  }

  /// 引用计数减一，归零后解除 [cacheKey] 的淘汰保护。
  ///
  /// Decrements the pin reference count for [cacheKey], removing protection at zero.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void unpin(String cacheKey) {
    final current = _pinCounts[cacheKey] ?? 0;
    if (current <= 1) {
      _pinCounts.remove(cacheKey);
    } else {
      _pinCounts[cacheKey] = current - 1;
    }
  }

  /// 查询 [cacheKey] 当前是否处于活跃引用计数固定状态。
  ///
  /// Returns `true` if [cacheKey] currently holds a positive pin reference count.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  bool isPinned(String cacheKey) => _isPinned(cacheKey);

  bool _isPinned(String cacheKey) => (_pinCounts[cacheKey] ?? 0) > 0;

  /// 使用浏览器 `fetch` API 并发分片（或回退单连接）预下载 [source] 并存入内存 LRU `Blob` 缓存。
  ///
  /// Precaches [source] into an in-memory `Blob` Object URL using concurrent
  /// Range `fetch` requests when supported, or single-connection fallback otherwise.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  /// - [preloadBytes]：可选预加载字节数上限。Optional byte limit.
  Future<void> precache(NetworkVideoSource source, {int? preloadBytes}) async {
    final enabled =
        (source.enableCache ?? _config.enabled) &&
        _config.maxCacheBytes > 0 &&
        _config.maxSingleFileBytes > 0;
    if (!enabled || VideoCacheKeyUtils.isStreamingManifestUrl(source.url)) return;

    final key = VideoCacheKeyUtils.computeSha1Key(
      VideoCacheKeyUtils.resolveRawIdentity(source, _config),
    );
    final normalizedPreload = (preloadBytes != null && preloadBytes > 0) ? preloadBytes : null;
    final existing = _getValidEntry(key);
    if (existing != null &&
        (existing.isComplete ||
            (normalizedPreload != null && existing.byteLength >= normalizedPreload))) {
      final state = existing.isComplete ? VideoCacheState.complete : VideoCacheState.partial;
      _emitProgress(
        VideoCacheProgress(
          url: source.url,
          cacheKey: key,
          state: state,
          cachedBytes: existing.byteLength,
          totalBytes: existing.totalBytes,
          completedSegments: existing.isComplete ? 1 : 0,
          totalSegments: 1,
          progress: existing.isComplete
              ? 1.0
              : (existing.totalBytes > 0
                    ? (existing.byteLength / existing.totalBytes).clamp(0.0, 1.0)
                    : 0.0),
          activeThreads: 0,
          bytesPerSecond: 0,
        ),
      );
      return;
    }

    final active = _activeJobs[key];
    if (active != null &&
        !active.cancelled &&
        _preloadCoversRequest(active.preloadBytes, normalizedPreload)) {
      return active.completer.future;
    }
    for (final pending in _pendingJobs) {
      if (pending.cacheKey == key && !pending.cancelled) {
        if (!_preloadCoversRequest(pending.preloadBytes, normalizedPreload)) {
          pending.preloadBytes = _mergePreloadBytes(pending.preloadBytes, normalizedPreload);
        }
        return pending.completer.future;
      }
    }

    final job = _WebPrecacheJob(source: source, cacheKey: key, preloadBytes: normalizedPreload);
    _pendingJobs.addLast(job);
    _pumpQueue();
    return job.completer.future;
  }

  static bool _preloadCoversRequest(int? existingPreload, int? requestedPreload) {
    final existingCap = (existingPreload != null && existingPreload > 0) ? existingPreload : null;
    final requestedCap = (requestedPreload != null && requestedPreload > 0)
        ? requestedPreload
        : null;
    if (existingCap == null) return true;
    if (requestedCap == null) return false;
    return existingCap >= requestedCap;
  }

  static int? _mergePreloadBytes(int? a, int? b) {
    final capA = (a != null && a > 0) ? a : null;
    final capB = (b != null && b > 0) ? b : null;
    if (capA == null || capB == null) return null;
    return max(capA, capB);
  }

  _WebPrecacheJob? _takeNextRunnableJob() {
    _pendingJobs.removeWhere((job) {
      if (job.cancelled) {
        if (!job.completer.isCompleted) job.completer.complete();
        return true;
      }
      return false;
    });
    _WebPrecacheJob? chosen;
    for (final job in _pendingJobs) {
      if (!_activeJobs.containsKey(job.cacheKey)) {
        chosen = job;
        break;
      }
    }
    if (chosen != null) {
      _pendingJobs.remove(chosen);
    }
    return chosen;
  }

  void _pumpQueue() {
    while (_activeJobs.length < _config.maxConcurrentPrecacheTasks && _pendingJobs.isNotEmpty) {
      final job = _takeNextRunnableJob();
      if (job == null) break;
      _activeJobs[job.cacheKey] = job;
      unawaited(
        _runPrecacheJob(job).whenComplete(() {
          if (identical(_activeJobs[job.cacheKey], job)) {
            _activeJobs.remove(job.cacheKey);
          }
          if (!job.completer.isCompleted) job.completer.complete();
          _pumpQueue();
        }),
      );
    }
  }

  static final Random _jitterRng = Random();

  static bool _isRetryableStatus(int status) =>
      status == 408 || status == 429 || (status >= 500 && status < 600);

  Duration _computeBackoff(int attempt) {
    final baseMs = _config.retryBaseDelay.inMilliseconds;
    if (baseMs <= 0) return Duration.zero;
    final shift = (attempt - 1).clamp(0, 6);
    final expMs = baseMs * (1 << shift);
    final jitter = expMs > 0 ? _jitterRng.nextInt(max(1, expMs ~/ 4)) : 0;
    return Duration(milliseconds: expMs + jitter);
  }

  Future<html.Response?> _fetchWithRetry(
    _WebPrecacheJob job,
    String url,
    Map<String, String> mergedHeaders, {
    String? range,
  }) async {
    var attempt = 0;
    while (!job.cancelled) {
      try {
        final ctrl = job.createController();
        final headersInit = _buildFetchHeaders(mergedHeaders, range: range);
        final res = await html.window
            .fetch(url.toJS, html.RequestInit(signal: ctrl.signal, headers: headersInit))
            .toDart;
        if (job.cancelled) return null;
        if (_isRetryableStatus(res.status) && attempt < _config.maxRetryCount) {
          try {
            await res.body?.cancel().toDart;
          } catch (_) {}
          attempt++;
          await Future<void>.delayed(_computeBackoff(attempt));
          continue;
        }
        return res;
      } catch (_) {
        if (job.cancelled) return null;
        if (attempt < _config.maxRetryCount) {
          attempt++;
          await Future<void>.delayed(_computeBackoff(attempt));
          continue;
        }
        return null;
      }
    }
    return null;
  }

  static int? _parseContentRangeTotal(String? cr) {
    if (cr == null) return null;
    final slash = cr.lastIndexOf('/');
    if (slash <= 0 || slash >= cr.length - 1) return null;
    return int.tryParse(cr.substring(slash + 1).trim());
  }

  Future<void> _runPrecacheJob(_WebPrecacheJob job) async {
    final source = job.source;
    final key = job.cacheKey;
    final mergedHeaders = _mergeHeaders(_config.defaultHeaders, source.headers);
    final startedAtMs = DateTime.now().millisecondsSinceEpoch;

    try {
      // Probe metadata using Range: bytes=0-0 when segmented download is enabled.
      int? totalLength;
      String contentType = 'video/mp4';
      bool supportsRange = false;

      if (_config.enableSegmentedDownload && _config.concurrentDownloadThreads > 1) {
        final probeRes = await _fetchWithRetry(job, source.url, mergedHeaders, range: 'bytes=0-0');
        if (job.cancelled) return;
        if (probeRes != null && probeRes.ok) {
          contentType = probeRes.headers.get('content-type') ?? contentType;
          final cr = probeRes.headers.get('content-range');
          if (probeRes.status == 206 && cr != null) {
            supportsRange = true;
            totalLength = _parseContentRangeTotal(cr);
          } else {
            final cl = probeRes.headers.get('content-length');
            totalLength = cl != null ? int.tryParse(cl.trim()) : null;
            final ar = (probeRes.headers.get('accept-ranges') ?? '').toLowerCase();
            supportsRange = ar.contains('bytes');
          }
          // Cancel body immediately on 200 OK (and drain/cancel 206) to prevent stream leaks.
          try {
            await probeRes.body?.cancel().toDart;
          } catch (_) {}
        }
      }

      job.totalBytes = totalLength;

      // Check maxSingleFileBytes before downloading full payload.
      if (totalLength != null && totalLength > _config.maxSingleFileBytes) {
        return;
      }

      final int effectiveEnd;
      if (totalLength != null && totalLength > 0) {
        effectiveEnd = (job.preloadBytes != null && job.preloadBytes! > 0)
            ? min(job.preloadBytes!, totalLength)
            : totalLength;
      } else {
        effectiveEnd = (job.preloadBytes != null && job.preloadBytes! > 0)
            ? min(job.preloadBytes!, _config.maxSingleFileBytes)
            : _config.maxSingleFileBytes;
      }

      final chunkSize = _config.segmentSizeBytes;
      final useSegmented =
          _config.enableSegmentedDownload &&
          _config.concurrentDownloadThreads > 1 &&
          supportsRange &&
          totalLength != null &&
          totalLength >= _config.minSegmentedFileSizeBytes &&
          effectiveEnd > chunkSize;

      if (useSegmented) {
        final chunkCount = (effectiveEnd + chunkSize - 1) ~/ chunkSize;
        job.totalSegments = chunkCount;
        final buffers = List<Uint8List?>.filled(chunkCount, null);
        var nextIdx = 0;
        var activeThreads = 0;
        var failed = false;
        Uint8List? full200FallbackBytes;
        var fallbackToSingle200 = false;

        Future<void> worker() async {
          while (!job.cancelled && !failed && !fallbackToSingle200) {
            if (nextIdx >= chunkCount) break;
            final idx = nextIdx++;
            final start = idx * chunkSize;
            final endInclusive = min(effectiveEnd - 1, (idx + 1) * chunkSize - 1);
            activeThreads++;
            try {
              final res = await _fetchWithRetry(
                job,
                source.url,
                mergedHeaders,
                range: 'bytes=$start-$endInclusive',
              );
              if (res == null || !res.ok || job.cancelled) {
                failed = true;
                return;
              }
              // Strictly validate HTTP 206 Partial Content; never concatenate full 200 bodies.
              if (res.status == 200) {
                if (!fallbackToSingle200) {
                  fallbackToSingle200 = true;
                  final cl = res.headers.get('content-length');
                  final declared = cl != null ? int.tryParse(cl.trim()) : null;
                  if (declared != null && declared > _config.maxSingleFileBytes) {
                    try {
                      await res.body?.cancel().toDart;
                    } catch (_) {}
                    failed = true;
                    return;
                  }
                  final ab = await res.arrayBuffer().toDart;
                  var raw = ab.toDart.asUint8List();
                  if (job.preloadBytes != null &&
                      job.preloadBytes! > 0 &&
                      raw.length > job.preloadBytes!) {
                    raw = Uint8List.sublistView(raw, 0, job.preloadBytes!);
                  }
                  if (raw.length <= _config.maxSingleFileBytes) {
                    full200FallbackBytes = raw;
                  } else {
                    failed = true;
                  }
                } else {
                  try {
                    await res.body?.cancel().toDart;
                  } catch (_) {}
                }
                return;
              }
              if (res.status != 206) {
                try {
                  await res.body?.cancel().toDart;
                } catch (_) {}
                failed = true;
                return;
              }

              final ab = await res.arrayBuffer().toDart;
              final chunkBytes = ab.toDart.asUint8List();
              buffers[idx] = chunkBytes;
              job.cachedBytes += chunkBytes.length;
              job.completedSegments++;

              final elapsedSec = max(
                0.05,
                (DateTime.now().millisecondsSinceEpoch - startedAtMs) / 1000.0,
              );
              _emitProgress(
                VideoCacheProgress(
                  url: source.url,
                  cacheKey: key,
                  state: VideoCacheState.downloading,
                  cachedBytes: job.cachedBytes,
                  totalBytes: totalLength,
                  completedSegments: job.completedSegments,
                  totalSegments: chunkCount,
                  progress: (job.cachedBytes / totalLength!).clamp(0.0, 1.0),
                  activeThreads: activeThreads,
                  bytesPerSecond: job.cachedBytes / elapsedSec,
                ),
              );
            } catch (_) {
              failed = true;
            } finally {
              activeThreads = max(0, activeThreads - 1);
            }
          }
        }

        final workers = min(_config.concurrentDownloadThreads, chunkCount);
        await Future.wait<void>(List<Future<void>>.generate(workers, (_) => worker()));
        if (job.cancelled || failed) return;

        if (fallbackToSingle200) {
          final raw = full200FallbackBytes;
          if (raw == null || raw.isEmpty || raw.length > _config.maxSingleFileBytes) return;
          final isComplete = raw.length >= totalLength;
          final blob = html.Blob(<JSAny>[raw.toJS].toJS, html.BlobPropertyBag(type: contentType));
          final blobUrl = html.URL.createObjectURL(blob);
          _replaceEntry(
            key,
            _WebCachedBlobEntry(
              blobUrl: blobUrl,
              byteLength: raw.length,
              totalBytes: totalLength,
              isComplete: isComplete,
              lastTouchedMs: DateTime.now().millisecondsSinceEpoch,
            ),
          );
          _evictIfNeeded();
          _emitProgress(
            VideoCacheProgress(
              url: source.url,
              cacheKey: key,
              state: isComplete ? VideoCacheState.complete : VideoCacheState.partial,
              cachedBytes: raw.length,
              totalBytes: totalLength,
              completedSegments: isComplete ? 1 : 0,
              totalSegments: 1,
              progress: isComplete ? 1.0 : (raw.length / totalLength).clamp(0.0, 1.0),
              activeThreads: 0,
              bytesPerSecond: 0,
            ),
          );
          return;
        }

        final parts = <JSAny>[];
        var totalAssembled = 0;
        for (final buf in buffers) {
          if (buf == null) return;
          totalAssembled += buf.length;
          parts.add(buf.toJS);
        }
        if (totalAssembled <= 0 || totalAssembled > _config.maxSingleFileBytes) return;

        final blob = html.Blob(parts.toJS, html.BlobPropertyBag(type: contentType));
        final blobUrl = html.URL.createObjectURL(blob);
        final isComplete = totalAssembled >= totalLength;
        _replaceEntry(
          key,
          _WebCachedBlobEntry(
            blobUrl: blobUrl,
            byteLength: totalAssembled,
            totalBytes: totalLength,
            isComplete: isComplete,
            lastTouchedMs: DateTime.now().millisecondsSinceEpoch,
          ),
        );
        _evictIfNeeded();
        _emitProgress(
          VideoCacheProgress(
            url: source.url,
            cacheKey: key,
            state: isComplete ? VideoCacheState.complete : VideoCacheState.partial,
            cachedBytes: totalAssembled,
            totalBytes: totalLength,
            completedSegments: chunkCount,
            totalSegments: chunkCount,
            progress: isComplete ? 1.0 : (totalAssembled / totalLength).clamp(0.0, 1.0),
            activeThreads: 0,
            bytesPerSecond: 0,
          ),
        );
        return;
      }

      // Single-connection fetch fallback with retry.
      job.totalSegments = 1;
      final range = (job.preloadBytes != null && job.preloadBytes! > 0)
          ? 'bytes=0-${job.preloadBytes! - 1}'
          : null;
      final response = await _fetchWithRetry(job, source.url, mergedHeaders, range: range);
      if (response == null || !response.ok || job.cancelled) return;

      final clHeader = response.headers.get('content-length');
      final declaredLen = clHeader != null ? int.tryParse(clHeader.trim()) : null;
      if (declaredLen != null && declaredLen > _config.maxSingleFileBytes) {
        try {
          await response.body?.cancel().toDart;
        } catch (_) {}
        return;
      }

      if (response.status == 206) {
        final crTotal = _parseContentRangeTotal(response.headers.get('content-range'));
        if (crTotal != null && crTotal > 0) {
          totalLength = crTotal;
          job.totalBytes = crTotal;
        }
      } else if (declaredLen != null && declaredLen > 0) {
        totalLength ??= declaredLen;
        job.totalBytes = totalLength;
      }

      contentType = response.headers.get('content-type') ?? contentType;
      final buffer = await response.arrayBuffer().toDart;
      Uint8List bytes = buffer.toDart.asUint8List();
      if (job.preloadBytes != null && job.preloadBytes! > 0 && bytes.length > job.preloadBytes!) {
        bytes = Uint8List.sublistView(bytes, 0, job.preloadBytes!);
      }
      if (bytes.isEmpty || bytes.length > _config.maxSingleFileBytes) return;

      final effectiveTotal = totalLength ?? bytes.length;
      job.cachedBytes = bytes.length;
      final isComplete =
          (job.preloadBytes == null && response.status == 200) ||
          (totalLength != null && bytes.length >= totalLength);
      if (isComplete) job.completedSegments = 1;

      final blob = html.Blob(<JSAny>[bytes.toJS].toJS, html.BlobPropertyBag(type: contentType));
      final blobUrl = html.URL.createObjectURL(blob);
      _replaceEntry(
        key,
        _WebCachedBlobEntry(
          blobUrl: blobUrl,
          byteLength: bytes.length,
          totalBytes: effectiveTotal,
          isComplete: isComplete,
          lastTouchedMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      _evictIfNeeded();
      _emitProgress(
        VideoCacheProgress(
          url: source.url,
          cacheKey: key,
          state: isComplete ? VideoCacheState.complete : VideoCacheState.partial,
          cachedBytes: bytes.length,
          totalBytes: effectiveTotal,
          completedSegments: isComplete ? 1 : 0,
          totalSegments: 1,
          progress: isComplete ? 1.0 : (bytes.length / effectiveTotal).clamp(0.0, 1.0),
          activeThreads: 0,
          bytesPerSecond: 0,
        ),
      );
    } catch (_) {
      // Quiet fallback when CORS or AbortController cancels fetch.
    }
  }

  /// 通过 `AbortController` 中止正在进行的 [source] 预下载请求。
  ///
  /// Aborts an in-flight or queued `fetch` precache request for [source].
  ///
  /// - [source]：目标网络视频源。Target network video source.
  Future<void> cancelPrecache(NetworkVideoSource source) async {
    final key = VideoCacheKeyUtils.computeSha1Key(
      VideoCacheKeyUtils.resolveRawIdentity(source, _config),
    );
    _activeJobs[key]?.cancel();
    _pendingJobs.removeWhere((job) {
      if (job.cacheKey == key) {
        job.cancel();
        if (!job.completer.isCompleted) job.completer.complete();
        return true;
      }
      return false;
    });
  }

  /// 取消全部活跃与排队中的 Web 后台预加载任务。
  ///
  /// Cancels all active and queued Web precache tasks.
  Future<void> cancelAllPrecaches() async {
    for (final job in List<_WebPrecacheJob>.of(_pendingJobs)) {
      job.cancel();
      if (!job.completer.isCompleted) job.completer.complete();
    }
    _pendingJobs.clear();
    for (final job in List<_WebPrecacheJob>.of(_activeJobs.values)) {
      job.cancel();
    }
  }

  /// 查询 [source] 是否已完整存在于未过期的内存 `Blob` 缓存中。
  ///
  /// Returns `true` if [source] has a complete, non-expired cached `Blob` entry.
  ///
  /// - [source]：待查询的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：完整缓存命中返回 `true`，否则返回 `false`。`true` if completely cached.
  Future<bool> isCached(NetworkVideoSource source) async {
    final key = VideoCacheKeyUtils.computeSha1Key(
      VideoCacheKeyUtils.resolveRawIdentity(source, _config),
    );
    final entry = _getValidEntry(key);
    return entry != null && entry.isComplete;
  }

  /// 查询 [source] 的当前内存 `Blob` 缓存详细状态快照。
  ///
  /// Returns a [VideoCacheStatus] snapshot for [source] in the Web Blob cache.
  ///
  /// - [source]：待查询的网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：当前内存缓存状态快照 [VideoCacheStatus]。[VideoCacheStatus] snapshot.
  Future<VideoCacheStatus> getCacheStatus(NetworkVideoSource source) async {
    final key = VideoCacheKeyUtils.computeSha1Key(
      VideoCacheKeyUtils.resolveRawIdentity(source, _config),
    );
    final activeJob = _activeJobs[key];
    if (activeJob != null) {
      return VideoCacheStatus(
        cacheKey: key,
        state: VideoCacheState.downloading,
        cachedBytes: activeJob.cachedBytes,
        totalBytes: activeJob.totalBytes,
        completedSegments: activeJob.completedSegments,
        totalSegments: activeJob.totalSegments,
        progress: VideoCacheStatus.computeProgress(
          state: VideoCacheState.downloading,
          cachedBytes: activeJob.cachedBytes,
          totalBytes: activeJob.totalBytes,
        ),
      );
    }
    final entry = _getValidEntry(key);
    if (entry == null) {
      return VideoCacheStatus(
        cacheKey: key,
        state: VideoCacheState.notCached,
        cachedBytes: 0,
        completedSegments: 0,
        progress: 0.0,
      );
    }
    final state = entry.isComplete ? VideoCacheState.complete : VideoCacheState.partial;
    return VideoCacheStatus(
      cacheKey: key,
      state: state,
      cachedBytes: entry.byteLength,
      totalBytes: entry.totalBytes,
      completedSegments: entry.isComplete ? 1 : 0,
      totalSegments: 1,
      progress: VideoCacheStatus.computeProgress(
        state: state,
        cachedBytes: entry.byteLength,
        totalBytes: entry.totalBytes,
      ),
      lastModifiedAt: DateTime.fromMillisecondsSinceEpoch(entry.lastTouchedMs),
    );
  }

  /// 统计当前所有已缓存 `Blob` 占用的总字节数。
  ///
  /// Returns the sum of byte lengths of all cached `Blob` entries.
  ///
  /// 返回值 / Returns：已缓存内存字节总数。Total cached bytes in memory.
  Future<int> getCacheSize() async {
    var total = 0;
    for (final entry in _entries.values) {
      total += entry.byteLength;
    }
    return total;
  }

  /// 取消 [source] 的预下载（如有）并撤销释放对应的 `Blob` Object URL。
  ///
  /// Cancels any active precache and revokes the cached `Blob` URL for [source].
  ///
  /// - [source]：待删除缓存的网络视频源。Target network video source.
  Future<void> removeCache(NetworkVideoSource source) async {
    await cancelPrecache(source);
    final key = VideoCacheKeyUtils.computeSha1Key(
      VideoCacheKeyUtils.resolveRawIdentity(source, _config),
    );
    final removed = _entries.remove(key);
    if (removed != null) {
      _revokeBestEffort(removed.blobUrl);
    }
  }

  /// 中止所有进行中的预下载任务并撤销全部未被固定（unpinned）的 `Blob` Object URL。
  ///
  /// Aborts all in-flight precaches and revokes all non-pinned cached `Blob` Object URLs
  /// (Bug #13 fix: preserves pinned entries so active `<video>` playback is never broken).
  Future<void> clearCache() async {
    await cancelAllPrecaches();
    final keysToRemove = <String>[];
    _entries.forEach((key, entry) {
      if (!_isPinned(key)) {
        keysToRemove.add(key);
        _revokeBestEffort(entry.blobUrl);
      }
    });
    for (final key in keysToRemove) {
      _entries.remove(key);
    }
  }

  /// 清理所有超过 `config.maxCacheAge` 且未被固定的过期 `Blob` 缓存条目，返回释放总字节数。
  ///
  /// Purges non-pinned expired `Blob` entries older than `config.maxCacheAge`.
  ///
  /// 返回值 / Returns：释放的内存字节总数。Total freed bytes.
  Future<int> clearExpiredCache() async {
    final maxAge = _config.maxCacheAge;
    if (maxAge == null) return 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final maxAgeMs = maxAge.inMilliseconds;
    var freed = 0;
    final expiredKeys = <String>[];
    _entries.forEach((key, entry) {
      if (!_isPinned(key) && nowMs - entry.lastTouchedMs > maxAgeMs) {
        expiredKeys.add(key);
        freed += entry.byteLength;
        _revokeBestEffort(entry.blobUrl);
      }
    });
    for (final key in expiredKeys) {
      _entries.remove(key);
    }
    return freed;
  }

  /// 释放 Web 缓存引擎并清理全部已分配的 `Blob` 与事件流资源。
  ///
  /// Disposes the engine by cancelling all fetches, revoking all blobs, and closing the stream.
  Future<void> dispose() async {
    await cancelAllPrecaches();
    _pinCounts.clear();
    for (final entry in _entries.values) {
      _revokeBestEffort(entry.blobUrl);
    }
    _entries.clear();
    if (!_progressController.isClosed) {
      await _progressController.close();
    }
  }

  _WebCachedBlobEntry? _getValidEntry(String key) {
    final entry = _entries[key];
    if (entry == null) return null;
    final maxAge = _config.maxCacheAge;
    if (maxAge != null && !_isPinned(key)) {
      final ageMs = DateTime.now().millisecondsSinceEpoch - entry.lastTouchedMs;
      if (ageMs > maxAge.inMilliseconds) {
        _entries.remove(key);
        _revokeBestEffort(entry.blobUrl);
        return null;
      }
    }
    return entry;
  }

  void _replaceEntry(String key, _WebCachedBlobEntry entry) {
    final old = _entries[key];
    if (old != null &&
        !entry.isComplete &&
        (old.isComplete || old.byteLength > entry.byteLength)) {
      if (entry.blobUrl != old.blobUrl) {
        _revokeBestEffort(entry.blobUrl);
      }
      return;
    }
    if (old != null && old.blobUrl != entry.blobUrl) {
      _revokeBestEffort(old.blobUrl);
    }
    _entries[key] = entry;
  }

  void _evictIfNeeded() {
    var total = 0;
    for (final entry in _entries.values) {
      total += entry.byteLength;
    }
    if (total <= _config.maxCacheBytes) return;

    final candidates = _entries.entries.where((e) => !_isPinned(e.key)).toList()
      ..sort((a, b) => a.value.lastTouchedMs.compareTo(b.value.lastTouchedMs));

    for (final item in candidates) {
      if (total <= _config.maxCacheBytes) break;
      _entries.remove(item.key);
      total -= item.value.byteLength;
      _revokeBestEffort(item.value.blobUrl);
    }
  }

  static void _revokeBestEffort(String blobUrl) {
    try {
      html.URL.revokeObjectURL(blobUrl);
    } catch (_) {}
  }

  static Map<String, String> _mergeHeaders(
    Map<String, String>? defaultHeaders,
    Map<String, String>? sourceHeaders,
  ) {
    final merged = <String, String>{};
    final lowerToActual = <String, String>{};
    void putAll(Map<String, String>? map) {
      if (map == null) return;
      map.forEach((k, v) {
        final lower = k.toLowerCase();
        final prev = lowerToActual[lower];
        if (prev != null && prev != k) merged.remove(prev);
        lowerToActual[lower] = k;
        merged[k] = v;
      });
    }

    putAll(defaultHeaders);
    putAll(sourceHeaders);
    return merged;
  }

  static html.Headers _buildFetchHeaders(Map<String, String> headers, {String? range}) {
    final out = html.Headers();
    headers.forEach((k, v) {
      try {
        out.append(k, v);
      } catch (_) {}
    });
    if (range != null) {
      try {
        out.set('Range', range);
      } catch (_) {}
    }
    return out;
  }

  void _emitProgress(VideoCacheProgress progress) {
    if (!_progressController.isClosed) {
      _progressController.add(progress);
    }
  }
}
