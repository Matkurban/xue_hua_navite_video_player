import Foundation

/// 单分片流式 `URLSessionDataDelegate` 下载会话（零内存缓冲 OOM 风险，实时落盘至 `<i>.chk.part`）。
///
/// Streaming `URLSessionDataDelegate` single-chunk downloader writing directly to
/// `<i>.chk.part` with bounded memory usage (Bug #2 fix: eliminates full-video RAM buffering).
private final class StreamingChunkDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let partFileURL: URL
    let expectedStartOffset: Int64
    let targetLength: Int64
    let initialResumeOffset: Int64
    let validateIntegrity: Bool
    let meta: MediaCacheEntryMeta
    let onFlush: (Int64, Int) -> Void

    private let semaphore = DispatchSemaphore(value: 0)
    private let stateLock = NSLock()
    private var fileHandle: FileHandle?
    private var writtenBytes: Int64
    private var advancedBytes: Int64 = 0
    private var bytesSinceFlush: Int = 0
    private var skipLeadingBytes: Int64 = 0
    private var statusCode: Int = 0
    private var integrityMismatch = false
    private var terminalError: Error?
    private var cancelled = false
    private weak var activeTask: URLSessionDataTask?
    private var session: URLSession?

    init(
        partFileURL: URL,
        expectedStartOffset: Int64,
        targetLength: Int64,
        initialResumeOffset: Int64,
        validateIntegrity: Bool,
        meta: MediaCacheEntryMeta,
        onFlush: @escaping (Int64, Int) -> Void
    ) {
        self.partFileURL = partFileURL
        self.expectedStartOffset = expectedStartOffset
        self.targetLength = targetLength
        self.initialResumeOffset = initialResumeOffset
        self.writtenBytes = initialResumeOffset
        self.validateIntegrity = validateIntegrity
        self.meta = meta
        self.onFlush = onFlush
        super.init()
    }

    struct Result {
        let statusCode: Int
        let writtenBytes: Int64
        let advancedBytes: Int64
        let integrityMismatch: Bool
        let cancelled: Bool
        let error: Error?
    }

    func execute(request: URLRequest, readTimeoutSeconds: TimeInterval) -> Result {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = readTimeoutSeconds
        cfg.timeoutIntervalForResource = max(60.0, readTimeoutSeconds * 4.0)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
        stateLock.lock()
        let alreadyCancelled = cancelled
        session = urlSession
        stateLock.unlock()

        if alreadyCancelled {
            urlSession.invalidateAndCancel()
            return Result(
                statusCode: 0,
                writtenBytes: writtenBytes,
                advancedBytes: 0,
                integrityMismatch: false,
                cancelled: true,
                error: nil
            )
        }

        let task = urlSession.dataTask(with: request)
        stateLock.lock()
        activeTask = task
        stateLock.unlock()
        task.resume()
        semaphore.wait()
        urlSession.invalidateAndCancel()
        closeHandle()

        stateLock.lock()
        defer { stateLock.unlock() }
        return Result(
            statusCode: statusCode,
            writtenBytes: writtenBytes,
            advancedBytes: advancedBytes,
            integrityMismatch: integrityMismatch,
            cancelled: cancelled,
            error: terminalError
        )
    }

    func cancel() {
        stateLock.lock()
        cancelled = true
        let task = activeTask
        let sess = session
        stateLock.unlock()
        task?.cancel()
        sess?.invalidateAndCancel()
    }

    private func closeHandle() {
        stateLock.lock()
        let handle = fileHandle
        fileHandle = nil
        stateLock.unlock()
        handle?.compatSynchronize()
        handle?.compatClose()
    }

    func urlSession(
        _: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        stateLock.lock()
        statusCode = http.statusCode
        let isCancelled = cancelled
        stateLock.unlock()

        if isCancelled {
            completionHandler(.cancel)
            return
        }

        if http.statusCode != 206 && http.statusCode != 200 {
            completionHandler(.cancel)
            return
        }

        let parsedCr = HttpRangeUtils.parseContentRange(
            HttpRangeUtils.headerValue(in: http, for: "Content-Range")
        )
        if validateIntegrity {
            let etag = HttpRangeUtils.headerValue(in: http, for: "ETag")
            let lm = HttpRangeUtils.headerValue(in: http, for: "Last-Modified")
            let respTotal: Int64? = {
                if let t = parsedCr?.totalLength, t > 0 { return t }
                if http.statusCode == 200, http.expectedContentLength > 0 {
                    return http.expectedContentLength
                }
                return nil
            }()
            if meta.conflictsWith(newEtag: etag, newLastModified: lm, newTotalLength: respTotal) {
                stateLock.lock()
                integrityMismatch = true
                stateLock.unlock()
                completionHandler(.cancel)
                return
            }
        }

        var skip: Int64 = 0
        if http.statusCode == 206 {
            if let cr = parsedCr, cr.start != expectedStartOffset {
                if cr.start < expectedStartOffset {
                    skip = expectedStartOffset - cr.start
                } else {
                    stateLock.lock()
                    terminalError = NSError(
                        domain: "MediaCache",
                        code: -10,
                        userInfo: [NSLocalizedDescriptionKey: "Content-Range start mismatch"]
                    )
                    stateLock.unlock()
                    completionHandler(.cancel)
                    return
                }
            }
        } else {
            skip = expectedStartOffset
        }

        let fm = FileManager.default
        if !fm.fileExists(atPath: partFileURL.path) {
            fm.createFile(atPath: partFileURL.path, contents: nil, attributes: nil)
        }
        do {
            let handle = try FileHandle(forUpdating: partFileURL)
            try handle.compatSeek(toOffset: UInt64(initialResumeOffset))
            stateLock.lock()
            fileHandle = handle
            skipLeadingBytes = skip
            stateLock.unlock()
            completionHandler(.allow)
        } catch {
            stateLock.lock()
            terminalError = error
            stateLock.unlock()
            completionHandler(.cancel)
        }
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateLock.lock()
        if cancelled || fileHandle == nil {
            stateLock.unlock()
            dataTask.cancel()
            return
        }
        var slice = data
        if skipLeadingBytes > 0 {
            if Int64(slice.count) <= skipLeadingBytes {
                skipLeadingBytes -= Int64(slice.count)
                stateLock.unlock()
                return
            }
            slice = slice.subdata(in: Int(skipLeadingBytes)..<slice.count)
            skipLeadingBytes = 0
        }
        let remaining = targetLength - writtenBytes
        if remaining <= 0 {
            stateLock.unlock()
            dataTask.cancel()
            return
        }
        if Int64(slice.count) > remaining {
            slice = slice.subdata(in: 0..<Int(remaining))
        }
        guard !slice.isEmpty, let handle = fileHandle else {
            stateLock.unlock()
            return
        }
        do {
            try handle.compatWrite(slice)
            writtenBytes += Int64(slice.count)
            advancedBytes += Int64(slice.count)
            bytesSinceFlush += slice.count
            let currentWritten = writtenBytes
            let shouldFlush = bytesSinceFlush >= 64 * 1024 || currentWritten >= targetLength
            let reachedTarget = currentWritten >= targetLength
            if shouldFlush {
                handle.compatSynchronize()
                bytesSinceFlush = 0
            }
            stateLock.unlock()
            onFlush(currentWritten, slice.count)
            if reachedTarget {
                dataTask.cancel()
            }
        } catch {
            terminalError = error
            stateLock.unlock()
            dataTask.cancel()
        }
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stateLock.lock()
        if let err = error, !cancelled && writtenBytes < targetLength {
            terminalError = terminalError ?? err
        }
        stateLock.unlock()
        closeHandle()
        semaphore.signal()
    }
}

/// Apple 端多线程分片下载调度器（驱动 `AVAssetResourceLoaderDelegate` 在线播放预取与后台预加载队列）。
///
/// Apple multi-threaded segmented download scheduler driving `AVAssetResourceLoaderDelegate`
/// playback lookahead, seek preemption, live-tail chunk streaming, and bounded-concurrency precache queues.
final class SegmentedDownloadScheduler: @unchecked Sendable {
    /// 单个活跃分片下载任务句柄（支持条件变量唤醒实时读取与抢占取消）。
    ///
    /// Active chunk download task handle with `NSCondition` wakeups and cancellation.
    final class ActiveChunkTask: @unchecked Sendable {
        let cacheKey: String
        let chunkIndex: Int
        let expectedLength: Int64
        let isPrefetch: Bool
        let condition = NSCondition()
        var writtenBytes: Int64 = 0
        var isDone: Bool = false
        var isCancelled: Bool = false
        var isFailed: Bool = false
        var integrityMismatch: Bool = false
        var error: Error?
        fileprivate var currentStream: StreamingChunkDownload?

        init(cacheKey: String, chunkIndex: Int, expectedLength: Int64, isPrefetch: Bool) {
            self.cacheKey = cacheKey
            self.chunkIndex = chunkIndex
            self.expectedLength = expectedLength
            self.isPrefetch = isPrefetch
        }

        func notifyWaiters() {
            condition.lock()
            condition.broadcast()
            condition.unlock()
        }

        func waitForUpdate(timeoutSeconds: TimeInterval = 2.0) {
            condition.lock()
            if !isDone {
                _ = condition.wait(until: Date().addingTimeInterval(timeoutSeconds))
            }
            condition.unlock()
        }

        func cancel() {
            condition.lock()
            isCancelled = true
            let stream = currentStream
            currentStream = nil
            isDone = true
            condition.broadcast()
            condition.unlock()
            stream?.cancel()
        }
    }

    private final class PrecacheJob: @unchecked Sendable {
        let url: URL
        let cacheKey: String
        let cacheDir: URL
        let headers: [String: String]?
        let preloadBytes: Int64?
        let maxSingleFileBytesOverride: Int64?
        let maxCacheBytesOverride: Int64?
        let onDone: () -> Void

        private let lock = NSLock()
        private var _cancelled = false
        private var _activeWorkers = 0

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _cancelled
        }

        var activeWorkers: Int {
            lock.lock()
            defer { lock.unlock() }
            return _activeWorkers
        }

        init(
            url: URL,
            cacheKey: String,
            cacheDir: URL,
            headers: [String: String]?,
            preloadBytes: Int64?,
            maxSingleFileBytesOverride: Int64?,
            maxCacheBytesOverride: Int64?,
            onDone: @escaping () -> Void
        ) {
            self.url = url
            self.cacheKey = cacheKey
            self.cacheDir = cacheDir
            self.headers = headers
            self.preloadBytes = preloadBytes
            self.maxSingleFileBytesOverride = maxSingleFileBytesOverride
            self.maxCacheBytesOverride = maxCacheBytesOverride
            self.onDone = onDone
        }

        func incrementWorkers() {
            lock.lock()
            _activeWorkers += 1
            lock.unlock()
        }

        func decrementWorkers() {
            lock.lock()
            _activeWorkers = max(0, _activeWorkers - 1)
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            _cancelled = true
            lock.unlock()
        }
    }

    private let store: ChunkedDiskStore
    private let eviction: CacheEvictionManager
    private let configProvider: () -> CacheConfig
    private let workerQueue = DispatchQueue(
        label: "com.kurban.xue_hua_navite_video_player.cache.workers",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let stateLock = NSLock()
    private var activeChunks: [String: [Int: ActiveChunkTask]] = [:]
    private var playbackWindows: [String: (Int, Int)] = [:]
    private var activePrecaches: [String: PrecacheJob] = [:]
    private var pendingPrecaches: [PrecacheJob] = []

    /// 实时后台预加载进度推送回调。
    ///
    /// Optional callback invoked with throttled `CacheProgressData` updates.
    var onProgress: ((CacheProgressData) -> Void)?

    /// 创建多线程分片下载调度器实例。
    ///
    /// Creates a `SegmentedDownloadScheduler`.
    ///
    /// - Parameters:
    ///   - store: Schema v2 固定分片磁盘存储层。Schema v2 disk store.
    ///   - eviction: LRU/TTL 缓存治理管理器。LRU/TTL eviction manager.
    ///   - configProvider: 返回当前生效 `CacheConfig` 的回调。Active config provider.
    init(
        store: ChunkedDiskStore,
        eviction: CacheEvictionManager,
        configProvider: @escaping () -> CacheConfig
    ) {
        self.store = store
        self.eviction = eviction
        self.configProvider = configProvider
    }

    /// 检查指定 `cacheKey` 是否存在活跃分片或预加载写入器。
    ///
    /// Returns `true` if `cacheKey` has any active chunk or precache writer.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 存在活跃写入返回 `true`，否则返回 `false`。`true` if active.
    func hasActiveWriter(_ cacheKey: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let map = activeChunks[cacheKey], !map.isEmpty { return true }
        return activePrecaches[cacheKey] != nil
    }

    /// 仅检查 `cacheKey` 是否存在活跃分片写入器（不含外层预加载协调器）。
    ///
    /// Returns `true` if any chunk worker is currently writing for `cacheKey`.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 存在活跃分片写入返回 `true`。`true` if chunk writer active.
    func hasActiveChunkWriter(_ cacheKey: String) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let map = activeChunks[cacheKey], !map.isEmpty { return true }
        return false
    }

    /// 通过 `GET Range: bytes=0-0` 探测上游媒体元数据并在内容校验冲突时自动重置 `.part` 目录。
    ///
    /// Probes upstream metadata via `GET Range: bytes=0-0` and resets `.part/` on integrity conflict.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - url: 远程媒体 URL。Remote media URL.
    ///   - headers: 可选单源 HTTP 请求头。Optional per-source HTTP headers.
    ///   - maxSingleFileBytesOverride: 可选单文件上限覆盖值。Optional single-file cap override.
    /// - Returns: 解析成功的 `MediaCacheEntryMeta` 或 `nil`。Resolved metadata or `nil`.
    func probeMetadata(
        cacheDir: URL,
        cacheKey: String,
        url: URL,
        headers: [String: String]?,
        maxSingleFileBytesOverride: Int64? = nil
    ) -> MediaCacheEntryMeta? {
        let config = configProvider()
        let effectiveSingleCap = maxSingleFileBytesOverride ?? config.maxSingleFileBytes
        let partDir = store.ensureV2PartDir(in: cacheDir, cacheKey: cacheKey)
        let existing = MediaCacheEntryMeta.read(from: partDir)

        let req = HttpRangeUtils.buildRequest(
            url: url,
            defaultHeaders: config.defaultHeaders,
            sourceHeaders: headers,
            rangeHeader: "bytes=0-0",
            timeoutSeconds: TimeInterval(config.connectTimeoutMs) / 1000.0
        )

        let sem = DispatchSemaphore(value: 0)
        var httpResp: HTTPURLResponse?
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = TimeInterval(config.connectTimeoutMs) / 1000.0
        let session = URLSession(configuration: cfg)
        let task = session.dataTask(with: req) { _, response, _ in
            httpResp = response as? HTTPURLResponse
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + TimeInterval(config.readTimeoutMs) / 1000.0 + 2.0)
        session.invalidateAndCancel()

        guard let http = httpResp, http.statusCode == 206 || http.statusCode == 200 else {
            return existing
        }

        let parsedCr = HttpRangeUtils.parseContentRange(
            HttpRangeUtils.headerValue(in: http, for: "Content-Range")
        )
        var totalLength: Int64 = parsedCr?.totalLength ?? -1
        if totalLength <= 0 && http.statusCode == 200 && http.expectedContentLength > 0 {
            totalLength = http.expectedContentLength
        }
        let acceptRanges = (HttpRangeUtils.headerValue(in: http, for: "Accept-Ranges") ?? "").lowercased()
        let supportsRange = http.statusCode == 206 || acceptRanges.contains("bytes")
        let rawCt = HttpRangeUtils.headerValue(in: http, for: "Content-Type")
        let contentType = (rawCt?.isEmpty == false)
            ? String(rawCt!.split(separator: ";").first ?? "video/mp4").trimmingCharacters(in: .whitespaces)
            : (existing?.contentType ?? "video/mp4")
        let ext = HttpRangeUtils.inferExtension(url: url.absoluteString, contentType: contentType)
        let etag = HttpRangeUtils.headerValue(in: http, for: "ETag")
        let lastModified = HttpRangeUtils.headerValue(in: http, for: "Last-Modified")
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
        let chunkSize = existing?.chunkSize ?? config.segmentSizeBytes

        if let existing,
           config.validateContentIntegrity,
           existing.conflictsWith(
               newEtag: etag,
               newLastModified: lastModified,
               newTotalLength: totalLength > 0 ? totalLength : nil
           )
        {
            cancelKeyTasks(cacheKey)
            store.resetPartDir(in: cacheDir, cacheKey: cacheKey)
            let fresh = MediaCacheEntryMeta(
                schemaVersion: MediaCacheEntryMeta.currentSchemaVersion,
                url: url.absoluteString,
                totalLength: totalLength,
                chunkSize: config.segmentSizeBytes,
                chunkCount: MediaCacheEntryMeta.computeChunkCount(
                    totalLength: totalLength,
                    chunkSize: config.segmentSizeBytes
                ),
                contentType: contentType,
                ext: ext,
                etag: etag,
                lastModified: lastModified,
                supportsRange: supportsRange,
                createdAtMs: nowMs,
                updatedAtMs: nowMs
            )
            if totalLength > 0 && totalLength <= effectiveSingleCap {
                fresh.write(to: partDir)
            }
            return fresh
        }

        let meta = MediaCacheEntryMeta(
            schemaVersion: MediaCacheEntryMeta.currentSchemaVersion,
            url: url.absoluteString,
            totalLength: totalLength,
            chunkSize: chunkSize,
            chunkCount: MediaCacheEntryMeta.computeChunkCount(
                totalLength: totalLength,
                chunkSize: chunkSize
            ),
            contentType: contentType,
            ext: ext,
            etag: etag ?? existing?.etag,
            lastModified: lastModified ?? existing?.lastModified,
            supportsRange: supportsRange,
            createdAtMs: existing?.createdAtMs ?? nowMs,
            updatedAtMs: nowMs
        )
        if totalLength > 0 && totalLength <= effectiveSingleCap {
            meta.write(to: partDir)
        }
        return meta
    }

    /// 为在线播放游标 `cursorByte` 调度当前分片与前瞻并发预取窗口，并支持 Seek 抢占取消过期预取。
    ///
    /// Schedules the active playback chunk at `cursorByte` plus lookahead prefetch chunks,
    /// cancelling stale prefetches when playback seeks outside the active window.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - url: 远程媒体 URL。Remote media URL.
    ///   - headers: 可选单源 HTTP 请求头。Optional per-source HTTP headers.
    ///   - meta: Schema v2 元数据。Schema v2 metadata.
    ///   - cursorByte: 当前读取字节游标。Current read cursor in bytes.
    func schedulePlaybackWindow(
        cacheDir: URL,
        cacheKey: String,
        url: URL,
        headers: [String: String]?,
        meta: MediaCacheEntryMeta,
        cursorByte: Int64
    ) {
        guard meta.totalLength > 0, meta.chunkCount > 0 else { return }
        let config = configProvider()
        let cursorChunk = min(max(Int(cursorByte / meta.chunkSize), 0), meta.chunkCount - 1)
        let useSegmented = HttpRangeUtils.shouldUseSegmentedDownload(
            config: config,
            totalLength: meta.totalLength,
            supportsRange: meta.supportsRange
        )
        let maxThreads = useSegmented ? config.concurrentDownloadThreads : 1
        let lookahead = useSegmented ? config.prefetchAheadSegments : 0
        let windowEnd = min(meta.chunkCount - 1, cursorChunk + lookahead)

        let isTailMoovProbe = cursorChunk == meta.chunkCount - 1 && meta.chunkCount > 2
        stateLock.lock()
        let prevWindow = playbackWindows[cacheKey]
        var toCancel: [ActiveChunkTask] = []
        if let prev = prevWindow, !isTailMoovProbe {
            if cursorChunk < prev.0 || cursorChunk > prev.1 {
                if var map = activeChunks[cacheKey] {
                    for (idx, task) in map {
                        if task.isPrefetch && (idx < cursorChunk || idx > windowEnd) {
                            toCancel.append(task)
                            map.removeValue(forKey: idx)
                        }
                    }
                    activeChunks[cacheKey] = map.isEmpty ? nil : map
                }
            }
        }
        if !isTailMoovProbe {
            playbackWindows[cacheKey] = (cursorChunk, windowEnd)
        }
        stateLock.unlock()

        for task in toCancel {
            task.cancel()
        }

        _ = ensureChunkScheduled(
            cacheDir: cacheDir,
            cacheKey: cacheKey,
            url: url,
            headers: headers,
            meta: meta,
            chunkIndex: cursorChunk,
            isPrefetch: false
        )

        if cursorChunk + 1 <= windowEnd {
            for idx in (cursorChunk + 1)...windowEnd {
                stateLock.lock()
                let activeCount = activeChunks[cacheKey]?.count ?? 0
                stateLock.unlock()
                if activeCount >= maxThreads { break }
                _ = ensureChunkScheduled(
                    cacheDir: cacheDir,
                    cacheKey: cacheKey,
                    url: url,
                    headers: headers,
                    meta: meta,
                    chunkIndex: idx,
                    isPrefetch: true
                )
            }
        }
    }

    /// 阻塞等待分片 `chunkIndex` 中出现超过 `localOffset` 的可读字节（支持实时尾部读取）。
    ///
    /// Blocks until chunk `chunkIndex` has readable bytes past `localOffset`.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - url: 远程媒体 URL。Remote media URL.
    ///   - headers: 可选单源 HTTP 请求头。Optional per-source HTTP headers.
    ///   - meta: Schema v2 元数据。Schema v2 metadata.
    ///   - chunkIndex: 目标分片索引。Target chunk index.
    ///   - localOffset: 分片内待读取起始偏移。Local offset inside the chunk.
    ///   - isCancelled: 外部取消检查闭包。External cancellation predicate.
    /// - Returns: `(fileURL, availableBytes)` 元组；失败或取消返回 `nil`。Tuple or `nil`.
    func waitForChunkData(
        cacheDir: URL,
        cacheKey: String,
        url: URL,
        headers: [String: String]?,
        meta: MediaCacheEntryMeta,
        chunkIndex: Int,
        localOffset: Int64,
        isCancelled: () -> Bool
    ) -> (URL, Int64)? {
        let partDir = store.partDir(in: cacheDir, cacheKey: cacheKey)
        let expectedLen = meta.expectedChunkLength(chunkIndex)
        guard expectedLen > 0, localOffset < expectedLen else { return nil }
        let fm = FileManager.default

        while !isCancelled() {
            let complete = store.chunkFile(in: partDir, chunkIndex: chunkIndex)
            if let attrs = try? fm.attributesOfItem(atPath: complete.path),
               let len = (attrs[.size] as? NSNumber)?.int64Value,
               len == expectedLen
            {
                return (complete, expectedLen)
            }

            let part = store.chunkPartFile(in: partDir, chunkIndex: chunkIndex)
            if let attrs = try? fm.attributesOfItem(atPath: part.path),
               let rawLen = (attrs[.size] as? NSNumber)?.int64Value
            {
                let avail = min(rawLen, expectedLen)
                if avail > localOffset {
                    return (part, avail)
                }
            }

            stateLock.lock()
            let existing = activeChunks[cacheKey]?[chunkIndex]
            stateLock.unlock()

            let task = existing ?? ensureChunkScheduled(
                cacheDir: cacheDir,
                cacheKey: cacheKey,
                url: url,
                headers: headers,
                meta: meta,
                chunkIndex: chunkIndex,
                isPrefetch: false
            )
            guard let task else {
                if let attrs = try? fm.attributesOfItem(atPath: complete.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value,
                   len > localOffset
                {
                    return (complete, len)
                }
                return nil
            }

            task.condition.lock()
            let done = task.isDone
            task.condition.unlock()
            if done {
                if let attrs = try? fm.attributesOfItem(atPath: complete.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value,
                   len > localOffset
                {
                    return (complete, len)
                }
                if let attrs = try? fm.attributesOfItem(atPath: part.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value,
                   len > localOffset
                {
                    return (part, min(len, expectedLen))
                }
                return nil
            }

            task.waitForUpdate(timeoutSeconds: 1.0)
        }
        return nil
    }

    private func ensureChunkScheduled(
        cacheDir: URL,
        cacheKey: String,
        url: URL,
        headers: [String: String]?,
        meta: MediaCacheEntryMeta,
        chunkIndex: Int,
        isPrefetch: Bool
    ) -> ActiveChunkTask? {
        let expectedLen = meta.expectedChunkLength(chunkIndex)
        guard expectedLen > 0 else { return nil }

        stateLock.lock()
        if let existing = activeChunks[cacheKey]?[chunkIndex] {
            stateLock.unlock()
            return existing
        }
        let task = ActiveChunkTask(
            cacheKey: cacheKey,
            chunkIndex: chunkIndex,
            expectedLength: expectedLen,
            isPrefetch: isPrefetch
        )
        var map = activeChunks[cacheKey] ?? [:]
        map[chunkIndex] = task
        activeChunks[cacheKey] = map
        stateLock.unlock()

        workerQueue.async { [weak self] in
            guard let self else { return }
            _ = self.runChunkWorker(
                task: task,
                cacheDir: cacheDir,
                url: url,
                headers: headers,
                meta: meta,
                maxBytesToWrite: nil,
                onBytesWritten: nil
            )
            self.stateLock.lock()
            if var map = self.activeChunks[cacheKey], map[chunkIndex] === task {
                map.removeValue(forKey: chunkIndex)
                self.activeChunks[cacheKey] = map.isEmpty ? nil : map
            }
            self.stateLock.unlock()

            task.condition.lock()
            task.isDone = true
            task.condition.broadcast()
            task.condition.unlock()

            if !task.isCancelled && !task.isFailed && !self.hasActiveWriter(cacheKey) {
                if self.store.tryPromoteIfComplete(
                    in: cacheDir,
                    cacheKey: cacheKey,
                    hasActiveWriter: self.hasActiveWriter
                ) {
                    self.eviction.evictIfNeeded(
                        in: cacheDir,
                        config: self.configProvider(),
                        hasActiveWriter: self.hasActiveWriter
                    )
                }
            }
        }
        return task
    }

    @discardableResult
    private func runChunkWorker(
        task: ActiveChunkTask,
        cacheDir: URL,
        url: URL,
        headers: [String: String]?,
        meta: MediaCacheEntryMeta,
        maxBytesToWrite: Int64?,
        onBytesWritten: ((Int) -> Void)?
    ) -> Bool {
        let config = configProvider()
        let partDir = store.partDir(in: cacheDir, cacheKey: task.cacheKey)
        try? FileManager.default.createDirectory(at: partDir, withIntermediateDirectories: true)

        if store.isChunkComplete(in: partDir, chunkIndex: task.chunkIndex, meta: meta) {
            task.writtenBytes = task.expectedLength
            return true
        }

        let chunkStart = meta.chunkStartOffset(task.chunkIndex)
        let effectiveTargetLen = maxBytesToWrite != nil
            ? min(task.expectedLength, maxBytesToWrite!)
            : task.expectedLength
        var attempt = 0

        while !task.isCancelled {
            let partFile = store.chunkPartFile(in: partDir, chunkIndex: task.chunkIndex)
            let resumeOffset: Int64 = {
                if let attrs = try? FileManager.default.attributesOfItem(atPath: partFile.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value
                {
                    return max(0, len)
                }
                return 0
            }()

            if resumeOffset >= effectiveTargetLen {
                task.writtenBytes = resumeOffset
                if effectiveTargetLen == task.expectedLength {
                    return store.finalizeChunk(
                        in: partDir,
                        chunkIndex: task.chunkIndex,
                        expectedLength: task.expectedLength
                    )
                }
                return true
            }

            let rangeStart = chunkStart + resumeOffset
            let rangeEndInc = chunkStart + effectiveTargetLen - 1
            let request = HttpRangeUtils.buildRequest(
                url: url,
                defaultHeaders: config.defaultHeaders,
                sourceHeaders: headers,
                rangeHeader: "bytes=\(rangeStart)-\(rangeEndInc)",
                timeoutSeconds: TimeInterval(config.connectTimeoutMs) / 1000.0
            )

            let stream = StreamingChunkDownload(
                partFileURL: partFile,
                expectedStartOffset: rangeStart,
                targetLength: effectiveTargetLen,
                initialResumeOffset: resumeOffset,
                validateIntegrity: config.validateContentIntegrity,
                meta: meta
            ) { written, delta in
                task.condition.lock()
                task.writtenBytes = written
                task.condition.broadcast()
                task.condition.unlock()
                onBytesWritten?(delta)
            }

            task.condition.lock()
            if task.isCancelled {
                task.condition.unlock()
                return false
            }
            task.currentStream = stream
            task.condition.unlock()

            let res = stream.execute(
                request: request,
                readTimeoutSeconds: TimeInterval(config.readTimeoutMs) / 1000.0
            )

            task.condition.lock()
            if task.currentStream === stream {
                task.currentStream = nil
            }
            task.writtenBytes = res.writtenBytes
            task.condition.broadcast()
            task.condition.unlock()

            if task.isCancelled || res.cancelled { return false }

            if res.integrityMismatch {
                task.integrityMismatch = true
                task.isFailed = true
                return false
            }

            if res.writtenBytes >= effectiveTargetLen {
                if effectiveTargetLen == task.expectedLength {
                    return store.finalizeChunk(
                        in: partDir,
                        chunkIndex: task.chunkIndex,
                        expectedLength: task.expectedLength
                    )
                }
                return true
            }

            // Bug #5 fix: bounded retry on 0-byte / early EOF / transient HTTP errors.
            if res.advancedBytes > 0 {
                continue
            }

            let retryable = HttpRangeUtils.isRetryableStatusCode(res.statusCode)
                || (res.error != nil && HttpRangeUtils.isRetryableError(res.error!))
                || (res.statusCode == 206 || res.statusCode == 200)
            if retryable && attempt < config.maxRetryCount {
                attempt += 1
                let delay = HttpRangeUtils.computeBackoffSeconds(
                    baseDelayMs: config.retryBaseDelayMs,
                    attempt: attempt
                )
                if delay > 0 {
                    Thread.sleep(forTimeInterval: delay)
                }
                continue
            }

            task.isFailed = true
            task.error = res.error ?? NSError(
                domain: "MediaCache",
                code: res.statusCode != 0 ? res.statusCode : -1,
                userInfo: [NSLocalizedDescriptionKey: "Failed to download chunk \(task.chunkIndex)"]
            )
            return false
        }
        return false
    }

    /// 将后台预加载任务加入全局并发队列（遵循 `maxConcurrentPrecacheTasks` 并实时推送进度）。
    ///
    /// Enqueues a background precache job honoring `maxConcurrentPrecacheTasks`.
    ///
    /// - Parameters:
    ///   - url: 目标网络媒体 URL。Target network media URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - headers: 可选自定义 HTTP 请求头。Optional custom HTTP headers.
    ///   - preloadBytes: 可选预加载字节数上限。Optional byte cap.
    ///   - maxSingleFileBytesOverride: 可选单文件上限覆盖值。Optional single-file cap override.
    ///   - maxCacheBytesOverride: 可选总容量上限覆盖值。Optional total cache cap override.
    ///   - onDone: 完成或取消回调。Completion callback.
    func enqueuePrecache(
        url: URL,
        cacheKey: String,
        cacheDir: URL,
        headers: [String: String]?,
        preloadBytes: Int64?,
        maxSingleFileBytesOverride: Int64?,
        maxCacheBytesOverride: Int64?,
        onDone: @escaping () -> Void
    ) {
        let config = configProvider()
        if let complete = store.findCompleteFile(
            in: cacheDir,
            cacheKey: cacheKey,
            maxCacheAgeMs: config.maxCacheAgeMs
        ) {
            let size = CacheEvictionManager.computeSize(of: complete)
            emitProgress(
                CacheProgressData(
                    url: url.absoluteString,
                    cacheKey: cacheKey,
                    state: .complete,
                    cachedBytes: size,
                    totalBytes: size,
                    completedSegments: 1,
                    totalSegments: 1,
                    activeThreads: 0,
                    bytesPerSecond: 0,
                    errorMessage: nil
                )
            )
            onDone()
            return
        }

        stateLock.lock()
        let alreadyExists = activePrecaches[cacheKey] != nil
            || pendingPrecaches.contains(where: { $0.cacheKey == cacheKey })
        if alreadyExists {
            stateLock.unlock()
            onDone()
            return
        }
        let job = PrecacheJob(
            url: url,
            cacheKey: cacheKey,
            cacheDir: cacheDir,
            headers: headers,
            preloadBytes: preloadBytes,
            maxSingleFileBytesOverride: maxSingleFileBytesOverride,
            maxCacheBytesOverride: maxCacheBytesOverride,
            onDone: onDone
        )
        pendingPrecaches.append(job)
        stateLock.unlock()

        pumpPrecacheQueue()
    }

    private func pumpPrecacheQueue() {
        let maxConcurrent = configProvider().maxConcurrentPrecacheTasks
        var toStart: [PrecacheJob] = []

        stateLock.lock()
        while activePrecaches.count < maxConcurrent && !pendingPrecaches.isEmpty {
            let job = pendingPrecaches.removeFirst()
            if job.isCancelled {
                workerQueue.async { job.onDone() }
                continue
            }
            activePrecaches[job.cacheKey] = job
            toStart.append(job)
        }
        stateLock.unlock()

        for job in toStart {
            workerQueue.async { [weak self] in
                guard let self else {
                    job.onDone()
                    return
                }
                self.executePrecacheJob(job)
                self.stateLock.lock()
                if self.activePrecaches[job.cacheKey] === job {
                    self.activePrecaches.removeValue(forKey: job.cacheKey)
                }
                self.stateLock.unlock()
                job.onDone()
                self.pumpPrecacheQueue()
            }
        }
    }

    private func executePrecacheJob(_ job: PrecacheJob) {
        let baseConfig = configProvider()
        let effectiveSingleCap = (job.maxSingleFileBytesOverride ?? 0) > 0
            ? job.maxSingleFileBytesOverride!
            : baseConfig.maxSingleFileBytes
        let effectiveMaxCache = (job.maxCacheBytesOverride ?? 0) > 0
            ? job.maxCacheBytesOverride!
            : baseConfig.maxCacheBytes
        let effectiveConfig = CacheConfig(
            enabled: true,
            maxCacheBytes: effectiveMaxCache,
            maxSingleFileBytes: effectiveSingleCap,
            cacheDir: job.cacheDir.path,
            enableSegmentedDownload: baseConfig.enableSegmentedDownload,
            concurrentDownloadThreads: baseConfig.concurrentDownloadThreads,
            segmentSizeBytes: baseConfig.segmentSizeBytes,
            minSegmentedFileSizeBytes: baseConfig.minSegmentedFileSizeBytes,
            prefetchAheadSegments: baseConfig.prefetchAheadSegments,
            connectTimeoutMs: baseConfig.connectTimeoutMs,
            readTimeoutMs: baseConfig.readTimeoutMs,
            maxRetryCount: baseConfig.maxRetryCount,
            retryBaseDelayMs: baseConfig.retryBaseDelayMs,
            maxConcurrentPrecacheTasks: baseConfig.maxConcurrentPrecacheTasks,
            defaultHeaders: baseConfig.defaultHeaders,
            maxCacheAgeMs: baseConfig.maxCacheAgeMs,
            validateContentIntegrity: baseConfig.validateContentIntegrity
        )

        var integrityRetries = 0
        while !job.isCancelled && integrityRetries <= 1 {
            guard let meta = probeMetadata(
                cacheDir: job.cacheDir,
                cacheKey: job.cacheKey,
                url: job.url,
                headers: job.headers,
                maxSingleFileBytesOverride: effectiveSingleCap
            ) else {
                emitProgress(
                    CacheProgressData(
                        url: job.url.absoluteString,
                        cacheKey: job.cacheKey,
                        state: .notCached,
                        cachedBytes: 0,
                        totalBytes: nil,
                        completedSegments: 0,
                        totalSegments: nil,
                        activeThreads: 0,
                        bytesPerSecond: 0,
                        errorMessage: "Failed to probe upstream metadata"
                    )
                )
                return
            }

            if job.isCancelled || meta.totalLength <= 0 || meta.totalLength > effectiveSingleCap {
                return
            }

            let effectiveEnd = (job.preloadBytes != nil && job.preloadBytes! > 0)
                ? min(job.preloadBytes!, meta.totalLength)
                : meta.totalLength
            let partDir = store.ensureV2PartDir(in: job.cacheDir, cacheKey: job.cacheKey)
            let targetChunkCount = MediaCacheEntryMeta.computeChunkCount(
                totalLength: effectiveEnd,
                chunkSize: meta.chunkSize
            )
            let useSegmented = HttpRangeUtils.shouldUseSegmentedDownload(
                config: effectiveConfig,
                totalLength: meta.totalLength,
                supportsRange: meta.supportsRange,
                effectiveSpanBytes: effectiveEnd
            ) && targetChunkCount > 1

            let maxThreads = useSegmented ? effectiveConfig.concurrentDownloadThreads : 1
            var missingChunks: [Int] = []
            let progressLock = NSLock()
            var cachedBytes: Int64 = 0
            var completedSegments: Int64 = 0

            for i in 0..<targetChunkCount {
                let expected = meta.expectedChunkLength(i)
                let limit = (i == targetChunkCount - 1 && effectiveEnd < meta.chunkEndExclusive(i))
                    ? (effectiveEnd - meta.chunkStartOffset(i))
                    : expected
                if store.isChunkComplete(in: partDir, chunkIndex: i, meta: meta) {
                    completedSegments += 1
                    cachedBytes += expected
                } else {
                    let existing = store.existingChunkBytes(in: partDir, chunkIndex: i, meta: meta)
                    cachedBytes += min(existing, limit)
                    if existing < limit {
                        missingChunks.append(i)
                    }
                }
            }

            let startedAt = Date()
            var downloadedSinceStart: Int64 = 0
            var lastEmitTime: Date = .distantPast

            func maybeEmit(state: NativeCacheState, force: Bool = false, errorMsg: String? = nil) {
                progressLock.lock()
                let now = Date()
                if !force && now.timeIntervalSince(lastEmitTime) < 0.15 {
                    progressLock.unlock()
                    return
                }
                lastEmitTime = now
                let curCached = min(cachedBytes, meta.totalLength)
                let curSegs = completedSegments
                let elapsed = max(0.05, now.timeIntervalSince(startedAt))
                let speed = state == .downloading ? Double(downloadedSinceStart) / elapsed : 0.0
                progressLock.unlock()

                emitProgress(
                    CacheProgressData(
                        url: job.url.absoluteString,
                        cacheKey: job.cacheKey,
                        state: state,
                        cachedBytes: curCached,
                        totalBytes: meta.totalLength,
                        completedSegments: curSegs,
                        totalSegments: Int64(meta.chunkCount),
                        activeThreads: Int64(job.activeWorkers),
                        bytesPerSecond: speed,
                        errorMessage: errorMsg
                    )
                )
            }

            maybeEmit(state: .downloading, force: true)

            let cursorLock = NSLock()
            var cursor = 0
            var integrityMismatch = false
            var failureMessage: String?

            let workerCount = min(maxThreads, max(1, missingChunks.count))
            let group = DispatchGroup()

            for _ in 0..<workerCount {
                group.enter()
                workerQueue.async {
                    defer { group.leave() }
                    while !job.isCancelled {
                        cursorLock.lock()
                        if integrityMismatch || cursor >= missingChunks.count {
                            cursorLock.unlock()
                            break
                        }
                        let chunkIdx = missingChunks[cursor]
                        cursor += 1
                        cursorLock.unlock()

                        let expected = meta.expectedChunkLength(chunkIdx)
                        let limit = (chunkIdx == targetChunkCount - 1 && effectiveEnd < meta.chunkEndExclusive(chunkIdx))
                            ? (effectiveEnd - meta.chunkStartOffset(chunkIdx))
                            : expected

                        self.stateLock.lock()
                        if let existingTask = self.activeChunks[job.cacheKey]?[chunkIdx] {
                            self.stateLock.unlock()
                            while !existingTask.isDone && !job.isCancelled {
                                existingTask.waitForUpdate(timeoutSeconds: 0.5)
                            }
                            if self.store.isChunkComplete(in: partDir, chunkIndex: chunkIdx, meta: meta) {
                                progressLock.lock()
                                completedSegments += 1
                                progressLock.unlock()
                            }
                            continue
                        }
                        let task = ActiveChunkTask(
                            cacheKey: job.cacheKey,
                            chunkIndex: chunkIdx,
                            expectedLength: expected,
                            isPrefetch: true
                        )
                        var map = self.activeChunks[job.cacheKey] ?? [:]
                        map[chunkIdx] = task
                        self.activeChunks[job.cacheKey] = map
                        self.stateLock.unlock()

                        job.incrementWorkers()
                        let ok = self.runChunkWorker(
                            task: task,
                            cacheDir: job.cacheDir,
                            url: job.url,
                            headers: job.headers,
                            meta: meta,
                            maxBytesToWrite: limit < expected ? limit : nil
                        ) { delta in
                            progressLock.lock()
                            cachedBytes += Int64(delta)
                            downloadedSinceStart += Int64(delta)
                            progressLock.unlock()
                            maybeEmit(state: .downloading)
                        }
                        job.decrementWorkers()

                        self.stateLock.lock()
                        if var m = self.activeChunks[job.cacheKey], m[chunkIdx] === task {
                            m.removeValue(forKey: chunkIdx)
                            self.activeChunks[job.cacheKey] = m.isEmpty ? nil : m
                        }
                        self.stateLock.unlock()

                        task.condition.lock()
                        task.isDone = true
                        task.condition.broadcast()
                        task.condition.unlock()

                        if ok {
                            if limit == expected {
                                progressLock.lock()
                                completedSegments += 1
                                progressLock.unlock()
                            }
                            maybeEmit(state: .downloading, force: true)
                        } else if task.integrityMismatch {
                            cursorLock.lock()
                            integrityMismatch = true
                            cursorLock.unlock()
                        } else if !job.isCancelled, let err = task.error {
                            cursorLock.lock()
                            if failureMessage == nil { failureMessage = err.localizedDescription }
                            cursorLock.unlock()
                        }
                    }
                }
            }

            group.wait()

            if integrityMismatch && !job.isCancelled {
                integrityRetries += 1
                cancelKeyTasks(job.cacheKey)
                store.resetPartDir(in: job.cacheDir, cacheKey: job.cacheKey)
                continue
            }

            if job.isCancelled {
                progressLock.lock()
                let hasData = cachedBytes > 0
                progressLock.unlock()
                maybeEmit(state: hasData ? .partial : .notCached, force: true)
                return
            }

            var promoted = false
            if effectiveEnd >= meta.totalLength && failureMessage == nil {
                promoted = store.tryPromoteIfComplete(
                    in: job.cacheDir,
                    cacheKey: job.cacheKey,
                    hasActiveWriter: hasActiveChunkWriter
                )
            }
            eviction.evictIfNeeded(
                in: job.cacheDir,
                config: effectiveConfig,
                hasActiveWriter: hasActiveChunkWriter
            )
            progressLock.lock()
            let hasData = cachedBytes > 0
            progressLock.unlock()
            let finalState: NativeCacheState = promoted ? .complete : (hasData ? .partial : .notCached)
            maybeEmit(state: finalState, force: true, errorMsg: failureMessage)
            return
        }
    }

    /// 取消指定 `cacheKey` 对应的全部活跃分片下载与预加载任务。
    ///
    /// Cancels all active chunk workers and pending/active precache jobs for `cacheKey`.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func cancelKeyTasks(_ cacheKey: String) {
        stateLock.lock()
        playbackWindows.removeValue(forKey: cacheKey)
        let tasks = activeChunks.removeValue(forKey: cacheKey)?.values.map { $0 } ?? []
        let activeJob = activePrecaches[cacheKey]
        var removedPending: [PrecacheJob] = []
        pendingPrecaches.removeAll { job in
            if job.cacheKey == cacheKey {
                removedPending.append(job)
                return true
            }
            return false
        }
        stateLock.unlock()

        for t in tasks { t.cancel() }
        activeJob?.cancel()
        for job in removedPending {
            job.cancel()
            job.onDone()
        }
    }

    /// 取消全部活跃与排队中的后台预加载任务。
    ///
    /// Cancels all active and queued background precache jobs.
    func cancelAllPrecaches() {
        stateLock.lock()
        let pending = pendingPrecaches
        pendingPrecaches.removeAll()
        let actives = Array(activePrecaches.values)
        var tasksToCancel: [ActiveChunkTask] = []
        for job in actives {
            if let map = activeChunks.removeValue(forKey: job.cacheKey) {
                tasksToCancel.append(contentsOf: map.values)
            }
        }
        stateLock.unlock()

        for job in pending {
            job.cancel()
            job.onDone()
        }
        for job in actives { job.cancel() }
        for t in tasksToCancel { t.cancel() }
    }

    private func emitProgress(_ data: CacheProgressData) {
        onProgress?(data)
    }
}
