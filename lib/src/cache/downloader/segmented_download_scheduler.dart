import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';

import '../../data/enums/video_cache_state.dart';
import '../../data/models/video_cache_config.dart';
import '../../data/models/video_cache_progress.dart';
import '../../data/models/video_cache_status.dart';
import '../store/cache_entry_metadata.dart';
import '../store/cache_eviction_manager.dart';
import '../store/chunked_disk_store.dart';
import '../video_cache_types.dart';
import 'http_range_utils.dart';

/// 上游媒体版本校验（`ETag` / `Last-Modified` / `Content-Length`）冲突异常。
///
/// Exception thrown when upstream content validators change mid-download,
/// signaling callers to reset stale `.part/` state and re-probe metadata.
class CacheIntegrityMismatchException implements Exception {
  /// 冲突描述信息。
  ///
  /// Human-readable mismatch description.
  final String message;

  /// 创建内容一致性冲突异常。
  ///
  /// Creates a [CacheIntegrityMismatchException] with [message].
  ///
  /// - [message]：错误描述。Mismatch description.
  const CacheIntegrityMismatchException(this.message);

  @override
  String toString() => 'CacheIntegrityMismatchException: $message';
}

/// 外部单写者认领分片的租约句柄（例如本机代理冷启动流式写入 `0.chk.part` 时持有）。
///
/// Opaque lease handle returned by [SegmentedDownloadScheduler.claimExternalChunk]
/// to guarantee single-writer mutual exclusion for externally written chunks.
class ExternalChunkLease {
  final _ActiveChunkTask _task;

  ExternalChunkLease._(this._task);

  /// 关联的 40 位 SHA-1 缓存键。
  ///
  /// Associated 40-character SHA-1 cache key.
  String get cacheKey => _task.cacheKey;

  /// 认领的分片索引。
  ///
  /// Claimed zero-based chunk index.
  int get chunkIndex => _task.chunkIndex;
}

/// 单个活跃分片下载任务句柄（用于实时尾部可读唤醒与取消控制）。
///
/// Active chunk download task handle supporting live-tail wakeup notifications and cancellation.
class _ActiveChunkTask {
  /// 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  final String cacheKey;

  /// 目标分片索引。Zero-based chunk index.
  final int chunkIndex;

  /// 分片期望精确字节长度。Exact expected chunk byte length.
  final int expectedLength;

  /// 是否为前瞻/预加载低优先级分片。Whether this task is a prefetch worker.
  final bool isPrefetch;

  /// 是否归属后台预加载任务（用于隔离播放取消与预加载取消）。Whether owned by background precache.
  final bool isPrecacheOwned;

  /// 当前已写入字节数。Bytes written so far.
  int writtenBytes;

  /// 任务是否已结束。Whether the task has finished.
  bool isDone = false;

  /// 任务是否已被取消。Whether the task was cancelled.
  bool isCancelled = false;

  /// 任务是否失败。Whether the task failed.
  bool isFailed = false;

  /// 失败时的异常对象。Failure error object, if any.
  Object? error;

  /// 当前关联的 HTTP 客户端。Active [HttpClient], if any.
  HttpClient? client;

  final List<Completer<void>> _waiters = <Completer<void>>[];

  /// 创建活跃分片任务句柄。Creates an [_ActiveChunkTask].
  _ActiveChunkTask({
    required this.cacheKey,
    required this.chunkIndex,
    required this.expectedLength,
    required this.isPrefetch,
    this.isPrecacheOwned = false,
    required this.writtenBytes,
  });

  /// 唤醒所有等待新落盘字节的读取协程。Wakes all readers waiting for flushed bytes.
  void notifyWaiters() {
    if (_waiters.isEmpty) return;
    final copy = List<Completer<void>>.of(_waiters);
    _waiters.clear();
    for (final waiter in copy) {
      if (!waiter.isCompleted) {
        waiter.complete();
      }
    }
  }

  /// 挂起等待分片进度推进或完成通知。Waits until bytes advance or the task finishes.
  Future<void> waitForUpdate() {
    if (isDone) return Future<void>.value();
    final completer = Completer<void>();
    _waiters.add(completer);
    return completer.future;
  }

  /// 取消任务并强制关闭底层 HTTP 连接。Cancels the task and closes its HTTP client.
  void cancel() {
    isCancelled = true;
    try {
      client?.close(force: true);
    } catch (_) {}
    client = null;
    isDone = true;
    notifyWaiters();
  }
}

/// 后台预加载任务队列条目状态模型。
///
/// Queued or running background precache job state.
class _PrecacheJob {
  /// 目标媒体 URL。Target media URL.
  final String url;

  /// 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  final String cacheKey;

  /// 缓存根目录路径。Cache root directory path.
  final String cacheDir;

  /// 可选自定义 HTTP 请求头。Optional custom HTTP headers.
  final Map<String, String>? headers;

  /// 可选预加载字节上限（当后续调用请求更大范围或完整文件时可原地升级）。
  /// Optional preload byte cap (upgradeable in-place while queued).
  int? preloadBytes;

  /// 任务完成通知器。Completion signal.
  final Completer<void> completer = Completer<void>();

  /// 任务是否已取消。Whether this job has been cancelled.
  bool cancelled = false;

  /// 当前活跃工作协程数。Active worker count.
  int activeWorkers = 0;

  /// 单连接回退模式下的活跃 HTTP 客户端集合。Active single-connection clients.
  final Set<HttpClient> singleClients = <HttpClient>{};

  /// 创建后台预加载任务。Creates a [_PrecacheJob].
  _PrecacheJob({
    required this.url,
    required this.cacheKey,
    required this.cacheDir,
    this.headers,
    this.preloadBytes,
  });

  /// 取消预加载任务并关闭单连接 HTTP 客户端。Cancels the job and closes active single clients.
  void cancel() {
    cancelled = true;
    for (final c in List<HttpClient>.of(singleClients)) {
      try {
        c.close(force: true);
      } catch (_) {}
    }
    singleClients.clear();
  }
}

/// 纯 Dart 多线程分片下载调度器（驱动 Windows / Linux 桌面代理与后台预加载）。
///
/// 核心能力：
/// - 统一 Schema v2 固定分片调度、单分片去重、分片内断点续传与实时尾部可读唤醒；
/// - 在线播放游标优先调度 + 前瞻并发预取 + Seek 抢占取消过期预取；
/// - 全局 `maxConcurrentPrecacheTasks` 预加载并发队列 + 节流实时进度/速率推送；
/// - 瞬时错误指数退避重试与 `ETag`/`Last-Modified`/`Content-Length` 内容一致性自动重建。
///
/// Pure-Dart multi-threaded segmented download scheduler powering desktop loopback
/// playback and background precaching with cursor priority, seek preemption,
/// intra-chunk breakpoint resume, integrity validation, and throttled progress reporting.
class SegmentedDownloadScheduler {
  /// 底层固定分片磁盘存储实例。
  ///
  /// Underlying Schema v2 [ChunkedDiskStore].
  final ChunkedDiskStore store;

  /// 磁盘缓存治理与淘汰管理器。
  ///
  /// Disk cache governance and LRU/TTL [CacheEvictionManager].
  final CacheEvictionManager eviction;

  /// 获取当前全局缓存配置的回调。
  ///
  /// Callback returning the currently active [VideoCacheConfig].
  final VideoCacheConfig Function() configProvider;

  final StreamController<VideoCacheProgress> _progressController =
      StreamController<VideoCacheProgress>.broadcast();

  /// 按 `cacheKey -> (chunkIndex -> _ActiveChunkTask)` 索引的活跃分片任务表。
  final Map<String, Map<int, _ActiveChunkTask>> _activeChunks =
      <String, Map<int, _ActiveChunkTask>>{};

  /// 在线播放时每个 `cacheKey` 上一次的活跃窗口范围 `(windowStartChunk, windowEndChunk)`。
  final Map<String, (int, int)> _playbackWindows = <String, (int, int)>{};

  /// 正在执行的预加载任务表。
  final Map<String, _PrecacheJob> _activePrecaches = <String, _PrecacheJob>{};

  /// 等待队列中的预加载任务表。
  final Queue<_PrecacheJob> _pendingPrecaches = Queue<_PrecacheJob>();

  /// 调度器是否已销毁（防止销毁后继续触发落盘、晋升或淘汰）。
  bool _disposed = false;

  /// 所有进行中的后台分片与预加载异步任务集合（供 `dispose()` 等待安全收敛）。
  final Set<Future<void>> _inFlightWorkers = <Future<void>>{};

  /// 创建多线程分片下载调度器实例。
  ///
  /// Creates a [SegmentedDownloadScheduler].
  ///
  /// - [store]：Schema v2 分片磁盘存储层。Schema v2 disk store.
  /// - [eviction]：LRU/TTL 缓存淘汰管理器。LRU/TTL eviction manager.
  /// - [configProvider]：返回当前生效 [VideoCacheConfig] 的回调。Config provider callback.
  SegmentedDownloadScheduler({
    required this.store,
    required this.eviction,
    required this.configProvider,
  });

  /// 后台预加载实时进度广播流。
  ///
  /// Broadcast stream of throttled [VideoCacheProgress] updates.
  Stream<VideoCacheProgress> get progressStream => _progressController.stream;

  /// 检查指定 [cacheKey] 当前是否存在活跃写入或下载任务。
  ///
  /// Returns `true` if [cacheKey] currently has any active chunk or precache writer.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：存在活跃写入任务返回 `true`，否则返回 `false`。
  /// `true` if actively writing; `false` otherwise.
  bool hasActiveWriter(String cacheKey) {
    final chunks = _activeChunks[cacheKey];
    if (chunks != null && chunks.isNotEmpty) return true;
    return _activePrecaches.containsKey(cacheKey);
  }

  /// 为外部单写者（如冷启动代理）原子认领指定分片的写入占位；若已被占用则返回 `null`。
  ///
  /// Atomically claims single-writer ownership of [chunkIndex] for [cacheKey] in `_activeChunks`.
  /// Returns `null` if another worker or external writer already owns this chunk.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [chunkIndex]：目标分片索引。Zero-based chunk index.
  /// - [expectedLength]：分片期望精确字节长度。Expected exact chunk length in bytes.
  ///
  /// 返回值 / Returns：认领成功返回 [ExternalChunkLease]，已被占用返回 `null`。
  /// An [ExternalChunkLease] if claimed, or `null` if already occupied.
  ExternalChunkLease? claimExternalChunk(String cacheKey, int chunkIndex, int expectedLength) {
    if (expectedLength <= 0) return null;
    final keyMap = _activeChunks.putIfAbsent(cacheKey, () => <int, _ActiveChunkTask>{});
    if (keyMap.containsKey(chunkIndex)) {
      return null;
    }
    final task = _ActiveChunkTask(
      cacheKey: cacheKey,
      chunkIndex: chunkIndex,
      expectedLength: expectedLength,
      isPrefetch: false,
      isPrecacheOwned: false,
      writtenBytes: 0,
    );
    keyMap[chunkIndex] = task;
    return ExternalChunkLease._(task);
  }

  /// 通知所有等待外部认领分片的读取协程：已有新字节落盘至 [writtenBytes]。
  ///
  /// Updates flushed byte progress on [lease] and wakes all readers waiting on this chunk.
  ///
  /// - [lease]：由 [claimExternalChunk] 返回的租约句柄。Active external chunk lease.
  /// - [writtenBytes]：当前累计已落盘字节数。Cumulative flushed byte count.
  void notifyExternalChunkProgress(ExternalChunkLease lease, int writtenBytes) {
    lease._task.writtenBytes = writtenBytes;
    lease._task.notifyWaiters();
  }

  /// 释放外部认领分片的单写者占位并唤醒所有等待者（必须在 `finally` 中调用）。
  ///
  /// Releases single-writer ownership held by [lease] and wakes all waiting readers.
  ///
  /// - [lease]：由 [claimExternalChunk] 返回的租约句柄。Active external chunk lease.
  /// - [failed]：写入是否异常失败。Whether the external write failed.
  /// - [error]：可选失败异常对象。Optional failure error object.
  void releaseExternalChunk(ExternalChunkLease lease, {bool failed = false, Object? error}) {
    final task = lease._task;
    final map = _activeChunks[task.cacheKey];
    if (map != null && identical(map[task.chunkIndex], task)) {
      map.remove(task.chunkIndex);
      if (map.isEmpty) {
        _activeChunks.remove(task.cacheKey);
      }
    }
    task.isFailed = failed;
    task.error = error;
    task.isDone = true;
    task.notifyWaiters();
  }

  /// 通过 `GET Range: bytes=0-0` 探测上游元数据，并在内容一致性冲突时自动重置 `.part` 目录。
  ///
  /// Probes upstream metadata via `GET Range: bytes=0-0` (avoiding `HEAD` 403s on
  /// presigned URLs) and resets `.part/` automatically on integrity mismatch.
  ///
  /// - [cacheDir]：缓存根目录路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [url]：远程媒体 URL。Remote media URL.
  /// - [headers]：可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
  ///
  /// 返回值 / Returns：解析成功返回 [CacheEntryMetadata]，探测失败返回 `null`。
  /// Resolved [CacheEntryMetadata], or `null` if probing failed.
  Future<CacheEntryMetadata?> probeMetadata({
    required String cacheDir,
    required String cacheKey,
    required String url,
    Map<String, String>? headers,
  }) async {
    final config = configProvider();
    final uri = Uri.tryParse(url);
    if (uri == null) return null;

    final partDir = await store.ensureV2PartDir(cacheDir, cacheKey);
    final existing = await CacheEntryMetadata.readFrom(partDir);

    final client = HttpClient()..connectionTimeout = config.connectTimeout;
    try {
      final req = await client.getUrl(uri);
      HttpRangeUtils.applyHeaders(
        req,
        defaultHeaders: config.defaultHeaders,
        sourceHeaders: headers,
      );
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final res = await req.close().timeout(config.readTimeout);
      if (res.statusCode != HttpStatus.partialContent && res.statusCode != HttpStatus.ok) {
        await res.drain<void>();
        return null;
      }

      final parsedCr = HttpRangeUtils.parseContentRange(
        res.headers.value(HttpHeaders.contentRangeHeader),
      );
      var totalLength = parsedCr?.totalLength ?? -1;
      if (totalLength <= 0 && res.statusCode == HttpStatus.ok && res.contentLength > 0) {
        totalLength = res.contentLength;
      }
      final acceptRanges = (res.headers.value(HttpHeaders.acceptRangesHeader) ?? '').toLowerCase();
      final supportsRange =
          res.statusCode == HttpStatus.partialContent || acceptRanges.contains('bytes');
      final rawCt = res.headers.value(HttpHeaders.contentTypeHeader);
      final contentType = (rawCt != null && rawCt.isNotEmpty)
          ? rawCt.split(';').first.trim()
          : (existing?.contentType ?? 'video/mp4');
      final ext = VideoCacheKeyUtils.inferExtension(url, contentType: contentType);
      final etag = res.headers.value(HttpHeaders.etagHeader);
      final lastModified = res.headers.value(HttpHeaders.lastModifiedHeader);

      // Drain response body promptly (1 byte for 206, abort connection for 200).
      if (res.statusCode == HttpStatus.partialContent) {
        await res.drain<void>();
      } else {
        client.close(force: true);
      }

      final now = DateTime.now().millisecondsSinceEpoch;
      final chunkSize = existing?.chunkSize ?? config.segmentSizeBytes;

      if (existing != null &&
          config.validateContentIntegrity &&
          existing.conflictsWith(
            newEtag: etag,
            newLastModified: lastModified,
            newTotalLength: totalLength > 0 ? totalLength : null,
          )) {
        cancelChunkWorkers(cacheKey);
        await store.resetPartDir(cacheDir, cacheKey);
        final fresh = CacheEntryMetadata(
          url: url,
          totalLength: totalLength,
          chunkSize: config.segmentSizeBytes,
          chunkCount: CacheEntryMetadata.computeChunkCount(totalLength, config.segmentSizeBytes),
          contentType: contentType,
          ext: ext,
          etag: etag,
          lastModified: lastModified,
          supportsRange: supportsRange,
          createdAtMs: now,
          updatedAtMs: now,
        );
        if (totalLength > 0 && totalLength <= config.maxSingleFileBytes) {
          await fresh.writeTo(partDir);
        }
        return fresh;
      }

      final meta = CacheEntryMetadata(
        url: url,
        totalLength: totalLength,
        chunkSize: chunkSize,
        chunkCount: CacheEntryMetadata.computeChunkCount(totalLength, chunkSize),
        contentType: contentType,
        ext: ext,
        etag: etag ?? existing?.etag,
        lastModified: lastModified ?? existing?.lastModified,
        supportsRange: supportsRange,
        createdAtMs: existing?.createdAtMs ?? now,
        updatedAtMs: now,
      );
      if (totalLength > 0 && totalLength <= config.maxSingleFileBytes) {
        await meta.writeTo(partDir);
      }
      return meta;
    } catch (_) {
      return existing;
    } finally {
      client.close(force: true);
    }
  }

  /// 为在线播放游标 [cursorByte] 调度当前分片（最高优先级）及前瞻并发预取窗口，并支持 Seek 抢占。
  ///
  /// Schedules the active playback chunk at [cursorByte] with urgent priority plus
  /// lookahead prefetch chunks up to `concurrentDownloadThreads`, preempting stale
  /// prefetches when the user seeks to a new region.
  ///
  /// - [cacheDir]：缓存根目录路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [url]：远程媒体 URL。Remote media URL.
  /// - [headers]：可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
  /// - [meta]：已探测的 Schema v2 元数据。Resolved Schema v2 metadata.
  /// - [cursorByte]：当前播放器读取字节游标。Current playback read byte cursor.
  void schedulePlaybackWindow({
    required String cacheDir,
    required String cacheKey,
    required String url,
    Map<String, String>? headers,
    required CacheEntryMetadata meta,
    required int cursorByte,
  }) {
    if (meta.totalLength <= 0 || meta.chunkCount <= 0) return;
    final config = configProvider();
    final cursorChunk = (cursorByte ~/ meta.chunkSize).clamp(0, meta.chunkCount - 1);
    final useSegmented = HttpRangeUtils.shouldUseSegmentedDownload(
      config: config,
      totalLength: meta.totalLength,
      supportsRange: meta.supportsRange,
    );
    final maxThreads = useSegmented ? config.concurrentDownloadThreads : 1;
    final lookahead = useSegmented ? config.prefetchAheadSegments : 0;
    final windowEnd = min(meta.chunkCount - 1, cursorChunk + lookahead);

    // Seek preemption: if cursor jumped outside previous window (and is not a tail-only probe),
    // cancel stale prefetch workers outside the new window while preserving flushed `.chk.part` bytes.
    final prevWindow = _playbackWindows[cacheKey];
    final isTailMoovProbe = cursorChunk == meta.chunkCount - 1 && meta.chunkCount > 2;
    if (prevWindow != null && !isTailMoovProbe) {
      final (prevStart, prevEnd) = prevWindow;
      if (cursorChunk < prevStart || cursorChunk > prevEnd) {
        final activeMap = _activeChunks[cacheKey];
        if (activeMap != null) {
          for (final entry in List<MapEntry<int, _ActiveChunkTask>>.of(activeMap.entries)) {
            if (entry.value.isPrefetch &&
                !entry.value.isPrecacheOwned &&
                (entry.key < cursorChunk || entry.key > windowEnd)) {
              entry.value.cancel();
              activeMap.remove(entry.key);
            }
          }
        }
      }
    }
    if (!isTailMoovProbe) {
      _playbackWindows[cacheKey] = (cursorChunk, windowEnd);
    }

    final partDir = ChunkedDiskStore.partDirectory(cacheDir, cacheKey);

    // 1. Always ensure cursorChunk is scheduled immediately (URGENT) if not already complete.
    if (!_isChunkCompleteSync(partDir, cursorChunk, meta)) {
      _ensureChunkScheduled(
        cacheDir: cacheDir,
        cacheKey: cacheKey,
        url: url,
        headers: headers,
        meta: meta,
        chunkIndex: cursorChunk,
        isPrefetch: false,
      );
    }

    // 2. Schedule lookahead prefetch chunks, skipping completed `.chk` files before checking maxThreads.
    for (var idx = cursorChunk + 1; idx <= windowEnd; idx++) {
      if (_isChunkCompleteSync(partDir, idx, meta)) continue;
      final activeCount = _activeChunks[cacheKey]?.length ?? 0;
      if (activeCount >= maxThreads) break;
      _ensureChunkScheduled(
        cacheDir: cacheDir,
        cacheKey: cacheKey,
        url: url,
        headers: headers,
        meta: meta,
        chunkIndex: idx,
        isPrefetch: true,
      );
    }
  }

  bool _isChunkCompleteSync(Directory partDir, int chunkIndex, CacheEntryMetadata meta) {
    final expected = meta.expectedChunkLength(chunkIndex);
    if (expected <= 0) return false;
    final file = ChunkedDiskStore.chunkFile(partDir, chunkIndex);
    try {
      return file.existsSync() && file.lengthSync() == expected;
    } catch (_) {
      return false;
    }
  }

  /// 等待指定分片 [chunkIndex] 中至少有大于 [localOffset] 的可读字节（支持下载中实时尾部流式读取）。
  ///
  /// Waits until chunk [chunkIndex] has at least one readable byte past [localOffset]
  /// (either from completed `<i>.chk` or live tail of `<i>.chk.part`), waking immediately
  /// as new bytes flush to disk.
  ///
  /// - [cacheDir]：缓存根目录路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [url]：远程媒体 URL。Remote media URL.
  /// - [headers]：可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
  /// - [meta]：Schema v2 元数据。Schema v2 metadata.
  /// - [chunkIndex]：目标分片索引。Target chunk index.
  /// - [localOffset]：分片内待读取起始偏移。Local byte offset inside the chunk.
  ///
  /// 返回值 / Returns：`(file, availableBytes)` 表示可读分片文件与当前可用总字节数；失败返回 `null`。
  /// `(file, availableBytes)` when readable bytes are available, or `null` on failure.
  Future<({File file, int availableBytes})?> waitForChunkData({
    required String cacheDir,
    required String cacheKey,
    required String url,
    Map<String, String>? headers,
    required CacheEntryMetadata meta,
    required int chunkIndex,
    required int localOffset,
  }) async {
    final partDir = ChunkedDiskStore.partDirectory(cacheDir, cacheKey);
    final expectedLen = meta.expectedChunkLength(chunkIndex);
    if (expectedLen <= 0 || localOffset >= expectedLen) return null;

    while (true) {
      // Check complete chunk first.
      final completeFile = ChunkedDiskStore.chunkFile(partDir, chunkIndex);
      if (await completeFile.exists()) {
        try {
          final len = await completeFile.length();
          if (len == expectedLen) {
            return (file: completeFile, availableBytes: len);
          }
        } catch (_) {}
      }

      // Check live `.chk.part` file.
      final partFile = ChunkedDiskStore.chunkPartFile(partDir, chunkIndex);
      if (await partFile.exists()) {
        try {
          final len = await partFile.length();
          if (len > localOffset) {
            return (file: partFile, availableBytes: min(len, expectedLen));
          }
        } catch (_) {}
      }

      // Ensure a worker is running for this chunk.
      final task =
          _activeChunks[cacheKey]?[chunkIndex] ??
          _ensureChunkScheduled(
            cacheDir: cacheDir,
            cacheKey: cacheKey,
            url: url,
            headers: headers,
            meta: meta,
            chunkIndex: chunkIndex,
            isPrefetch: false,
          );

      if (task == null) {
        // Chunk might have just finalized or promoted.
        if (await completeFile.exists()) {
          return (file: completeFile, availableBytes: expectedLen);
        }
        return null;
      }

      if (task.isDone) {
        if (task.error is CacheIntegrityMismatchException) {
          throw task.error!;
        }
        // Re-check disk one last time after task finishes.
        if (await completeFile.exists()) {
          final len = await completeFile.length();
          if (len > localOffset) {
            return (file: completeFile, availableBytes: len);
          }
        }
        if (await partFile.exists()) {
          final len = await partFile.length();
          if (len > localOffset) {
            return (file: partFile, availableBytes: min(len, expectedLen));
          }
        }
        return null;
      }

      await task.waitForUpdate();
      if (task.error is CacheIntegrityMismatchException) {
        throw task.error!;
      }
      if (task.isDone && (task.isFailed || task.isCancelled)) {
        if (await completeFile.exists()) {
          final len = await completeFile.length();
          if (len > localOffset) return (file: completeFile, availableBytes: len);
        }
        if (await partFile.exists()) {
          final len = await partFile.length();
          if (len > localOffset) return (file: partFile, availableBytes: min(len, expectedLen));
        }
        return null;
      }
    }
  }

  _ActiveChunkTask? _ensureChunkScheduled({
    required String cacheDir,
    required String cacheKey,
    required String url,
    Map<String, String>? headers,
    required CacheEntryMetadata meta,
    required int chunkIndex,
    required bool isPrefetch,
  }) {
    if (_disposed) return null;
    final keyMap = _activeChunks.putIfAbsent(cacheKey, () => <int, _ActiveChunkTask>{});
    final existing = keyMap[chunkIndex];
    if (existing != null) return existing;

    final expectedLen = meta.expectedChunkLength(chunkIndex);
    if (expectedLen <= 0) return null;

    final task = _ActiveChunkTask(
      cacheKey: cacheKey,
      chunkIndex: chunkIndex,
      expectedLength: expectedLen,
      isPrefetch: isPrefetch,
      writtenBytes: 0,
    );
    keyMap[chunkIndex] = task;

    late final Future<void> workerFuture;
    workerFuture = () async {
      try {
        await _runChunkWorker(
          task: task,
          cacheDir: cacheDir,
          url: url,
          headers: headers,
          meta: meta,
        );
      } catch (_) {
        // Swallow unexpected errors so background workers never crash the host zone.
      } finally {
        try {
          final map = _activeChunks[cacheKey];
          if (map != null && identical(map[chunkIndex], task)) {
            map.remove(chunkIndex);
            if (map.isEmpty) {
              _activeChunks.remove(cacheKey);
            }
          }
          if (_disposed) {
            task.isDone = true;
            task.notifyWaiters();
            return;
          }
          if (task.error is CacheIntegrityMismatchException) {
            cancelPlaybackChunks(cacheKey);
            await store.resetPartDir(cacheDir, cacheKey);
            task.isDone = true;
            task.notifyWaiters();
            return;
          }
          task.isDone = true;
          task.notifyWaiters();

          if (!task.isCancelled && !task.isFailed) {
            if (_disposed) return;
            // Pump next uncached lookahead chunk within the active playback window.
            final window = _playbackWindows[cacheKey];
            if (window != null) {
              final (winStart, winEnd) = window;
              final config = configProvider();
              final useSeg = HttpRangeUtils.shouldUseSegmentedDownload(
                config: config,
                totalLength: meta.totalLength,
                supportsRange: meta.supportsRange,
              );
              final maxThreads = useSeg ? config.concurrentDownloadThreads : 1;
              final partDir = ChunkedDiskStore.partDirectory(cacheDir, cacheKey);
              for (var idx = winStart; idx <= winEnd; idx++) {
                if (_disposed) return;
                if (_isChunkCompleteSync(partDir, idx, meta)) continue;
                if (_activeChunks[cacheKey]?.containsKey(idx) == true) continue;
                final activeCount = _activeChunks[cacheKey]?.length ?? 0;
                if (activeCount >= maxThreads) break;
                _ensureChunkScheduled(
                  cacheDir: cacheDir,
                  cacheKey: cacheKey,
                  url: url,
                  headers: headers,
                  meta: meta,
                  chunkIndex: idx,
                  isPrefetch: true,
                );
              }
            }

            if (_disposed) return;
            // Try atomic promotion once no writers remain for this key.
            if (!hasActiveWriter(cacheKey)) {
              final promoted = await store.tryPromoteIfComplete(
                cacheDir: cacheDir,
                cacheKey: cacheKey,
                hasActiveWriter: hasActiveWriter,
              );
              if (promoted && !_disposed) {
                await eviction.evictIfNeeded(
                  cacheDir,
                  configProvider(),
                  hasActiveWriter: hasActiveWriter,
                );
              }
            }
          }
        } catch (_) {
          task.isDone = true;
          task.notifyWaiters();
        } finally {
          _inFlightWorkers.remove(workerFuture);
        }
      }
    }();
    _inFlightWorkers.add(workerFuture);
    unawaited(workerFuture);
    return task;
  }

  Future<bool> _runChunkWorker({
    required _ActiveChunkTask task,
    required String cacheDir,
    required String url,
    Map<String, String>? headers,
    required CacheEntryMetadata meta,
    int? maxBytesToWrite,
    void Function(int deltaBytes)? onBytesWritten,
  }) async {
    final config = configProvider();
    final partDir = ChunkedDiskStore.partDirectory(cacheDir, task.cacheKey);
    await partDir.create(recursive: true);

    if (await ChunkedDiskStore.isChunkComplete(partDir, task.chunkIndex, meta)) {
      task.writtenBytes = task.expectedLength;
      return true;
    }

    final chunkStart = meta.chunkStartOffset(task.chunkIndex);
    final effectiveTargetLen = maxBytesToWrite != null
        ? min(task.expectedLength, maxBytesToWrite)
        : task.expectedLength;
    final uri = Uri.parse(url);
    var attempt = 0;

    while (!task.isCancelled) {
      final partFile = ChunkedDiskStore.chunkPartFile(partDir, task.chunkIndex);
      var resumeOffset = 0;
      if (await partFile.exists()) {
        try {
          resumeOffset = await partFile.length();
        } catch (_) {
          resumeOffset = 0;
        }
      }

      if (resumeOffset >= effectiveTargetLen) {
        task.writtenBytes = resumeOffset;
        if (effectiveTargetLen == task.expectedLength) {
          return ChunkedDiskStore.finalizeChunk(partDir, task.chunkIndex, task.expectedLength);
        }
        return true;
      }

      final rangeStart = chunkStart + resumeOffset;
      final rangeEndInclusive = chunkStart + effectiveTargetLen - 1;

      final client = HttpClient()..connectionTimeout = config.connectTimeout;
      task.client = client;
      RandomAccessFile? raf;
      var advancedThisAttempt = 0;

      try {
        final req = await client.getUrl(uri);
        HttpRangeUtils.applyHeaders(
          req,
          defaultHeaders: config.defaultHeaders,
          sourceHeaders: headers,
        );
        req.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-$rangeEndInclusive');

        final res = await req.close().timeout(config.readTimeout);
        if (task.isCancelled) {
          await res.drain<void>();
          return false;
        }

        if (res.statusCode != HttpStatus.partialContent && res.statusCode != HttpStatus.ok) {
          await res.drain<void>();
          if (HttpRangeUtils.isRetryableStatusCode(res.statusCode) &&
              attempt < config.maxRetryCount) {
            attempt++;
            await Future<void>.delayed(
              HttpRangeUtils.computeBackoffDelay(config.retryBaseDelay, attempt),
            );
            continue;
          }
          task.isFailed = true;
          task.error = HttpException('HTTP ${res.statusCode} for chunk ${task.chunkIndex}');
          return false;
        }

        // Validate content integrity headers when enabled.
        if (config.validateContentIntegrity) {
          final respEtag = res.headers.value(HttpHeaders.etagHeader);
          final respLm = res.headers.value(HttpHeaders.lastModifiedHeader);
          final parsedCr = HttpRangeUtils.parseContentRange(
            res.headers.value(HttpHeaders.contentRangeHeader),
          );
          final respTotal =
              parsedCr?.totalLength ??
              (res.statusCode == HttpStatus.ok && res.contentLength > 0 ? res.contentLength : null);
          if (meta.conflictsWith(
            newEtag: respEtag,
            newLastModified: respLm,
            newTotalLength: respTotal,
          )) {
            await res.drain<void>();
            throw const CacheIntegrityMismatchException(
              'Upstream ETag/Last-Modified/Content-Length changed during resume',
            );
          }
        }

        // Verify Content-Range start offset on 206 Partial Content.
        var skipLeadingBytes = 0;
        if (res.statusCode == HttpStatus.partialContent) {
          final parsedCr = HttpRangeUtils.parseContentRange(
            res.headers.value(HttpHeaders.contentRangeHeader),
          );
          if (parsedCr != null && parsedCr.start != rangeStart) {
            if (parsedCr.start < rangeStart) {
              skipLeadingBytes = rangeStart - parsedCr.start;
            } else {
              await res.drain<void>();
              task.isFailed = true;
              task.error = HttpException(
                'Content-Range mismatch: expected start $rangeStart, got ${parsedCr.start}',
              );
              return false;
            }
          }
        } else if (res.statusCode == HttpStatus.ok) {
          // Upstream ignored Range and returned 200 OK starting at byte 0.
          skipLeadingBytes = rangeStart;
        }

        raf = await partFile.open(mode: FileMode.writeOnlyAppend);
        var written = resumeOffset;
        var bytesSinceFlush = 0;

        await for (final data in res.timeout(config.readTimeout)) {
          if (task.isCancelled) break;
          List<int> slice = data;
          if (skipLeadingBytes > 0) {
            if (slice.length <= skipLeadingBytes) {
              skipLeadingBytes -= slice.length;
              continue;
            }
            slice = slice.sublist(skipLeadingBytes);
            skipLeadingBytes = 0;
          }
          final remaining = effectiveTargetLen - written;
          if (remaining <= 0) break;
          if (slice.length > remaining) {
            slice = slice.sublist(0, remaining);
          }
          if (slice.isEmpty) continue;

          await raf.writeFrom(slice);
          written += slice.length;
          advancedThisAttempt += slice.length;
          bytesSinceFlush += slice.length;
          task.writtenBytes = written;
          onBytesWritten?.call(slice.length);

          if (bytesSinceFlush >= 64 * 1024 && written < effectiveTargetLen) {
            await raf.flush();
            bytesSinceFlush = 0;
            task.notifyWaiters();
          }

          if (written >= effectiveTargetLen) {
            break;
          }
        }

        await raf.flush();
        await raf.close();
        raf = null;

        if (task.isCancelled) {
          task.notifyWaiters();
          return false;
        }

        if (written >= effectiveTargetLen) {
          if (effectiveTargetLen == task.expectedLength) {
            final finalized = await ChunkedDiskStore.finalizeChunk(
              partDir,
              task.chunkIndex,
              task.expectedLength,
            );
            task.notifyWaiters();
            return finalized;
          }
          task.notifyWaiters();
          return true;
        }

        task.notifyWaiters();

        // Upstream closed early before finishing the chunk.
        if (advancedThisAttempt > 0) {
          // Made progress; resume cleanly from new offset.
          continue;
        }
        if (attempt < config.maxRetryCount) {
          attempt++;
          await Future<void>.delayed(
            HttpRangeUtils.computeBackoffDelay(config.retryBaseDelay, attempt),
          );
          continue;
        }
        task.isFailed = true;
        task.error = const HttpException('Upstream closed early with 0 bytes');
        return false;
      } on CacheIntegrityMismatchException catch (e) {
        try {
          await raf?.close();
        } catch (_) {}
        raf = null;
        task.isFailed = true;
        task.error = e;
        return false;
      } catch (e) {
        try {
          await raf?.flush();
          await raf?.close();
        } catch (_) {}
        raf = null;

        if (task.isCancelled) return false;
        if (HttpRangeUtils.isRetryableError(e) && attempt < config.maxRetryCount) {
          attempt++;
          await Future<void>.delayed(
            HttpRangeUtils.computeBackoffDelay(config.retryBaseDelay, attempt),
          );
          continue;
        }
        task.isFailed = true;
        task.error = e;
        return false;
      } finally {
        try {
          await raf?.close();
        } catch (_) {}
        if (identical(task.client, client)) {
          task.client = null;
        }
        client.close(force: true);
      }
    }

    return false;
  }

  /// 将后台预加载任务加入全局并发队列（遵循 `maxConcurrentPrecacheTasks` 并实时推送进度）。
  ///
  /// Enqueues a background precache job honoring `maxConcurrentPrecacheTasks`
  /// and emitting throttled [VideoCacheProgress] events.
  ///
  /// - [url]：目标网络媒体 URL。Target network media URL.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [headers]：可选单源 HTTP 请求头。Optional per-source HTTP headers.
  /// - [preloadBytes]：可选预加载字节数上限；为 `null` 时下载完整文件。Optional byte cap.
  ///
  /// 返回值 / Returns：预加载任务完成或被取消时完成的 [Future]。[Future] completing on finish/cancel.
  Future<void> precache({
    required String url,
    required String cacheKey,
    required String cacheDir,
    Map<String, String>? headers,
    int? preloadBytes,
  }) async {
    final config = configProvider();
    final complete = await ChunkedDiskStore.findCompleteFileInDir(
      cacheDir,
      cacheKey,
      maxCacheAge: config.maxCacheAge,
      isPinned: eviction.pinRegistry.isPinned,
    );
    if (complete != null) {
      final len = await complete.length();
      _emitProgress(
        VideoCacheProgress(
          url: url,
          cacheKey: cacheKey,
          state: VideoCacheState.complete,
          cachedBytes: len,
          totalBytes: len,
          completedSegments: 1,
          totalSegments: 1,
          progress: 1.0,
          activeThreads: 0,
          bytesPerSecond: 0,
        ),
      );
      return;
    }

    // Deduplicate or upgrade preloadBytes when already active or pending.
    final normalizedPreload = (preloadBytes != null && preloadBytes > 0) ? preloadBytes : null;
    final activeExisting = _activePrecaches[cacheKey];
    if (activeExisting != null &&
        !activeExisting.cancelled &&
        _preloadCoversRequest(activeExisting.preloadBytes, normalizedPreload)) {
      return activeExisting.completer.future;
    }
    for (final pending in _pendingPrecaches) {
      if (pending.cacheKey == cacheKey && !pending.cancelled) {
        if (!_preloadCoversRequest(pending.preloadBytes, normalizedPreload)) {
          pending.preloadBytes = _mergePreloadBytes(pending.preloadBytes, normalizedPreload);
        }
        return pending.completer.future;
      }
    }

    final job = _PrecacheJob(
      url: url,
      cacheKey: cacheKey,
      cacheDir: cacheDir,
      headers: headers,
      preloadBytes: normalizedPreload,
    );
    _pendingPrecaches.addLast(job);
    _pumpPrecacheQueue();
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

  _PrecacheJob? _takeNextRunnablePrecacheJob() {
    _pendingPrecaches.removeWhere((job) {
      if (job.cancelled) {
        if (!job.completer.isCompleted) job.completer.complete();
        return true;
      }
      return false;
    });
    _PrecacheJob? chosen;
    for (final job in _pendingPrecaches) {
      if (!_activePrecaches.containsKey(job.cacheKey)) {
        chosen = job;
        break;
      }
    }
    if (chosen != null) {
      _pendingPrecaches.remove(chosen);
    }
    return chosen;
  }

  void _pumpPrecacheQueue() {
    if (_disposed) return;
    final maxConcurrent = configProvider().maxConcurrentPrecacheTasks;
    while (!_disposed && _activePrecaches.length < maxConcurrent && _pendingPrecaches.isNotEmpty) {
      final job = _takeNextRunnablePrecacheJob();
      if (job == null) break;
      _activePrecaches[job.cacheKey] = job;
      late final Future<void> jobFuture;
      jobFuture = () async {
        try {
          await _executePrecacheJob(job);
        } catch (_) {
          // Swallow unexpected errors so background precache jobs never crash the host zone.
        } finally {
          if (identical(_activePrecaches[job.cacheKey], job)) {
            _activePrecaches.remove(job.cacheKey);
          }
          if (!job.completer.isCompleted) {
            job.completer.complete();
          }
          _inFlightWorkers.remove(jobFuture);
          if (!_disposed) {
            _pumpPrecacheQueue();
          }
        }
      }();
      _inFlightWorkers.add(jobFuture);
      unawaited(jobFuture);
    }
  }

  Future<void> _executePrecacheJob(_PrecacheJob job) async {
    final config = configProvider();
    var integrityRetries = 0;

    while (!job.cancelled && integrityRetries <= 1) {
      final meta = await probeMetadata(
        cacheDir: job.cacheDir,
        cacheKey: job.cacheKey,
        url: job.url,
        headers: job.headers,
      );
      if (job.cancelled) return;

      if (meta == null) {
        _emitProgress(
          VideoCacheProgress(
            url: job.url,
            cacheKey: job.cacheKey,
            state: VideoCacheState.notCached,
            cachedBytes: 0,
            totalBytes: null,
            completedSegments: 0,
            totalSegments: null,
            progress: 0.0,
            activeThreads: 0,
            bytesPerSecond: 0,
            errorMessage: 'Failed to probe upstream metadata',
          ),
        );
        return;
      }

      if (meta.totalLength > config.maxSingleFileBytes) {
        return;
      }

      if (meta.totalLength <= 0) {
        // Unknown-length stream: fallback single connection with dynamic maxSingleFileBytes guard.
        await _executeSingleConnectionPrecache(job, meta);
        return;
      }

      final effectiveEnd = (job.preloadBytes != null && job.preloadBytes! > 0)
          ? min(job.preloadBytes!, meta.totalLength)
          : meta.totalLength;
      final partDir = await store.ensureV2PartDir(job.cacheDir, job.cacheKey);
      final targetChunkCount = CacheEntryMetadata.computeChunkCount(effectiveEnd, meta.chunkSize);

      final useSegmented =
          HttpRangeUtils.shouldUseSegmentedDownload(
            config: config,
            totalLength: meta.totalLength,
            supportsRange: meta.supportsRange,
            effectiveSpanBytes: effectiveEnd,
          ) &&
          targetChunkCount > 1;

      if (!useSegmented && !meta.supportsRange) {
        await _executeSingleConnectionPrecache(job, meta);
        return;
      }

      final maxThreads = useSegmented ? config.concurrentDownloadThreads : 1;
      final missingChunks = <int>[];
      var initialCachedBytes = 0;
      var completedSegments = 0;

      for (var i = 0; i < targetChunkCount; i++) {
        final chunkExpected = meta.expectedChunkLength(i);
        final chunkLimit = (i == targetChunkCount - 1 && effectiveEnd < meta.chunkEndExclusive(i))
            ? (effectiveEnd - meta.chunkStartOffset(i))
            : chunkExpected;
        if (await ChunkedDiskStore.isChunkComplete(partDir, i, meta)) {
          completedSegments++;
          initialCachedBytes += chunkExpected;
        } else {
          final existingBytes = await ChunkedDiskStore.existingChunkBytes(partDir, i, meta);
          initialCachedBytes += min(existingBytes, chunkLimit);
          if (existingBytes < chunkLimit) {
            missingChunks.add(i);
          }
        }
      }

      var cachedBytes = initialCachedBytes;
      final startedAtMs = DateTime.now().millisecondsSinceEpoch;
      var downloadedSinceStart = 0;
      var lastEmitMs = 0;

      void maybeEmit({required VideoCacheState state, bool force = false, String? errorMessage}) {
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (!force && nowMs - lastEmitMs < 150) return;
        lastEmitMs = nowMs;
        final elapsedSec = max(0.05, (nowMs - startedAtMs) / 1000.0);
        final speed = downloadedSinceStart / elapsedSec;
        final progress = VideoCacheStatus.computeProgress(
          state: state,
          cachedBytes: cachedBytes,
          totalBytes: meta.totalLength,
        );
        _emitProgress(
          VideoCacheProgress(
            url: job.url,
            cacheKey: job.cacheKey,
            state: state,
            cachedBytes: min(cachedBytes, meta.totalLength),
            totalBytes: meta.totalLength,
            completedSegments: completedSegments,
            totalSegments: meta.chunkCount,
            progress: progress,
            activeThreads: job.activeWorkers,
            bytesPerSecond: state == VideoCacheState.downloading ? speed : 0,
            errorMessage: errorMessage,
          ),
        );
      }

      maybeEmit(state: VideoCacheState.downloading, force: true);

      var cursor = 0;
      var integrityMismatch = false;
      String? failureMessage;

      Future<void> workerLoop() async {
        while (!job.cancelled && !integrityMismatch) {
          if (cursor >= missingChunks.length) break;
          final chunkIdx = missingChunks[cursor++];
          final chunkExpected = meta.expectedChunkLength(chunkIdx);
          final chunkLimit =
              (chunkIdx == targetChunkCount - 1 && effectiveEnd < meta.chunkEndExclusive(chunkIdx))
              ? (effectiveEnd - meta.chunkStartOffset(chunkIdx))
              : chunkExpected;

          final keyMap = _activeChunks.putIfAbsent(job.cacheKey, () => <int, _ActiveChunkTask>{});
          final existingTask = keyMap[chunkIdx];
          if (existingTask != null) {
            final bytesBefore = await ChunkedDiskStore.existingChunkBytes(partDir, chunkIdx, meta);
            while (!existingTask.isDone && !job.cancelled) {
              await existingTask.waitForUpdate();
            }
            final bytesAfter = await ChunkedDiskStore.existingChunkBytes(partDir, chunkIdx, meta);
            final int delta = max<int>(
              0,
              min<int>(bytesAfter, chunkLimit) - min<int>(bytesBefore, chunkLimit),
            );
            if (delta > 0) {
              cachedBytes += delta;
              downloadedSinceStart += delta;
            }
            if (await ChunkedDiskStore.isChunkComplete(partDir, chunkIdx, meta)) {
              completedSegments++;
            }
            maybeEmit(state: VideoCacheState.downloading, force: true);
            continue;
          }

          final task = _ActiveChunkTask(
            cacheKey: job.cacheKey,
            chunkIndex: chunkIdx,
            expectedLength: chunkExpected,
            isPrefetch: true,
            isPrecacheOwned: true,
            writtenBytes: 0,
          );
          keyMap[chunkIdx] = task;
          job.activeWorkers++;

          try {
            final ok = await _runChunkWorker(
              task: task,
              cacheDir: job.cacheDir,
              url: job.url,
              headers: job.headers,
              meta: meta,
              maxBytesToWrite: chunkLimit < chunkExpected ? chunkLimit : null,
              onBytesWritten: (delta) {
                cachedBytes += delta;
                downloadedSinceStart += delta;
                maybeEmit(state: VideoCacheState.downloading);
              },
            );
            if (ok) {
              if (chunkLimit == chunkExpected) {
                completedSegments++;
              }
              maybeEmit(state: VideoCacheState.downloading, force: true);
            } else if (task.error is CacheIntegrityMismatchException) {
              integrityMismatch = true;
            } else if (!job.cancelled && task.error != null) {
              failureMessage ??= task.error.toString();
            }
          } finally {
            job.activeWorkers = max(0, job.activeWorkers - 1);
            final map = _activeChunks[job.cacheKey];
            if (map != null && identical(map[chunkIdx], task)) {
              map.remove(chunkIdx);
              if (map.isEmpty) _activeChunks.remove(job.cacheKey);
            }
            task.isDone = true;
            task.notifyWaiters();
          }
        }
      }

      final workerCount = min(maxThreads, max(1, missingChunks.length));
      await Future.wait<void>(List<Future<void>>.generate(workerCount, (_) => workerLoop()));

      if (integrityMismatch && !job.cancelled) {
        integrityRetries++;
        cancelChunkWorkers(job.cacheKey);
        await store.resetPartDir(job.cacheDir, job.cacheKey);
        continue;
      }

      if (job.cancelled) {
        maybeEmit(
          state: cachedBytes > 0 ? VideoCacheState.partial : VideoCacheState.notCached,
          force: true,
        );
        return;
      }

      // Check promotion if full file was downloaded.
      var promoted = false;
      if (effectiveEnd >= meta.totalLength && failureMessage == null) {
        promoted = await store.tryPromoteIfComplete(
          cacheDir: job.cacheDir,
          cacheKey: job.cacheKey,
          hasActiveWriter: (key) => _hasActiveChunkWriters(key),
        );
      }

      await eviction.evictIfNeeded(
        job.cacheDir,
        configProvider(),
        hasActiveWriter: (key) => _hasActiveChunkWriters(key),
      );

      final finalState = promoted
          ? VideoCacheState.complete
          : (cachedBytes > 0 ? VideoCacheState.partial : VideoCacheState.notCached);
      maybeEmit(state: finalState, force: true, errorMessage: failureMessage);
      return;
    }
  }

  Future<void> _executeSingleConnectionPrecache(_PrecacheJob job, CacheEntryMetadata meta) async {
    final config = configProvider();
    final uri = Uri.tryParse(job.url);
    if (uri == null) return;

    final partDir = await store.ensureV2PartDir(job.cacheDir, job.cacheKey);
    final singleFile = ChunkedDiskStore.chunkPartFile(partDir, 0);
    final startedAtMs = DateTime.now().millisecondsSinceEpoch;
    var written = 0;
    var attempt = 0;
    String? lastErrorMsg;
    job.activeWorkers++;

    void emitTerminal({required VideoCacheState state, String? errorMessage}) {
      final total = meta.totalLength > 0 ? meta.totalLength : null;
      final progress = VideoCacheStatus.computeProgress(
        state: state,
        cachedBytes: written,
        totalBytes: total,
      );
      _emitProgress(
        VideoCacheProgress(
          url: job.url,
          cacheKey: job.cacheKey,
          state: state,
          cachedBytes: written,
          totalBytes: total,
          completedSegments: state == VideoCacheState.complete ? 1 : 0,
          totalSegments: total != null ? 1 : null,
          progress: progress,
          activeThreads: 0,
          bytesPerSecond: 0,
          errorMessage: errorMessage,
        ),
      );
    }

    try {
      while (!job.cancelled) {
        final client = HttpClient()..connectionTimeout = config.connectTimeout;
        job.singleClients.add(client);
        RandomAccessFile? raf;
        written = 0;
        var exceededLimit = false;
        try {
          final req = await client.getUrl(uri);
          HttpRangeUtils.applyHeaders(
            req,
            defaultHeaders: config.defaultHeaders,
            sourceHeaders: job.headers,
          );
          final res = await req.close().timeout(config.readTimeout);
          if (res.statusCode != HttpStatus.ok && res.statusCode != HttpStatus.partialContent) {
            await res.drain<void>();
            lastErrorMsg = 'HTTP ${res.statusCode}';
            if (HttpRangeUtils.isRetryableStatusCode(res.statusCode) &&
                attempt < config.maxRetryCount) {
              attempt++;
              await Future<void>.delayed(
                HttpRangeUtils.computeBackoffDelay(config.retryBaseDelay, attempt),
              );
              continue;
            }
            await eviction.evictIfNeeded(
              job.cacheDir,
              configProvider(),
              hasActiveWriter: (key) => _hasActiveChunkWriters(key),
            );
            emitTerminal(state: VideoCacheState.notCached, errorMessage: lastErrorMsg);
            return;
          }

          final effectiveCap = (job.preloadBytes != null && job.preloadBytes! > 0)
              ? min(job.preloadBytes!, config.maxSingleFileBytes)
              : config.maxSingleFileBytes;
          raf = await singleFile.open(mode: FileMode.writeOnly);

          var lastEmitMs = 0;
          await for (final chunk in res.timeout(config.readTimeout)) {
            if (job.cancelled) break;
            if (written + chunk.length > config.maxSingleFileBytes) {
              exceededLimit = true;
              break;
            }
            final remaining = effectiveCap - written;
            if (remaining <= 0) break;
            final slice = chunk.length <= remaining ? chunk : chunk.sublist(0, remaining);
            await raf.writeFrom(slice);
            written += slice.length;

            final nowMs = DateTime.now().millisecondsSinceEpoch;
            if (nowMs - lastEmitMs >= 150) {
              lastEmitMs = nowMs;
              final elapsedSec = max(0.05, (nowMs - startedAtMs) / 1000.0);
              _emitProgress(
                VideoCacheProgress(
                  url: job.url,
                  cacheKey: job.cacheKey,
                  state: VideoCacheState.downloading,
                  cachedBytes: written,
                  totalBytes: meta.totalLength > 0 ? meta.totalLength : null,
                  completedSegments: 0,
                  totalSegments: meta.totalLength > 0 ? 1 : null,
                  progress: meta.totalLength > 0
                      ? (written / meta.totalLength).clamp(0.0, 1.0)
                      : 0.0,
                  activeThreads: 1,
                  bytesPerSecond: written / elapsedSec,
                ),
              );
            }

            if (job.preloadBytes != null && job.preloadBytes! > 0 && written >= job.preloadBytes!) {
              break;
            }
          }

          await raf.flush();
          await raf.close();
          raf = null;

          if (exceededLimit) {
            await store.removeCacheByKey(job.cacheDir, job.cacheKey);
            emitTerminal(state: VideoCacheState.notCached);
            return;
          }

          if (!job.cancelled &&
              (job.preloadBytes == null || job.preloadBytes! <= 0) &&
              written > 0 &&
              (meta.totalLength <= 0 || written >= meta.totalLength)) {
            final finalMeta = meta.copyWith(
              totalLength: written,
              chunkSize: written,
              chunkCount: 1,
              updatedAtMs: DateTime.now().millisecondsSinceEpoch,
            );
            await finalMeta.writeTo(partDir);
            await ChunkedDiskStore.finalizeChunk(partDir, 0, written);
            await store.tryPromoteIfComplete(
              cacheDir: job.cacheDir,
              cacheKey: job.cacheKey,
              hasActiveWriter: (key) => _hasActiveChunkWriters(key),
            );
            await eviction.evictIfNeeded(
              job.cacheDir,
              configProvider(),
              hasActiveWriter: (key) => _hasActiveChunkWriters(key),
            );
            _emitProgress(
              VideoCacheProgress(
                url: job.url,
                cacheKey: job.cacheKey,
                state: VideoCacheState.complete,
                cachedBytes: written,
                totalBytes: written,
                completedSegments: 1,
                totalSegments: 1,
                progress: 1.0,
                activeThreads: 0,
                bytesPerSecond: 0,
              ),
            );
            return;
          }

          await eviction.evictIfNeeded(
            job.cacheDir,
            configProvider(),
            hasActiveWriter: (key) => _hasActiveChunkWriters(key),
          );
          emitTerminal(state: written > 0 ? VideoCacheState.partial : VideoCacheState.notCached);
          return;
        } catch (e) {
          try {
            await raf?.close();
          } catch (_) {}
          raf = null;
          lastErrorMsg = e.toString();
          if (!job.cancelled &&
              HttpRangeUtils.isRetryableError(e) &&
              attempt < config.maxRetryCount) {
            attempt++;
            await Future<void>.delayed(
              HttpRangeUtils.computeBackoffDelay(config.retryBaseDelay, attempt),
            );
            continue;
          }
          await eviction.evictIfNeeded(
            job.cacheDir,
            configProvider(),
            hasActiveWriter: (key) => _hasActiveChunkWriters(key),
          );
          emitTerminal(
            state: written > 0 ? VideoCacheState.partial : VideoCacheState.notCached,
            errorMessage: job.cancelled ? null : lastErrorMsg,
          );
          return;
        } finally {
          try {
            await raf?.close();
          } catch (_) {}
          job.singleClients.remove(client);
          client.close(force: true);
        }
      }

      await eviction.evictIfNeeded(
        job.cacheDir,
        configProvider(),
        hasActiveWriter: (key) => _hasActiveChunkWriters(key),
      );
      emitTerminal(state: written > 0 ? VideoCacheState.partial : VideoCacheState.notCached);
    } finally {
      job.activeWorkers = max(0, job.activeWorkers - 1);
    }
  }

  bool _hasActiveChunkWriters(String cacheKey) {
    final chunks = _activeChunks[cacheKey];
    return chunks != null && chunks.isNotEmpty;
  }

  /// 仅取消指定 [cacheKey] 正在运行的全部活跃分片工作协程（不取消外层协调中的预加载任务）。
  ///
  /// Cancels all active chunk workers for [cacheKey] without cancelling the active precache job.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void cancelChunkWorkers(String cacheKey) {
    _playbackWindows.remove(cacheKey);
    final activeMap = _activeChunks.remove(cacheKey);
    if (activeMap != null) {
      for (final task in activeMap.values) {
        task.cancel();
      }
    }
  }

  /// 仅取消指定 [cacheKey] 归属在线播放的分片任务（`!isPrecacheOwned`），绝不影响独立后台预加载。
  ///
  /// Cancels only playback-owned (`!isPrecacheOwned`) chunk workers for [cacheKey],
  /// leaving standalone background precache tasks intact.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void cancelPlaybackChunks(String cacheKey) {
    _playbackWindows.remove(cacheKey);
    final activeMap = _activeChunks[cacheKey];
    if (activeMap == null) return;
    for (final entry in List<MapEntry<int, _ActiveChunkTask>>.of(activeMap.entries)) {
      if (!entry.value.isPrecacheOwned) {
        activeMap.remove(entry.key);
        entry.value.cancel();
      }
    }
    if (activeMap.isEmpty) {
      _activeChunks.remove(cacheKey);
    }
  }

  /// 仅取消指定 [cacheKey] 的排队/活跃预加载任务及 `isPrecacheOwned == true` 分片（不中断在线播放）。
  ///
  /// Cancels only precache jobs and `isPrecacheOwned` chunk workers for [cacheKey],
  /// preserving active playback chunks.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void cancelPrecacheTasks(String cacheKey) {
    final activeMap = _activeChunks[cacheKey];
    if (activeMap != null) {
      for (final entry in List<MapEntry<int, _ActiveChunkTask>>.of(activeMap.entries)) {
        if (entry.value.isPrecacheOwned) {
          activeMap.remove(entry.key);
          entry.value.cancel();
        }
      }
      if (activeMap.isEmpty) {
        _activeChunks.remove(cacheKey);
      }
    }

    final activeJob = _activePrecaches[cacheKey];
    activeJob?.cancel();

    _pendingPrecaches.removeWhere((job) {
      if (job.cacheKey == cacheKey) {
        job.cancel();
        if (!job.completer.isCompleted) job.completer.complete();
        return true;
      }
      return false;
    });
  }

  /// 取消指定 [cacheKey] 的全部进行中分片下载与预加载任务（用于删除缓存与销毁）。
  ///
  /// Cancels all active chunk workers and pending/active precache jobs for [cacheKey].
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void cancelKeyTasks(String cacheKey) {
    _playbackWindows.remove(cacheKey);

    final activeMap = _activeChunks.remove(cacheKey);
    if (activeMap != null) {
      for (final task in activeMap.values) {
        task.cancel();
      }
    }

    final activeJob = _activePrecaches[cacheKey];
    activeJob?.cancel();

    _pendingPrecaches.removeWhere((job) {
      if (job.cacheKey == cacheKey) {
        job.cancel();
        if (!job.completer.isCompleted) job.completer.complete();
        return true;
      }
      return false;
    });
  }

  /// 取消所有活跃及排队中的后台预加载任务（仅取消 `isPrecacheOwned == true` 分片，保留正在播放的分片）。
  ///
  /// Cancels all active and queued background precache jobs and `isPrecacheOwned` chunks,
  /// preserving active playback chunks.
  void cancelAllPrecaches() {
    for (final job in List<_PrecacheJob>.of(_pendingPrecaches)) {
      job.cancel();
      if (!job.completer.isCompleted) job.completer.complete();
    }
    _pendingPrecaches.clear();

    for (final job in List<_PrecacheJob>.of(_activePrecaches.values)) {
      job.cancel();
      final chunks = _activeChunks[job.cacheKey];
      if (chunks != null) {
        for (final entry in List<MapEntry<int, _ActiveChunkTask>>.of(chunks.entries)) {
          if (entry.value.isPrecacheOwned) {
            chunks.remove(entry.key);
            entry.value.cancel();
          }
        }
        if (chunks.isEmpty) {
          _activeChunks.remove(job.cacheKey);
        }
      }
    }
  }

  /// 取消全部下载任务并关闭进度流，释放调度器资源。
  ///
  /// Cancels all active tasks and closes the progress stream on disposal.
  Future<void> dispose() async {
    _disposed = true;
    cancelAllPrecaches();
    for (final key in List<String>.of(_activeChunks.keys)) {
      cancelKeyTasks(key);
    }
    _playbackWindows.clear();
    if (_inFlightWorkers.isNotEmpty) {
      await Future.wait<void>(List<Future<void>>.of(_inFlightWorkers)).catchError((_) => <void>[]);
    }
    if (!_progressController.isClosed) {
      await _progressController.close();
    }
  }

  void _emitProgress(VideoCacheProgress progress) {
    if (!_progressController.isClosed) {
      _progressController.add(progress);
    }
  }
}
