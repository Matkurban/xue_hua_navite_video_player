import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../../data/models/video_cache_config.dart';
import '../downloader/http_range_utils.dart';
import '../downloader/segmented_download_scheduler.dart';
import '../store/cache_entry_metadata.dart';
import '../store/cache_eviction_manager.dart';
import '../store/chunked_disk_store.dart';
import '../video_cache_types.dart';

/// 已注册到本机回环代理服务的远程媒体源元数据。
///
/// Registered remote media source metadata held by [LocalVideoCacheProxyServer].
class RegisteredProxySource {
  /// 远程媒体 URL。
  ///
  /// Remote media URL.
  final String url;

  /// 40 位十六进制 SHA-1 缓存键。
  ///
  /// 40-character hexadecimal SHA-1 cache key.
  final String cacheKey;

  /// 可选单源自定义 HTTP 请求头。
  ///
  /// Optional per-source custom HTTP request headers.
  final Map<String, String>? headers;

  /// 创建已注册的代理源对象。
  ///
  /// Creates a [RegisteredProxySource].
  ///
  /// - [url]：远程媒体 URL。Remote media URL.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [headers]：可选自定义 HTTP 请求头。Optional custom HTTP headers.
  const RegisteredProxySource({required this.url, required this.cacheKey, this.headers});
}

class _SparseSlice {
  final int start;
  final int length;
  final File file;

  const _SparseSlice({required this.start, required this.length, required this.file});

  int get end => start + length;
}

/// 本机回环 (`127.0.0.1`) HTTP Range 媒体缓存代理服务器。
///
/// 协同 [ChunkedDiskStore]、[SegmentedDownloadScheduler] 与 [CacheEvictionManager]：
/// - 完整缓存文件直接以 RFC 7233 `200` / `206` / `416` 零网络响应；
/// - 满足多线程分片阈值的大文件启用游标优先 + 前瞻并发分片调度与实时尾部流式读取；
/// - 小文件或禁用分片时采用冷启动直通并支持稀疏切片（如头部 + 尾部 `moov`）免重复下载与自动提升；
/// - 严格校验 `Content-Length` 与实际写入字节一致，杜绝 `200 OK` 切片长度错配。
///
/// Loopback (`127.0.0.1`) HTTP Range proxy server backed by [ChunkedDiskStore],
/// [SegmentedDownloadScheduler], and [CacheEvictionManager].
class LocalVideoCacheProxyServer {
  /// 固定分片磁盘存储层。
  ///
  /// Backing Schema v2 [ChunkedDiskStore].
  final ChunkedDiskStore store;

  /// 缓存淘汰与引用计数固定管理器。
  ///
  /// Backing [CacheEvictionManager].
  final CacheEvictionManager eviction;

  /// 多线程分片下载调度器。
  ///
  /// Backing [SegmentedDownloadScheduler].
  final SegmentedDownloadScheduler scheduler;

  /// 解析当前缓存目录路径的异步回调。
  ///
  /// Callback resolving the active cache root directory path.
  final Future<String> Function() resolveCacheDir;

  /// 获取当前全局缓存配置的回调。
  ///
  /// Callback returning the active [VideoCacheConfig].
  final VideoCacheConfig Function() configProvider;

  HttpServer? _server;
  final String _sessionToken = _randomHex(16);
  final Map<String, RegisteredProxySource> _sources = <String, RegisteredProxySource>{};
  final Map<String, int> _activeProxyKeyRefCounts = <String, int>{};

  /// 创建本机回环 HTTP 代理服务器实例。
  ///
  /// Creates a [LocalVideoCacheProxyServer].
  ///
  /// - [store]：Schema v2 磁盘存储。Schema v2 disk store.
  /// - [eviction]：缓存淘汰管理器。Cache eviction manager.
  /// - [scheduler]：多线程分片调度器。Segmented download scheduler.
  /// - [resolveCacheDir]：解析缓存目录的回调。Cache directory resolver callback.
  /// - [configProvider]：获取当前配置的回调。Configuration provider callback.
  LocalVideoCacheProxyServer({
    required this.store,
    required this.eviction,
    required this.scheduler,
    required this.resolveCacheDir,
    required this.configProvider,
  });

  void _enterActiveProxyKey(String cacheKey) {
    _activeProxyKeyRefCounts[cacheKey] = (_activeProxyKeyRefCounts[cacheKey] ?? 0) + 1;
  }

  void _leaveActiveProxyKey(String cacheKey) {
    final current = _activeProxyKeyRefCounts[cacheKey] ?? 0;
    if (current <= 1) {
      _activeProxyKeyRefCounts.remove(cacheKey);
    } else {
      _activeProxyKeyRefCounts[cacheKey] = current - 1;
    }
  }

  /// 检查指定 [cacheKey] 当前是否存在正在写入磁盘的代理会话。
  ///
  /// Returns `true` if a proxy handler is actively writing cache data for [cacheKey].
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：存在活跃代理写入返回 `true`，否则返回 `false`。
  /// `true` if a proxy write is active; `false` otherwise.
  bool hasActiveProxyWriter(String cacheKey) => (_activeProxyKeyRefCounts[cacheKey] ?? 0) > 0;

  /// 注册媒体源并生成对应的本机回环代理 URL（按需懒启动 `HttpServer`）。
  ///
  /// Registers [source] and returns its `http://127.0.0.1:<port>/cache/...` proxy URL.
  ///
  /// - [source]：待注册的远程媒体源。Remote media source to register.
  /// - [ext]：推断的媒体容器扩展名（含 `.` 前缀）。Inferred container extension.
  ///
  /// 返回值 / Returns：本机回环代理 URL；绑定失败时返回 `null`。Loopback proxy URL, or `null`.
  Future<String?> registerAndBuildProxyUrl(RegisteredProxySource source, String ext) async {
    await _ensureStarted();
    final server = _server;
    if (server == null) return null;
    _sources[source.cacheKey] = source;
    return 'http://127.0.0.1:${server.port}/cache/$_sessionToken/${source.cacheKey}$ext';
  }

  /// 移除指定 [cacheKey] 的已注册源映射，防止内存泄漏。
  ///
  /// Unregisters the cached source entry for [cacheKey] to prevent memory leaks.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void unregisterSource(String cacheKey) {
    _sources.remove(cacheKey);
  }

  /// 清空所有未固定的已注册源映射。
  ///
  /// Clears all non-pinned registered source entries.
  void clearUnpinnedSources() {
    _sources.removeWhere((key, _) => !eviction.pinRegistry.isPinned(key));
  }

  /// 关闭本机回环 `HttpServer` 并清理全部注册映射。
  ///
  /// Closes the loopback [HttpServer] and clears all registered source entries.
  Future<void> dispose() async {
    _sources.clear();
    _activeProxyKeyRefCounts.clear();
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
  }

  Future<void> _ensureStarted() async {
    if (_server != null) return;
    await Zone.root.run(() async {
      if (_server != null) return;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0, shared: true);
      _server = server;
      server.listen(_handleRequest, onError: (_) {}, cancelOnError: false);
    });
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    try {
      final segments = request.uri.pathSegments;
      if (segments.length != 3 || segments[0] != 'cache' || segments[1] != _sessionToken) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      final fileToken = segments[2];
      final dot = fileToken.indexOf('.');
      final cacheKey = dot > 0 ? fileToken.substring(0, dot) : fileToken;
      final source = _sources[cacheKey];
      if (source == null) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final config = configProvider();
      final cacheDir = await resolveCacheDir();
      final complete = await ChunkedDiskStore.findCompleteFileInDir(
        cacheDir,
        cacheKey,
        maxCacheAge: config.maxCacheAge,
        isPinned: eviction.pinRegistry.isPinned,
      );
      if (complete != null) {
        ChunkedDiskStore.touchFileBestEffort(complete);
        await _serveCompleteLocalFile(request, complete);
        return;
      }

      await _serveUncachedOrPartial(request: request, cacheDir: cacheDir, source: source);
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  Future<void> _serveCompleteLocalFile(HttpRequest request, File file) async {
    final response = request.response;
    final totalLength = await file.length();
    final ext = _extensionOf(file.path);
    final contentType = HttpRangeUtils.mimeFromExtension(ext);

    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentTypeHeader, contentType);

    final parsedRange = HttpRangeUtils.parseRangeHeader(
      request.headers.value(HttpHeaders.rangeHeader),
      totalLength,
    );

    if (parsedRange == ParsedByteRange.unsatisfiable) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalLength');
      await response.close();
      return;
    }

    if (parsedRange != null && parsedRange.interval != null) {
      final range = parsedRange.interval!;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes ${range.start}-${range.end - 1}/$totalLength',
      );
      response.contentLength = range.length;
      if (request.method == 'HEAD') {
        await response.close();
        return;
      }
      await response.addStream(file.openRead(range.start, range.end));
      await response.close();
      return;
    }

    response.statusCode = HttpStatus.ok;
    response.contentLength = totalLength;
    if (request.method == 'HEAD') {
      await response.close();
      return;
    }
    await response.addStream(file.openRead());
    await response.close();
  }

  Future<void> _serveUncachedOrPartial({
    required HttpRequest request,
    required String cacheDir,
    required RegisteredProxySource source,
  }) async {
    final config = configProvider();
    final partDir = await store.ensureV2PartDir(cacheDir, source.cacheKey);
    var meta = await CacheEntryMetadata.readFrom(partDir);
    final rawRangeHeader = request.headers.value(HttpHeaders.rangeHeader);
    final isSuffixRange = rawRangeHeader != null && rawRangeHeader.startsWith('bytes=-');

    final rawRange = HttpRangeUtils.parseRawRangeOffsets(rawRangeHeader);
    final isZeroStart = rawRange == null || rawRange.start == 0;

    // Cold-start fast path when no metadata exists yet and GET starts at byte 0:
    // Avoid an extra probe round-trip for small files or sequential cold starts,
    // while non-zero cold-start Seeks probe 1 byte first to avoid duplicate chunk downloads.
    final slices = await _listLocalSlices(partDir, meta);
    if (meta == null &&
        slices.isEmpty &&
        request.method == 'GET' &&
        !isSuffixRange &&
        isZeroStart) {
      await _serveColdStartDirect(
        request: request,
        cacheDir: cacheDir,
        partDir: partDir,
        source: source,
        rawRangeHeader: rawRangeHeader,
      );
      return;
    }

    meta ??= await scheduler.probeMetadata(
      cacheDir: cacheDir,
      cacheKey: source.cacheKey,
      url: source.url,
      headers: source.headers,
    );

    if (meta == null || meta.totalLength <= 0) {
      await _proxyPassThroughWithoutCache(request: request, source: source);
      return;
    }

    final totalLength = meta.totalLength;
    final canWriteToDisk =
        config.enabled && config.maxCacheBytes > 0 && totalLength <= config.maxSingleFileBytes;
    final useSegmented =
        canWriteToDisk &&
        HttpRangeUtils.shouldUseSegmentedDownload(
          config: config,
          totalLength: totalLength,
          supportsRange: meta.supportsRange,
        );

    if (useSegmented) {
      await _serveSegmentedPlayback(
        request: request,
        cacheDir: cacheDir,
        source: source,
        meta: meta,
      );
      return;
    }

    await _serveSmallOrSingleConnection(
      request: request,
      cacheDir: cacheDir,
      partDir: partDir,
      source: source,
      meta: meta,
      canWriteToDisk: canWriteToDisk,
    );
  }

  Future<void> _serveSegmentedPlayback({
    required HttpRequest request,
    required String cacheDir,
    required RegisteredProxySource source,
    required CacheEntryMetadata meta,
  }) async {
    final response = request.response;
    final totalLength = meta.totalLength;

    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentTypeHeader, meta.contentType);

    final parsedRange = HttpRangeUtils.parseRangeHeader(
      request.headers.value(HttpHeaders.rangeHeader),
      totalLength,
    );
    if (parsedRange == ParsedByteRange.unsatisfiable) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalLength');
      await response.close();
      return;
    }

    final int reqStart;
    final int reqEndExclusive;
    if (parsedRange != null && parsedRange.interval != null) {
      reqStart = parsedRange.interval!.start;
      reqEndExclusive = parsedRange.interval!.end;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $reqStart-${reqEndExclusive - 1}/$totalLength',
      );
      response.contentLength = reqEndExclusive - reqStart;
    } else {
      reqStart = 0;
      reqEndExclusive = totalLength;
      response.statusCode = HttpStatus.ok;
      response.contentLength = totalLength;
    }

    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    _enterActiveProxyKey(source.cacheKey);
    try {
      await _streamSegmentedRange(
        response: response,
        cacheDir: cacheDir,
        source: source,
        meta: meta,
        startOffset: reqStart,
        endExclusive: reqEndExclusive,
      );
    } finally {
      _leaveActiveProxyKey(source.cacheKey);
    }
    final promoted = await store.tryPromoteIfComplete(
      cacheDir: cacheDir,
      cacheKey: source.cacheKey,
      hasActiveWriter: _hasAnyWriter,
    );
    if (promoted) {
      await eviction.evictIfNeeded(cacheDir, configProvider(), hasActiveWriter: _hasAnyWriter);
    }
    await response.close();
  }

  Future<void> _streamSegmentedRange({
    required HttpResponse response,
    required String cacheDir,
    required RegisteredProxySource source,
    required CacheEntryMetadata meta,
    required int startOffset,
    required int endExclusive,
  }) async {
    var activeMeta = meta;
    var cursor = startOffset;
    var integrityRetries = 0;
    var transientFsRetries = 0;

    while (cursor < endExclusive) {
      final complete = await ChunkedDiskStore.findCompleteFileInDir(cacheDir, source.cacheKey);
      if (complete != null) {
        await for (final data in complete.openRead(cursor, endExclusive)) {
          response.add(data);
        }
        await response.flush();
        break;
      }

      scheduler.schedulePlaybackWindow(
        cacheDir: cacheDir,
        cacheKey: source.cacheKey,
        url: source.url,
        headers: source.headers,
        meta: activeMeta,
        cursorByte: cursor,
      );

      final chunkIdx = cursor ~/ activeMeta.chunkSize;
      final localStart = cursor - activeMeta.chunkStartOffset(chunkIdx);
      final chunkEndGlobal = min(endExclusive, activeMeta.chunkEndExclusive(chunkIdx));
      final localTargetEnd = chunkEndGlobal - activeMeta.chunkStartOffset(chunkIdx);

      ({File file, int availableBytes})? ready;
      try {
        ready = await scheduler.waitForChunkData(
          cacheDir: cacheDir,
          cacheKey: source.cacheKey,
          url: source.url,
          headers: source.headers,
          meta: activeMeta,
          chunkIndex: chunkIdx,
          localOffset: localStart,
        );
      } on CacheIntegrityMismatchException {
        if (integrityRetries >= 1) break;
        integrityRetries++;
        final refreshed = await scheduler.probeMetadata(
          cacheDir: cacheDir,
          cacheKey: source.cacheKey,
          url: source.url,
          headers: source.headers,
        );
        if (refreshed == null || refreshed.totalLength <= 0) break;
        activeMeta = refreshed;
        if (cursor >= activeMeta.totalLength) break;
        continue;
      }
      if (ready == null || ready.availableBytes <= localStart) {
        break;
      }

      final readEnd = min(localTargetEnd, ready.availableBytes);
      var stepEmitted = 0;
      try {
        await for (final data in ready.file.openRead(localStart, readEnd)) {
          response.add(data);
          stepEmitted += data.length;
        }
      } on FileSystemException {
        // Concurrent `.chk.part` -> `.chk` atomic rename or `.part` -> complete file promotion
        // can race between `waitForChunkData` and `openRead`; advance by emitted bytes and retry.
        cursor += stepEmitted;
        if (stepEmitted > 0) {
          transientFsRetries = 0;
          await response.flush();
          continue;
        }
        transientFsRetries++;
        if (transientFsRetries <= 6) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
          continue;
        }
        break;
      }
      transientFsRetries = 0;
      await response.flush();
      cursor += stepEmitted;
    }
  }

  Future<void> _serveSmallOrSingleConnection({
    required HttpRequest request,
    required String cacheDir,
    required Directory partDir,
    required RegisteredProxySource source,
    required CacheEntryMetadata meta,
    required bool canWriteToDisk,
  }) async {
    final response = request.response;
    final totalLength = meta.totalLength;

    response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    response.headers.set(HttpHeaders.contentTypeHeader, meta.contentType);

    final parsedRange = HttpRangeUtils.parseRangeHeader(
      request.headers.value(HttpHeaders.rangeHeader),
      totalLength,
    );
    if (parsedRange == ParsedByteRange.unsatisfiable) {
      response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
      response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalLength');
      await response.close();
      return;
    }

    final int reqStart;
    final int reqEndExclusive;
    if (parsedRange != null && parsedRange.interval != null) {
      reqStart = parsedRange.interval!.start;
      reqEndExclusive = parsedRange.interval!.end;
      response.statusCode = HttpStatus.partialContent;
      response.headers.set(
        HttpHeaders.contentRangeHeader,
        'bytes $reqStart-${reqEndExclusive - 1}/$totalLength',
      );
      response.contentLength = reqEndExclusive - reqStart;
    } else {
      reqStart = 0;
      reqEndExclusive = totalLength;
      response.statusCode = HttpStatus.ok;
      response.contentLength = totalLength;
    }

    if (request.method == 'HEAD') {
      await response.close();
      return;
    }

    var cursor = reqStart;
    while (cursor < reqEndExclusive) {
      final complete = await ChunkedDiskStore.findCompleteFileInDir(cacheDir, source.cacheKey);
      if (complete != null) {
        await for (final chunk in complete.openRead(cursor, reqEndExclusive)) {
          response.add(chunk);
        }
        await response.flush();
        break;
      }

      final slices = await _listLocalSlices(partDir, meta);
      _SparseSlice? hit;
      for (final s in slices) {
        if (s.start <= cursor && s.end > cursor) {
          if (hit == null || s.end > hit.end) {
            hit = s;
          }
        }
      }

      if (hit != null) {
        final sliceEnd = min(reqEndExclusive, hit.end);
        await for (final data in hit.file.openRead(cursor - hit.start, sliceEnd - hit.start)) {
          response.add(data);
        }
        await response.flush();
        cursor = sliceEnd;
        continue;
      }

      // Compute the exact missing gap before the next cached slice.
      var gapEndExclusive = reqEndExclusive;
      for (final s in slices) {
        if (s.start > cursor && s.start < gapEndExclusive) {
          gapEndExclusive = s.start;
        }
      }

      final gapResult = await _fetchGapAndCacheSlice(
        response: response,
        cacheDir: cacheDir,
        partDir: partDir,
        source: source,
        meta: meta,
        gapStart: cursor,
        gapEndExclusive: gapEndExclusive,
        canWriteToDisk: canWriteToDisk,
        holdFinalChunk: canWriteToDisk && gapEndExclusive == reqEndExclusive,
      );
      if (gapResult.forwarded <= 0) break;

      if (canWriteToDisk) {
        await _tryAssembleSlicesAndPromote(
          cacheDir: cacheDir,
          partDir: partDir,
          cacheKey: source.cacheKey,
          meta: meta,
        );
      }
      if (gapResult.heldFinalChunk != null) {
        response.add(gapResult.heldFinalChunk!);
        await response.flush();
      }
      cursor += gapResult.forwarded;
    }

    await response.close();
  }

  Future<void> _serveColdStartDirect({
    required HttpRequest request,
    required String cacheDir,
    required Directory partDir,
    required RegisteredProxySource source,
    required String? rawRangeHeader,
  }) async {
    final config = configProvider();
    final response = request.response;
    final uri = Uri.parse(source.url);
    final client = HttpClient()..connectionTimeout = config.connectTimeout;
    RandomAccessFile? raf;
    ExternalChunkLease? chunk0Lease;
    File? targetSliceFile;
    var wroteBytes = false;
    var promoted = false;
    var exceededMaxSingleFile = false;

    var enteredProxyKey = true;
    _enterActiveProxyKey(source.cacheKey);
    void leaveProxyKeyOnce() {
      if (enteredProxyKey) {
        enteredProxyKey = false;
        _leaveActiveProxyKey(source.cacheKey);
      }
    }

    try {
      final rawRange = HttpRangeUtils.parseRawRangeOffsets(rawRangeHeader);
      final requestedStart = rawRange?.start ?? 0;
      final requestedEndInclusive = rawRange?.endInclusive;

      final upReq = await client.getUrl(uri);
      HttpRangeUtils.applyHeaders(
        upReq,
        defaultHeaders: config.defaultHeaders,
        sourceHeaders: source.headers,
      );
      if (rawRangeHeader != null) {
        upReq.headers.set(HttpHeaders.rangeHeader, rawRangeHeader);
      } else {
        upReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
      }

      final upRes = await upReq.close().timeout(config.readTimeout);
      final parsedCr = HttpRangeUtils.parseContentRange(
        upRes.headers.value(HttpHeaders.contentRangeHeader),
      );
      var totalLength = parsedCr?.totalLength ?? -1;
      if (totalLength <= 0 && upRes.statusCode == HttpStatus.ok && upRes.contentLength > 0) {
        totalLength = upRes.contentLength;
      }
      final acceptRanges = (upRes.headers.value(HttpHeaders.acceptRangesHeader) ?? '')
          .toLowerCase();
      final supportsRange =
          upRes.statusCode == HttpStatus.partialContent || acceptRanges.contains('bytes');
      final rawCt = upRes.headers.value(HttpHeaders.contentTypeHeader);
      final contentType = (rawCt != null && rawCt.isNotEmpty)
          ? rawCt.split(';').first.trim()
          : 'video/mp4';
      final ext = VideoCacheKeyUtils.inferExtension(source.url, contentType: contentType);
      final now = DateTime.now().millisecondsSinceEpoch;
      final meta = CacheEntryMetadata(
        url: source.url,
        totalLength: totalLength,
        chunkSize: config.segmentSizeBytes,
        chunkCount: CacheEntryMetadata.computeChunkCount(totalLength, config.segmentSizeBytes),
        contentType: contentType,
        ext: ext,
        etag: upRes.headers.value(HttpHeaders.etagHeader),
        lastModified: upRes.headers.value(HttpHeaders.lastModifiedHeader),
        supportsRange: supportsRange,
        createdAtMs: now,
        updatedAtMs: now,
      );

      final canCache =
          config.enabled &&
          config.maxCacheBytes > 0 &&
          (totalLength <= 0 || totalLength <= config.maxSingleFileBytes) &&
          (upRes.statusCode == HttpStatus.ok || upRes.statusCode == HttpStatus.partialContent);

      final useSegmented =
          canCache &&
          HttpRangeUtils.shouldUseSegmentedDownload(
            config: config,
            totalLength: totalLength,
            supportsRange: supportsRange,
          );
      final writeStartOffset = upRes.statusCode == HttpStatus.partialContent
          ? (parsedCr?.start ?? requestedStart)
          : 0;

      if (useSegmented && writeStartOffset != 0) {
        if (totalLength > 0 && await CacheEntryMetadata.readFrom(partDir) == null) {
          await meta.writeTo(partDir);
        }
        client.close(force: true);
        leaveProxyKeyOnce();
        await _serveSegmentedPlayback(
          request: request,
          cacheDir: cacheDir,
          source: source,
          meta: meta,
        );
        return;
      }

      if (useSegmented) {
        chunk0Lease = scheduler.claimExternalChunk(source.cacheKey, 0, meta.expectedChunkLength(0));
        if (chunk0Lease == null) {
          // Another concurrent request or precache already owns chunk 0; delegate cleanly.
          if (totalLength > 0 && await CacheEntryMetadata.readFrom(partDir) == null) {
            await meta.writeTo(partDir);
          }
          client.close(force: true);
          leaveProxyKeyOnce();
          await _serveSegmentedPlayback(
            request: request,
            cacheDir: cacheDir,
            source: source,
            meta: meta,
          );
          return;
        }
      }

      if (canCache && totalLength > 0) {
        await meta.writeTo(partDir);
      }

      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, contentType);

      // Bug #7 fix: NEVER mismatch declared Content-Length vs written bytes when upstream ignores Range and returns 200 OK.
      var expectedOutLength = -1;
      final bool slice200ForClientRange =
          rawRangeHeader != null && upRes.statusCode == HttpStatus.ok;

      if (rawRangeHeader != null && upRes.statusCode == HttpStatus.partialContent) {
        response.statusCode = HttpStatus.partialContent;
        final cr = upRes.headers.value(HttpHeaders.contentRangeHeader);
        if (cr != null) {
          response.headers.set(HttpHeaders.contentRangeHeader, cr);
        } else if (totalLength > 0) {
          final endInc = requestedEndInclusive != null
              ? min(requestedEndInclusive, totalLength - 1)
              : (totalLength - 1);
          response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $requestedStart-$endInc/$totalLength',
          );
        }
        if (upRes.contentLength >= 0) {
          response.contentLength = upRes.contentLength;
          expectedOutLength = upRes.contentLength;
        }
      } else if (slice200ForClientRange && totalLength > 0) {
        final clampedEnd = requestedEndInclusive != null
            ? min(requestedEndInclusive, totalLength - 1)
            : (totalLength - 1);
        if (requestedStart >= totalLength || clampedEnd < requestedStart) {
          response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalLength');
          if (chunk0Lease != null) {
            scheduler.releaseExternalChunk(chunk0Lease);
            chunk0Lease = null;
          }
          await upRes.drain<void>();
          await response.close();
          return;
        }
        final sliceLen = clampedEnd - requestedStart + 1;
        response.statusCode = HttpStatus.partialContent;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $requestedStart-$clampedEnd/$totalLength',
        );
        response.contentLength = sliceLen;
        expectedOutLength = sliceLen;
      } else if (rawRangeHeader == null &&
          upRes.statusCode == HttpStatus.partialContent &&
          requestedStart == 0) {
        response.statusCode = HttpStatus.ok;
        if (upRes.contentLength >= 0) {
          response.contentLength = upRes.contentLength;
          expectedOutLength = upRes.contentLength;
        }
      } else {
        response.statusCode = upRes.statusCode;
        if (upRes.contentLength >= 0 && !slice200ForClientRange) {
          response.contentLength = upRes.contentLength;
          expectedOutLength = upRes.contentLength;
        }
      }

      if (useSegmented) {
        final lease = chunk0Lease!;
        final reqEndExclusive = requestedEndInclusive != null
            ? min(totalLength, requestedEndInclusive + 1)
            : totalLength;
        final chunk0Len = meta.expectedChunkLength(0);
        final coldStopAt = min(chunk0Len, reqEndExclusive);
        if (meta.chunkCount > 1) {
          scheduler.schedulePlaybackWindow(
            cacheDir: cacheDir,
            cacheKey: source.cacheKey,
            url: source.url,
            headers: source.headers,
            meta: meta,
            cursorByte: meta.chunkStartOffset(1),
          );
        }
        var written0 = 0;
        var chunk0Failed = false;
        Object? chunk0Error;
        try {
          targetSliceFile = ChunkedDiskStore.chunkPartFile(partDir, 0);
          raf = await targetSliceFile.open(mode: FileMode.writeOnly);
          var sinceFlush = 0;
          await for (final chunk in upRes) {
            final remaining = coldStopAt - written0;
            if (remaining <= 0) break;
            final slice = chunk.length <= remaining ? chunk : chunk.sublist(0, remaining);
            await raf.writeFrom(slice);
            written0 += slice.length;
            sinceFlush += slice.length;
            wroteBytes = true;
            response.add(slice);
            if (sinceFlush >= 64 * 1024 && written0 < coldStopAt) {
              await raf.flush();
              sinceFlush = 0;
              scheduler.notifyExternalChunkProgress(lease, written0);
            }
            if (written0 >= coldStopAt) break;
          }
          await raf.flush();
          await raf.close();
          raf = null;
          client.close(force: true);
          if (written0 >= chunk0Len) {
            await ChunkedDiskStore.finalizeChunk(partDir, 0, chunk0Len);
          }
        } catch (e) {
          chunk0Failed = true;
          chunk0Error = e;
          rethrow;
        } finally {
          try {
            await raf?.flush();
            await raf?.close();
          } catch (_) {}
          raf = null;
          if (!chunk0Failed && written0 > 0) {
            scheduler.notifyExternalChunkProgress(lease, written0);
          }
          scheduler.releaseExternalChunk(lease, failed: chunk0Failed, error: chunk0Error);
          chunk0Lease = null;
        }
        await response.flush();

        try {
          if (written0 < reqEndExclusive) {
            await _streamSegmentedRange(
              response: response,
              cacheDir: cacheDir,
              source: source,
              meta: meta,
              startOffset: written0,
              endExclusive: reqEndExclusive,
            );
          }
        } finally {
          leaveProxyKeyOnce();
        }
        promoted = await store.tryPromoteIfComplete(
          cacheDir: cacheDir,
          cacheKey: source.cacheKey,
          hasActiveWriter: _hasAnyWriter,
        );
        if (promoted) {
          await eviction.evictIfNeeded(cacheDir, config, hasActiveWriter: _hasAnyWriter);
        }
        await response.close();
        return;
      }

      if (canCache) {
        targetSliceFile = writeStartOffset == 0
            ? ChunkedDiskStore.chunkPartFile(partDir, 0)
            : File('${partDir.path}/$writeStartOffset.slice');
        raf = await targetSliceFile.open(mode: FileMode.writeOnly);
      }

      var upstreamOffset = writeStartOffset;
      var totalWrittenToDisk = 0;
      var sentOutBytes = 0;
      List<int>? heldFinalChunk;

      void emitOutChunk(List<int> outChunk) {
        if (outChunk.isEmpty) return;
        if (canCache &&
            !exceededMaxSingleFile &&
            expectedOutLength > 0 &&
            sentOutBytes + outChunk.length >= expectedOutLength) {
          if (heldFinalChunk == null) {
            heldFinalChunk = outChunk;
          } else {
            heldFinalChunk = <int>[...heldFinalChunk!, ...outChunk];
          }
          sentOutBytes += outChunk.length;
        } else {
          response.add(outChunk);
          sentOutBytes += outChunk.length;
        }
      }

      await for (final chunk in upRes) {
        // Bug #8 fix: enforce maxSingleFileBytes dynamically even when Content-Length is unknown.
        if (raf != null) {
          if (totalWrittenToDisk + chunk.length > config.maxSingleFileBytes) {
            exceededMaxSingleFile = true;
            await raf.close();
            raf = null;
            try {
              if (targetSliceFile != null && await targetSliceFile.exists()) {
                await targetSliceFile.delete();
              }
            } catch (_) {}
          } else {
            await raf.writeFrom(chunk);
            totalWrittenToDisk += chunk.length;
            wroteBytes = true;
          }
        }

        if (slice200ForClientRange) {
          final chunkStart = upstreamOffset;
          final chunkEnd = upstreamOffset + chunk.length;
          final wantEnd = requestedEndInclusive != null ? (requestedEndInclusive + 1) : chunkEnd;
          if (chunkEnd > requestedStart && chunkStart < wantEnd) {
            final s = max(0, requestedStart - chunkStart);
            final e = min(chunk.length, wantEnd - chunkStart);
            emitOutChunk(chunk.sublist(s, e));
          }
          upstreamOffset = chunkEnd;
          if (requestedEndInclusive != null && upstreamOffset > requestedEndInclusive) {
            break;
          }
        } else {
          emitOutChunk(chunk);
        }
      }

      if (raf != null) {
        await raf.flush();
        await raf.close();
        raf = null;
      }

      leaveProxyKeyOnce();

      if (exceededMaxSingleFile) {
        await store.removeCacheByKey(cacheDir, source.cacheKey);
      } else if (wroteBytes && totalLength > 0) {
        if (writeStartOffset == 0 && totalWrittenToDisk >= totalLength) {
          final finalMeta = meta.copyWith(
            chunkSize: totalLength,
            chunkCount: 1,
            updatedAtMs: DateTime.now().millisecondsSinceEpoch,
          );
          await finalMeta.writeTo(partDir);
          await ChunkedDiskStore.finalizeChunk(partDir, 0, totalLength);
          promoted = await store.tryPromoteIfComplete(
            cacheDir: cacheDir,
            cacheKey: source.cacheKey,
            hasActiveWriter: _hasAnyWriter,
          );
          if (promoted) {
            await eviction.evictIfNeeded(cacheDir, config, hasActiveWriter: _hasAnyWriter);
          }
        } else {
          await _tryAssembleSlicesAndPromote(
            cacheDir: cacheDir,
            partDir: partDir,
            cacheKey: source.cacheKey,
            meta: meta,
          );
          promoted = true;
        }
      }

      if (heldFinalChunk != null) {
        response.add(heldFinalChunk!);
      }
      await response.close();
    } finally {
      try {
        await raf?.flush();
        await raf?.close();
      } catch (_) {}
      raf = null;
      if (chunk0Lease != null) {
        scheduler.releaseExternalChunk(chunk0Lease, failed: true);
        chunk0Lease = null;
      }
      leaveProxyKeyOnce();
      client.close(force: true);
      if (wroteBytes && !promoted && !exceededMaxSingleFile) {
        await eviction.evictIfNeeded(cacheDir, config, hasActiveWriter: _hasAnyWriter);
      }
    }
  }

  Future<({int forwarded, List<int>? heldFinalChunk})> _fetchGapAndCacheSlice({
    required HttpResponse response,
    required String cacheDir,
    required Directory partDir,
    required RegisteredProxySource source,
    required CacheEntryMetadata meta,
    required int gapStart,
    required int gapEndExclusive,
    required bool canWriteToDisk,
    required bool holdFinalChunk,
  }) async {
    final config = configProvider();
    final uri = Uri.parse(source.url);
    final client = HttpClient()..connectionTimeout = config.connectTimeout;
    RandomAccessFile? raf;
    var forwarded = 0;
    List<int>? heldFinalChunk;
    final targetSpan = gapEndExclusive - gapStart;

    void emitSlice(List<int> slice) {
      if (slice.isEmpty) return;
      if (holdFinalChunk && forwarded + slice.length >= targetSpan) {
        if (heldFinalChunk == null) {
          heldFinalChunk = slice;
        } else {
          heldFinalChunk = <int>[...heldFinalChunk!, ...slice];
        }
      } else {
        response.add(slice);
      }
      forwarded += slice.length;
    }

    _enterActiveProxyKey(source.cacheKey);
    try {
      final upReq = await client.getUrl(uri);
      HttpRangeUtils.applyHeaders(
        upReq,
        defaultHeaders: config.defaultHeaders,
        sourceHeaders: source.headers,
      );
      upReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$gapStart-${gapEndExclusive - 1}');
      final upRes = await upReq.close().timeout(config.readTimeout);

      if (upRes.statusCode == HttpStatus.partialContent) {
        if (canWriteToDisk) {
          final sliceFile = gapStart == 0
              ? ChunkedDiskStore.chunkPartFile(partDir, 0)
              : File('${partDir.path}/$gapStart.slice');
          raf = await sliceFile.open(mode: FileMode.writeOnly);
        }
        await for (final chunk in upRes) {
          final remaining = targetSpan - forwarded;
          if (remaining <= 0) break;
          final slice = chunk.length <= remaining ? chunk : chunk.sublist(0, remaining);
          if (raf != null) {
            await raf.writeFrom(slice);
          }
          emitSlice(slice);
          if (forwarded >= targetSpan) break;
        }
        if (heldFinalChunk == null) {
          await response.flush();
        }
        return (forwarded: forwarded, heldFinalChunk: heldFinalChunk);
      }

      if (upRes.statusCode == HttpStatus.ok) {
        if (canWriteToDisk && gapStart == 0) {
          raf = await ChunkedDiskStore.chunkPartFile(partDir, 0).open(mode: FileMode.writeOnly);
        }
        var streamPos = 0;
        await for (final chunk in upRes) {
          final chunkStart = streamPos;
          final chunkEnd = streamPos + chunk.length;
          streamPos = chunkEnd;
          if (raf != null) {
            await raf.writeFrom(chunk);
          }
          if (chunkEnd <= gapStart) continue;
          if (chunkStart >= gapEndExclusive) break;
          final s = max(0, gapStart - chunkStart);
          final e = min(chunk.length, gapEndExclusive - chunkStart);
          emitSlice((s == 0 && e == chunk.length) ? chunk : chunk.sublist(s, e));
          if (streamPos >= gapEndExclusive && raf == null) break;
        }
        if (heldFinalChunk == null) {
          await response.flush();
        }
        return (forwarded: forwarded, heldFinalChunk: heldFinalChunk);
      }

      await upRes.drain<void>();
      return (forwarded: 0, heldFinalChunk: null);
    } finally {
      _leaveActiveProxyKey(source.cacheKey);
      try {
        await raf?.flush();
        await raf?.close();
      } catch (_) {}
      client.close(force: true);
    }
  }

  Future<void> _tryAssembleSlicesAndPromote({
    required String cacheDir,
    required Directory partDir,
    required String cacheKey,
    required CacheEntryMetadata meta,
  }) async {
    if (_hasAnyWriter(cacheKey)) return;
    if (meta.totalLength <= 0) return;

    final slices = await _listLocalSlices(partDir, meta);
    if (slices.isEmpty) return;

    final intervals = slices.map((s) => ByteInterval(s.start, s.end)).toList();
    if (!ByteInterval.coversRange(intervals, 0, meta.totalLength)) {
      await eviction.evictIfNeeded(cacheDir, configProvider(), hasActiveWriter: _hasAnyWriter);
      return;
    }

    await store.withKeyLock(cacheKey, () async {
      if (_hasAnyWriter(cacheKey)) return;
      if (await ChunkedDiskStore.findCompleteFileInDir(cacheDir, cacheKey) != null) {
        try {
          await partDir.delete(recursive: true);
        } catch (_) {}
        return;
      }

      final targetPath = '$cacheDir/$cacheKey${meta.ext}';
      final tmpFile = File('$targetPath.promoting.tmp.${DateTime.now().microsecondsSinceEpoch}');
      final sink = tmpFile.openWrite(mode: FileMode.writeOnly);
      try {
        var offset = 0;
        while (offset < meta.totalLength) {
          _SparseSlice? best;
          for (final s in slices) {
            if (s.start <= offset && s.end > offset) {
              if (best == null || s.end > best.end) {
                best = s;
              }
            }
          }
          if (best == null) {
            throw StateError('Slice gap during promotion at offset $offset');
          }
          final copyEnd = min(meta.totalLength, best.end);
          await sink.addStream(best.file.openRead(offset - best.start, copyEnd - best.start));
          offset = copyEnd;
        }
        await sink.flush();
        await sink.close();
        if (await tmpFile.length() != meta.totalLength) {
          throw StateError('Promoted slice assembly length mismatch');
        }
        await tmpFile.rename(targetPath);
        try {
          await partDir.delete(recursive: true);
        } catch (_) {}
      } catch (_) {
        try {
          await sink.close();
        } catch (_) {}
        try {
          if (await tmpFile.exists()) await tmpFile.delete();
        } catch (_) {}
      }
    });

    await eviction.evictIfNeeded(cacheDir, configProvider(), hasActiveWriter: _hasAnyWriter);
  }

  Future<List<_SparseSlice>> _listLocalSlices(Directory partDir, CacheEntryMetadata? meta) async {
    if (!await partDir.exists()) return const <_SparseSlice>[];
    final result = <_SparseSlice>[];
    final chunkSize = meta?.chunkSize ?? configProvider().segmentSizeBytes;

    try {
      await for (final entity in partDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = CacheEvictionManager.basename(entity.path);
        int? start;
        if (name.endsWith('.chk')) {
          final idx = int.tryParse(name.substring(0, name.length - '.chk'.length));
          if (idx != null && idx >= 0) start = idx * chunkSize;
        } else if (name.endsWith('.chk.part')) {
          final idx = int.tryParse(name.substring(0, name.length - '.chk.part'.length));
          if (idx != null && idx >= 0) start = idx * chunkSize;
        } else if (name.endsWith('.slice')) {
          final off = int.tryParse(name.substring(0, name.length - '.slice'.length));
          if (off != null && off >= 0) start = off;
        }
        if (start == null) continue;
        try {
          final len = await entity.length();
          if (len > 0) {
            result.add(_SparseSlice(start: start, length: len, file: entity));
          }
        } catch (_) {}
      }
    } on FileSystemException catch (_) {}

    result.sort((a, b) {
      final cmp = a.start.compareTo(b.start);
      return cmp != 0 ? cmp : b.length.compareTo(a.length);
    });
    return result;
  }

  Future<void> _proxyPassThroughWithoutCache({
    required HttpRequest request,
    required RegisteredProxySource source,
  }) async {
    final config = configProvider();
    final response = request.response;
    final client = HttpClient()..connectionTimeout = config.connectTimeout;
    try {
      final upReq = await client.openUrl(request.method, Uri.parse(source.url));
      HttpRangeUtils.applyHeaders(
        upReq,
        defaultHeaders: config.defaultHeaders,
        sourceHeaders: source.headers,
      );
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null) {
        upReq.headers.set(HttpHeaders.rangeHeader, range);
      }
      final upRes = await upReq.close().timeout(config.readTimeout);
      response.statusCode = upRes.statusCode;
      final ct = upRes.headers.value(HttpHeaders.contentTypeHeader);
      if (ct != null) response.headers.set(HttpHeaders.contentTypeHeader, ct);
      final cr = upRes.headers.value(HttpHeaders.contentRangeHeader);
      if (cr != null) response.headers.set(HttpHeaders.contentRangeHeader, cr);
      if (upRes.contentLength >= 0) response.contentLength = upRes.contentLength;
      if (request.method != 'HEAD') {
        await response.addStream(upRes);
      }
      await response.close();
    } finally {
      client.close(force: true);
    }
  }

  bool _hasAnyWriter(String cacheKey) {
    return hasActiveProxyWriter(cacheKey) || scheduler.hasActiveWriter(cacheKey);
  }

  static String _extensionOf(String path) {
    final name = CacheEvictionManager.basename(path);
    final dot = name.lastIndexOf('.');
    return dot > 0 ? name.substring(dot).toLowerCase() : '.mp4';
  }

  static String _randomHex(int length) {
    final rng = Random.secure();
    const chars = '0123456789abcdef';
    return List<String>.generate(length, (_) => chars[rng.nextInt(chars.length)]).join();
  }
}
