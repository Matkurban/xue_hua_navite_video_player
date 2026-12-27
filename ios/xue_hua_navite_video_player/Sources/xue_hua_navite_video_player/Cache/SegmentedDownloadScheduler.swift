import Foundation

/// 专用元数据探测代理（仅读取 HTTP 响应头后立即取消响应体，彻底避免 `200 OK` 时拉取整部视频进内存导致 OOM）。
///
/// Dedicated `URLSessionDataDelegate` for `probeMetadata` that cancels the response body
/// immediately inside `didReceive response` so `200 OK` servers never buffer full bodies in RAM.
private final class MetadataProbeDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var response: HTTPURLResponse?
    private var completed = false

    /// 发起元数据探测并在收到响应头后同步返回 `HTTPURLResponse`。
    ///
    /// Executes the probe `request` and synchronously returns its `HTTPURLResponse` once headers arrive.
    ///
    /// - Parameters:
    ///   - request: 探测用 `URLRequest`。Probe `URLRequest`.
    ///   - connectTimeoutSeconds: 连接超时（秒）。Connect timeout in seconds.
    ///   - readTimeoutSeconds: 等待响应头超时（秒）。Header read timeout in seconds.
    /// - Returns: 捕获的 `HTTPURLResponse` 或 `nil`。Captured `HTTPURLResponse` or `nil`.
    func probe(
        request: URLRequest,
        connectTimeoutSeconds: TimeInterval,
        readTimeoutSeconds: TimeInterval
    ) -> HTTPURLResponse? {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = connectTimeoutSeconds
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
        let task = session.dataTask(with: request)
        task.resume()
        _ = semaphore.wait(timeout: .now() + readTimeoutSeconds + 2.0)
        session.invalidateAndCancel()
        lock.lock()
        defer { lock.unlock() }
        return response
    }

    /// 收到响应头后保存 `HTTPURLResponse` 并立即取消响应体传输。
    ///
    /// Captures the `HTTPURLResponse` and immediately cancels the response body.
    func urlSession(
        _: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        self.response = response as? HTTPURLResponse
        let shouldSignal = !completed
        completed = true
        lock.unlock()
        completionHandler(.cancel)
        if shouldSignal {
            semaphore.signal()
        }
    }

    /// 探测失败或被取消时唤醒等待线程。
    ///
    /// Signals the semaphore when the probe task completes or fails.
    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError _: Error?) {
        lock.lock()
        let shouldSignal = !completed
        completed = true
        lock.unlock()
        if shouldSignal {
            semaphore.signal()
        }
    }
}

/// 单分片流式 `URLSessionDataDelegate` 下载会话（零内存缓冲 OOM 风险，实时落盘至 `<i>.chk.part`）。
///
/// Streaming `URLSessionDataDelegate` single-chunk downloader writing directly to
/// `<i>.chk.part` with bounded memory usage (Bug #2 fix: eliminates full-video RAM buffering).
private final class StreamingChunkDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// 目标分片临时文件 URL（`<i>.chk.part`）。Target partial chunk file URL.
    let partFileURL: URL
    /// 期望的全局起始字节偏移。Expected global starting byte offset.
    let expectedStartOffset: Int64
    /// 本次期望写入的目标长度（字节）。Target chunk length in bytes.
    let targetLength: Int64
    /// 断点续传起始偏移（字节）。Initial intra-chunk resume offset in bytes.
    let initialResumeOffset: Int64
    /// 是否校验 `ETag` / `Last-Modified` / `Content-Length` 一致性。Whether to validate content integrity.
    let validateIntegrity: Bool
    /// 关联的 Schema v2 元数据。Associated Schema v2 metadata.
    let meta: MediaCacheEntryMeta
    /// 每次写入推进后的回调闭包 `(writtenBytes, deltaBytes)`。Progress callback `(writtenBytes, deltaBytes)`.
    let onFlush: (Int64, Int) -> Void

    private let semaphore = DispatchSemaphore(value: 0)
    private let stateLock = NSLock()
    private var fileHandle: FileHandle?
    private var writtenBytes: Int64
    private var advancedBytes: Int64 = 0
    private var bytesSinceNotify: Int = 0
    private var skipLeadingBytes: Int64 = 0
    private var statusCode: Int = 0
    private var integrityMismatch = false
    private var terminalError: Error?
    private var cancelled = false
    private var didSignal = false
    private weak var activeTask: URLSessionDataTask?
    private var session: URLSession?

    /// 创建单分片流式下载会话实例。
    ///
    /// Creates a `StreamingChunkDownload` instance.
    ///
    /// - Parameters:
    ///   - partFileURL: 目标 `.chk.part` 文件 URL。Target `.chk.part` file URL.
    ///   - expectedStartOffset: 期望全局起始字节偏移。Expected global start offset.
    ///   - targetLength: 目标分片字节长度。Target chunk length.
    ///   - initialResumeOffset: 片内断点续传偏移。Initial resume offset.
    ///   - validateIntegrity: 是否校验上游版本一致性。Whether to validate integrity headers.
    ///   - meta: Schema v2 元数据。Schema v2 metadata.
    ///   - onFlush: 字节写入通知回调。Byte-progress callback.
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

    /// 单分片流式下载执行结果结构体。
    ///
    /// Outcome summary returned by `StreamingChunkDownload.execute`.
    struct Result {
        /// HTTP 响应状态码（网络异常未收到响应时为 `0`）。HTTP status code (`0` if none).
        let statusCode: Int
        /// 结束时分片已累计写入的总字节数。Total bytes written to the chunk file.
        let writtenBytes: Int64
        /// 本次尝试新推进的字节数。Net bytes advanced during this attempt.
        let advancedBytes: Int64
        /// 是否检测到上游 `ETag` / `Last-Modified` / 总长度变更冲突。Whether integrity mismatch occurred.
        let integrityMismatch: Bool
        /// 是否因外部主动取消而结束。Whether cancelled externally.
        let error: Error?
        /// 取消标志。Cancellation flag.
        let cancelled: Bool
    }

    /// 同步阻塞执行当前分片 HTTP 流式下载并返回 `Result`。
    ///
    /// Executes the chunk download synchronously and returns a `Result`.
    ///
    /// - Parameters:
    ///   - request: 已构建的 `URLRequest`。Configured `URLRequest`.
    ///   - readTimeoutSeconds: Socket 读取超时（秒）。Read timeout in seconds.
    /// - Returns: 下载结果 `Result`。Download `Result`.
    func execute(request: URLRequest, readTimeoutSeconds: TimeInterval) -> Result {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = readTimeoutSeconds
        cfg.timeoutIntervalForResource = max(60.0, readTimeoutSeconds * 4.0)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            urlSession.invalidateAndCancel()
            return Result(
                statusCode: 0,
                writtenBytes: writtenBytes,
                advancedBytes: 0,
                integrityMismatch: false,
                error: nil,
                cancelled: true
            )
        }
        session = urlSession
        let task = urlSession.dataTask(with: request)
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
            error: terminalError,
            cancelled: cancelled
        )
    }

    private func signalOnce() {
        stateLock.lock()
        let shouldSignal = !didSignal
        didSignal = true
        stateLock.unlock()
        if shouldSignal {
            semaphore.signal()
        }
    }

    /// 立即取消正在进行的分片下载、断开底层 `URLSession` 并唤醒等待信号量。
    ///
    /// Cancels the active chunk download, invalidates its `URLSession`, closes the file handle, and signals once.
    func cancel() {
        stateLock.lock()
        cancelled = true
        let task = activeTask
        let sess = session
        stateLock.unlock()
        task?.cancel()
        sess?.invalidateAndCancel()
        closeHandle()
        signalOnce()
    }

    private func closeHandle() {
        stateLock.lock()
        let handle = fileHandle
        fileHandle = nil
        stateLock.unlock()
        handle?.compatSynchronize()
        handle?.compatClose()
    }

    /// 收到 HTTP 响应头后校验状态码、完整性头与 `Content-Range` 偏移并打开写入句柄。
    ///
    /// Validates HTTP status, integrity headers, and `Content-Range` before opening the file handle.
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

    /// 收到网络数据块后直接顺序写入磁盘（不调用每 64 KiB `fsync`，依赖内核页缓存实时可见）。
    ///
    /// Writes received network bytes directly to disk without per-64KiB `fsync` stalls.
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
            bytesSinceNotify += slice.count
            let currentWritten = writtenBytes
            let shouldNotify = bytesSinceNotify >= 64 * 1024 || currentWritten >= targetLength
            let reachedTarget = currentWritten >= targetLength
            if shouldNotify {
                bytesSinceNotify = 0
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

    /// 传输完成回调：同步落盘并关闭文件句柄，唤醒等待线程。
    ///
    /// Finalizes and closes the file handle and signals completion.
    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stateLock.lock()
        if let err = error, !cancelled && writtenBytes < targetLength {
            terminalError = terminalError ?? err
        }
        stateLock.unlock()
        closeHandle()
        signalOnce()
    }
}

/// 单连接流式预加载下载器（用于不支持 `Range` 或总长度未知的媒体，避免 `O(N^2)` 重复下载与 OOM）。
///
/// Single-connection streaming precache downloader for non-Range or unknown-length media.
private final class SingleConnectionPrecacheDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let targetFileURL: URL
    private let maxSingleFileBytes: Int64
    private let preloadBytes: Int64?
    private let onBytes: (Int64) -> Void

    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var fileHandle: FileHandle?
    private var writtenBytes: Int64 = 0
    private var statusCode: Int = 0
    private var exceededLimit = false
    private var cancelled = false
    private var didSignal = false
    private var terminalError: Error?
    private weak var activeTask: URLSessionDataTask?
    private var session: URLSession?

    /// 创建单连接流式预加载下载器。
    ///
    /// Creates a `SingleConnectionPrecacheDownload`.
    ///
    /// - Parameters:
    ///   - targetFileURL: 目标写入文件 URL。Target file URL.
    ///   - maxSingleFileBytes: 单文件最大字节上限。Maximum single-file size in bytes.
    ///   - preloadBytes: 可选预加载上限字节数。Optional preload byte limit.
    ///   - onBytes: 写入进度回调。Progress callback receiving cumulative bytes written.
    init(
        targetFileURL: URL,
        maxSingleFileBytes: Int64,
        preloadBytes: Int64?,
        onBytes: @escaping (Int64) -> Void
    ) {
        self.targetFileURL = targetFileURL
        self.maxSingleFileBytes = maxSingleFileBytes
        self.preloadBytes = preloadBytes
        self.onBytes = onBytes
        super.init()
    }

    /// 单连接下载结果结构体。
    ///
    /// Outcome summary for `SingleConnectionPrecacheDownload.execute`.
    struct Result {
        /// HTTP 状态码。HTTP status code.
        let statusCode: Int
        /// 已写入总字节数。Total bytes written.
        let writtenBytes: Int64
        /// 是否因超过 `maxSingleFileBytes` 中止。Whether aborted due to single-file size limit.
        let exceededLimit: Bool
        /// 是否被外部取消。Whether cancelled externally.
        let cancelled: Bool
        /// 终端错误（如有）。Terminal error if any.
        let error: Error?
    }

    /// 同步执行单连接流式预加载下载。
    ///
    /// Executes the single-connection download synchronously and returns `Result`.
    ///
    /// - Parameters:
    ///   - request: 已构建的 `URLRequest`。Configured `URLRequest`.
    ///   - readTimeoutSeconds: 读取超时（秒）。Read timeout in seconds.
    /// - Returns: 下载结果 `Result`。Download `Result`.
    func execute(request: URLRequest, readTimeoutSeconds: TimeInterval) -> Result {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = readTimeoutSeconds
        cfg.timeoutIntervalForResource = max(120.0, readTimeoutSeconds * 6.0)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 1
        let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)

        lock.lock()
        if cancelled {
            lock.unlock()
            urlSession.invalidateAndCancel()
            return Result(statusCode: 0, writtenBytes: 0, exceededLimit: false, cancelled: true, error: nil)
        }
        session = urlSession
        let task = urlSession.dataTask(with: request)
        activeTask = task
        lock.unlock()

        task.resume()
        semaphore.wait()
        urlSession.invalidateAndCancel()
        closeHandle()

        lock.lock()
        defer { lock.unlock() }
        return Result(
            statusCode: statusCode,
            writtenBytes: writtenBytes,
            exceededLimit: exceededLimit,
            cancelled: cancelled,
            error: terminalError
        )
    }

    private func signalOnce() {
        lock.lock()
        let shouldSignal = !didSignal
        didSignal = true
        lock.unlock()
        if shouldSignal {
            semaphore.signal()
        }
    }

    /// 取消当前单连接下载并唤醒等待信号量。
    ///
    /// Cancels the active single-connection download, closes the file handle, and signals once.
    func cancel() {
        lock.lock()
        cancelled = true
        let task = activeTask
        let sess = session
        lock.unlock()
        task?.cancel()
        sess?.invalidateAndCancel()
        closeHandle()
        signalOnce()
    }

    private func closeHandle() {
        lock.lock()
        let h = fileHandle
        fileHandle = nil
        lock.unlock()
        h?.compatSynchronize()
        h?.compatClose()
    }

    /// 收到响应头后校验状态码与声明长度并创建写入文件。
    ///
    /// Validates HTTP status and declared length before opening the output file.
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
        lock.lock()
        statusCode = http.statusCode
        let isCancelled = cancelled
        lock.unlock()
        if isCancelled || (http.statusCode != 200 && http.statusCode != 206) {
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > maxSingleFileBytes {
            lock.lock()
            exceededLimit = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        let fm = FileManager.default
        fm.createFile(atPath: targetFileURL.path, contents: nil, attributes: nil)
        do {
            let handle = try FileHandle(forWritingTo: targetFileURL)
            lock.lock()
            fileHandle = handle
            lock.unlock()
            completionHandler(.allow)
        } catch {
            lock.lock()
            terminalError = error
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    /// 流式接收数据块并动态执行 `maxSingleFileBytes` 与 `preloadBytes` 上限保护。
    ///
    /// Streams incoming bytes to disk while enforcing `maxSingleFileBytes` and `preloadBytes`.
    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        guard !cancelled, let handle = fileHandle else {
            lock.unlock()
            dataTask.cancel()
            return
        }
        if writtenBytes + Int64(data.count) > maxSingleFileBytes {
            exceededLimit = true
            lock.unlock()
            dataTask.cancel()
            return
        }
        var slice = data
        let cap = (preloadBytes != nil && preloadBytes! > 0)
            ? min(preloadBytes!, maxSingleFileBytes)
            : maxSingleFileBytes
        let remaining = cap - writtenBytes
        if remaining <= 0 {
            lock.unlock()
            dataTask.cancel()
            return
        }
        if Int64(slice.count) > remaining {
            slice = slice.subdata(in: 0..<Int(remaining))
        }
        do {
            try handle.compatWrite(slice)
            writtenBytes += Int64(slice.count)
            let cur = writtenBytes
            let reachedPreload = (preloadBytes != nil && preloadBytes! > 0 && cur >= preloadBytes!)
            lock.unlock()
            onBytes(cur)
            if reachedPreload {
                dataTask.cancel()
            }
        } catch {
            terminalError = error
            lock.unlock()
            dataTask.cancel()
        }
    }

    /// 下载结束回调。
    ///
    /// Completes the download and signals the waiting semaphore.
    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        if let err = error, !cancelled && !exceededLimit {
            let ns = err as NSError
            if !(ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled) {
                terminalError = terminalError ?? err
            }
        }
        lock.unlock()
        closeHandle()
        signalOnce()
    }
}

/// 分片等待结果枚举（区分就绪、内容校验失配与失败/取消）。
///
/// Outcome enum returned by `SegmentedDownloadScheduler.waitForChunkData`.
enum ChunkWaitResult {
    /// 分片可读并携带文件 URL 与当前可用总字节数。Chunk is readable with `(fileURL, availableBytes)`.
    case ready(URL, Int64)
    /// 上游 `ETag`/`Last-Modified`/长度发生变更，需要重新探测元数据。Upstream validators changed.
    case integrityMismatch
    /// 分片加载失败或被外部取消。Chunk failed or was cancelled.
    case failed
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
        /// 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
        let cacheKey: String
        /// 目标分片索引。Zero-based chunk index.
        let chunkIndex: Int
        /// 分片期望精确字节长度。Expected exact chunk length.
        let expectedLength: Int64
        /// 是否为播放前瞻预取分片。Whether this task is a playback prefetch.
        let isPrefetch: Bool
        /// 是否归属后台预加载任务（防止播放加载器销毁时误杀独立 `precache`）。Whether owned by standalone precache.
        let isPrecacheOwned: Bool
        /// 唤醒读取线程的条件锁。Condition variable waking readers.
        let condition = NSCondition()
        /// 当前已写入字节数。Bytes written so far.
        var writtenBytes: Int64 = 0
        /// 任务是否已结束。Whether the task has finished.
        var isDone: Bool = false
        /// 任务是否已取消。Whether cancelled.
        var isCancelled: Bool = false
        /// 任务是否失败。Whether failed.
        var isFailed: Bool = false
        /// 是否遭遇上游内容一致性冲突。Whether integrity mismatch occurred.
        var integrityMismatch: Bool = false
        /// 失败错误对象。Terminal error if any.
        var error: Error?
        fileprivate var currentStream: StreamingChunkDownload?

        /// 创建活跃分片任务句柄。Creates an `ActiveChunkTask`.
        init(
            cacheKey: String,
            chunkIndex: Int,
            expectedLength: Int64,
            isPrefetch: Bool,
            isPrecacheOwned: Bool = false
        ) {
            self.cacheKey = cacheKey
            self.chunkIndex = chunkIndex
            self.expectedLength = expectedLength
            self.isPrefetch = isPrefetch
            self.isPrecacheOwned = isPrecacheOwned
        }

        /// 唤醒所有等待新字节的读取线程。Wakes all waiting reader threads.
        func notifyWaiters() {
            condition.lock()
            condition.broadcast()
            condition.unlock()
        }

        /// 等待分片字节推进或完成通知。Waits for byte progress or task completion.
        func waitForUpdate(timeoutSeconds: TimeInterval = 2.0) {
            condition.lock()
            if !isDone {
                _ = condition.wait(until: Date().addingTimeInterval(timeoutSeconds))
            }
            condition.unlock()
        }

        /// 取消当前分片下载并断开底层流。Cancels the chunk download and active stream.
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
        var preloadBytes: Int64?
        var maxSingleFileBytesOverride: Int64?
        var maxCacheBytesOverride: Int64?

        private let lock = NSLock()
        private var _cancelled = false
        private var _activeWorkers = 0
        private var _singleDownload: SingleConnectionPrecacheDownload?
        private var _completionCallbacks: [() -> Void]
        private var _callbacksCompleted = false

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
            self._completionCallbacks = [onDone]
        }

        func addCompletionCallback(_ cb: @escaping () -> Void) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if _callbacksCompleted { return false }
            _completionCallbacks.append(cb)
            return true
        }

        func completeCallbacks() {
            lock.lock()
            if _callbacksCompleted {
                lock.unlock()
                return
            }
            _callbacksCompleted = true
            let callbacks = _completionCallbacks
            _completionCallbacks.removeAll()
            lock.unlock()
            for cb in callbacks {
                cb()
            }
        }

        func setSingleDownload(_ dl: SingleConnectionPrecacheDownload?) {
            lock.lock()
            _singleDownload = dl
            let alreadyCancelled = _cancelled
            lock.unlock()
            if alreadyCancelled { dl?.cancel() }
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
            let dl = _singleDownload
            _singleDownload = nil
            lock.unlock()
            dl?.cancel()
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

    /// 通过专用 `MetadataProbeDelegate` 发起 `GET Range: bytes=0-0` 探测上游元数据（收到响应头即取消响应体防 OOM）。
    ///
    /// Probes upstream metadata via `GET Range: bytes=0-0`, cancelling the body immediately in
    /// `didReceive response` to prevent OOM on `200 OK` servers, and resets `.part/` on integrity conflict.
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

        let probeDelegate = MetadataProbeDelegate()
        let httpResp = probeDelegate.probe(
            request: req,
            connectTimeoutSeconds: TimeInterval(config.connectTimeoutMs) / 1000.0,
            readTimeoutSeconds: TimeInterval(config.readTimeoutMs) / 1000.0
        )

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
            cancelChunkWorkers(cacheKey)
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

    /// 为在线播放游标 `cursorByte` 调度当前分片与前瞻并发预取窗口（先跳过已完成 `.chk` 并支持 Seek 抢占）。
    ///
    /// Schedules the active playback chunk at `cursorByte` plus lookahead prefetch chunks,
    /// skipping completed `.chk` files before checking `maxThreads` and preempting stale prefetches.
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
                        if task.isPrefetch && !task.isPrecacheOwned && (idx < cursorChunk || idx > windowEnd) {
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

        let partDir = store.partDir(in: cacheDir, cacheKey: cacheKey)
        if !store.isChunkComplete(in: partDir, chunkIndex: cursorChunk, meta: meta) {
            _ = ensureChunkScheduled(
                cacheDir: cacheDir,
                cacheKey: cacheKey,
                url: url,
                headers: headers,
                meta: meta,
                chunkIndex: cursorChunk,
                isPrefetch: false
            )
        }

        if cursorChunk + 1 <= windowEnd {
            for idx in (cursorChunk + 1)...windowEnd {
                if store.isChunkComplete(in: partDir, chunkIndex: idx, meta: meta) { continue }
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

    /// 阻塞等待分片 `chunkIndex` 中出现超过 `localOffset` 的可读字节（支持实时尾部读取与完整性冲突回报）。
    ///
    /// Blocks until chunk `chunkIndex` has readable bytes past `localOffset`, returning `ChunkWaitResult`.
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
    /// - Returns: `ChunkWaitResult`（`.ready` / `.integrityMismatch` / `.failed`）。Wait result.
    func waitForChunkData(
        cacheDir: URL,
        cacheKey: String,
        url: URL,
        headers: [String: String]?,
        meta: MediaCacheEntryMeta,
        chunkIndex: Int,
        localOffset: Int64,
        isCancelled: () -> Bool
    ) -> ChunkWaitResult {
        let partDir = store.partDir(in: cacheDir, cacheKey: cacheKey)
        let expectedLen = meta.expectedChunkLength(chunkIndex)
        guard expectedLen > 0, localOffset < expectedLen else { return .failed }
        let fm = FileManager.default

        while !isCancelled() {
            let complete = store.chunkFile(in: partDir, chunkIndex: chunkIndex)
            if let attrs = try? fm.attributesOfItem(atPath: complete.path),
               let len = (attrs[.size] as? NSNumber)?.int64Value,
               len == expectedLen
            {
                return .ready(complete, expectedLen)
            }

            let part = store.chunkPartFile(in: partDir, chunkIndex: chunkIndex)
            if let attrs = try? fm.attributesOfItem(atPath: part.path),
               let rawLen = (attrs[.size] as? NSNumber)?.int64Value
            {
                let avail = min(rawLen, expectedLen)
                if avail > localOffset {
                    return .ready(part, avail)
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
                    return .ready(complete, len)
                }
                return .failed
            }

            task.condition.lock()
            let done = task.isDone
            let mismatch = task.integrityMismatch
            task.condition.unlock()
            if done {
                if mismatch {
                    return .integrityMismatch
                }
                if let attrs = try? fm.attributesOfItem(atPath: complete.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value,
                   len > localOffset
                {
                    return .ready(complete, len)
                }
                if let attrs = try? fm.attributesOfItem(atPath: part.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value,
                   len > localOffset
                {
                    return .ready(part, min(len, expectedLen))
                }
                return .failed
            }

            task.waitForUpdate(timeoutSeconds: 1.0)
            task.condition.lock()
            let postDone = task.isDone
            let postMismatch = task.integrityMismatch
            let postFailed = task.isFailed || task.isCancelled
            task.condition.unlock()
            if postMismatch {
                return .integrityMismatch
            }
            if postDone && postFailed {
                if let attrs = try? fm.attributesOfItem(atPath: complete.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value,
                   len > localOffset
                {
                    return .ready(complete, len)
                }
                if let attrs = try? fm.attributesOfItem(atPath: part.path),
                   let len = (attrs[.size] as? NSNumber)?.int64Value,
                   len > localOffset
                {
                    return .ready(part, min(len, expectedLen))
                }
                return .failed
            }
        }
        return .failed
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
            isPrefetch: isPrefetch,
            isPrecacheOwned: false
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
            let mismatch = task.integrityMismatch
            task.condition.unlock()

            if mismatch {
                self.cancelPlaybackPrefetches(cacheKey)
                self.store.resetPartDir(in: cacheDir, cacheKey: cacheKey)
                task.condition.lock()
                task.isDone = true
                task.condition.broadcast()
                task.condition.unlock()
                return
            }

            task.condition.lock()
            task.isDone = true
            task.condition.broadcast()
            task.condition.unlock()

            if !task.isCancelled && !task.isFailed {
                // Pump next uncached lookahead chunk within the active playback window.
                self.stateLock.lock()
                let window = self.playbackWindows[cacheKey]
                self.stateLock.unlock()
                if let window {
                    let cfg = self.configProvider()
                    let useSeg = HttpRangeUtils.shouldUseSegmentedDownload(
                        config: cfg,
                        totalLength: meta.totalLength,
                        supportsRange: meta.supportsRange
                    )
                    let maxThreads = useSeg ? cfg.concurrentDownloadThreads : 1
                    let partDir = self.store.partDir(in: cacheDir, cacheKey: cacheKey)
                    if window.0 <= window.1 {
                        for idx in window.0...window.1 {
                            if self.store.isChunkComplete(in: partDir, chunkIndex: idx, meta: meta) {
                                continue
                            }
                            self.stateLock.lock()
                            let alreadyActive = self.activeChunks[cacheKey]?[idx] != nil
                            let activeCount = self.activeChunks[cacheKey]?.count ?? 0
                            self.stateLock.unlock()
                            if alreadyActive { continue }
                            if activeCount >= maxThreads { break }
                            _ = self.ensureChunkScheduled(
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

                if !self.hasActiveWriter(cacheKey) {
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
                task.condition.lock()
                task.integrityMismatch = true
                task.isFailed = true
                task.condition.unlock()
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
            maxCacheAgeMs: config.maxCacheAgeMs,
            isPinned: eviction.pinRegistry.isPinned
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

        let normalizedPreload: Int64? = (preloadBytes != nil && preloadBytes! > 0) ? preloadBytes : nil
        stateLock.lock()
        if let activeExisting = activePrecaches[cacheKey],
           !activeExisting.isCancelled,
           Self.preloadCoversRequest(existing: activeExisting.preloadBytes, requested: normalizedPreload) {
            if activeExisting.addCompletionCallback(onDone) {
                stateLock.unlock()
                return
            }
        }
        if let pendingExisting = pendingPrecaches.first(where: { $0.cacheKey == cacheKey && !$0.isCancelled }) {
            if !Self.preloadCoversRequest(existing: pendingExisting.preloadBytes, requested: normalizedPreload) {
                pendingExisting.preloadBytes = Self.mergePreloadBytes(pendingExisting.preloadBytes, normalizedPreload)
            }
            if let maxSingleFileBytesOverride {
                pendingExisting.maxSingleFileBytesOverride = maxSingleFileBytesOverride
            }
            if let maxCacheBytesOverride {
                pendingExisting.maxCacheBytesOverride = maxCacheBytesOverride
            }
            if pendingExisting.addCompletionCallback(onDone) {
                stateLock.unlock()
                return
            }
        }
        let job = PrecacheJob(
            url: url,
            cacheKey: cacheKey,
            cacheDir: cacheDir,
            headers: headers,
            preloadBytes: normalizedPreload,
            maxSingleFileBytesOverride: maxSingleFileBytesOverride,
            maxCacheBytesOverride: maxCacheBytesOverride,
            onDone: onDone
        )
        pendingPrecaches.append(job)
        stateLock.unlock()

        pumpPrecacheQueue()
    }

    private static func preloadCoversRequest(existing: Int64?, requested: Int64?) -> Bool {
        let existingCap: Int64? = (existing != nil && existing! > 0) ? existing : nil
        let requestedCap: Int64? = (requested != nil && requested! > 0) ? requested : nil
        guard let existingCap else { return true }
        guard let requestedCap else { return false }
        return existingCap >= requestedCap
    }

    private static func mergePreloadBytes(_ a: Int64?, _ b: Int64?) -> Int64? {
        let capA: Int64? = (a != nil && a! > 0) ? a : nil
        let capB: Int64? = (b != nil && b! > 0) ? b : nil
        guard let capA, let capB else { return nil }
        return max(capA, capB)
    }

    private func pumpPrecacheQueue() {
        let maxConcurrent = configProvider().maxConcurrentPrecacheTasks
        var toStart: [PrecacheJob] = []
        var cancelledJobs: [PrecacheJob] = []

        stateLock.lock()
        pendingPrecaches.removeAll { job in
            if job.isCancelled {
                cancelledJobs.append(job)
                return true
            }
            return false
        }
        while activePrecaches.count < maxConcurrent && !pendingPrecaches.isEmpty {
            guard let idx = pendingPrecaches.firstIndex(where: { activePrecaches[$0.cacheKey] == nil }) else {
                break
            }
            let job = pendingPrecaches.remove(at: idx)
            activePrecaches[job.cacheKey] = job
            toStart.append(job)
        }
        stateLock.unlock()

        for cancelled in cancelledJobs {
            workerQueue.async { cancelled.completeCallbacks() }
        }

        for job in toStart {
            workerQueue.async { [weak self] in
                guard let self else {
                    job.completeCallbacks()
                    return
                }
                self.executePrecacheJob(job)
                self.stateLock.lock()
                if self.activePrecaches[job.cacheKey] === job {
                    self.activePrecaches.removeValue(forKey: job.cacheKey)
                }
                self.stateLock.unlock()
                job.completeCallbacks()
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

            if job.isCancelled || meta.totalLength > effectiveSingleCap {
                return
            }

            if meta.totalLength <= 0 || !meta.supportsRange {
                executeSingleConnectionPrecache(job: job, meta: meta, config: effectiveConfig)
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
                            let bytesBefore = self.store.existingChunkBytes(in: partDir, chunkIndex: chunkIdx, meta: meta)
                            while !existingTask.isDone && !job.isCancelled {
                                existingTask.waitForUpdate(timeoutSeconds: 0.5)
                            }
                            let bytesAfter = self.store.existingChunkBytes(in: partDir, chunkIndex: chunkIdx, meta: meta)
                            let delta = max(0, min(bytesAfter, limit) - min(bytesBefore, limit))
                            progressLock.lock()
                            if delta > 0 {
                                cachedBytes += delta
                                downloadedSinceStart += delta
                            }
                            if self.store.isChunkComplete(in: partDir, chunkIndex: chunkIdx, meta: meta) {
                                completedSegments += 1
                            }
                            progressLock.unlock()
                            maybeEmit(state: .downloading, force: true)
                            continue
                        }
                        let task = ActiveChunkTask(
                            cacheKey: job.cacheKey,
                            chunkIndex: chunkIdx,
                            expectedLength: expected,
                            isPrefetch: true,
                            isPrecacheOwned: true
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
                cancelChunkWorkers(job.cacheKey)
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

    private func executeSingleConnectionPrecache(
        job: PrecacheJob,
        meta: MediaCacheEntryMeta,
        config: CacheConfig
    ) {
        let partDir = store.ensureV2PartDir(in: job.cacheDir, cacheKey: job.cacheKey)
        let targetFile = store.chunkPartFile(in: partDir, chunkIndex: 0)
        var attempt = 0
        let startedAt = Date()
        var lastEmit: Date = .distantPast

        job.incrementWorkers()
        defer {
            job.setSingleDownload(nil)
            job.decrementWorkers()
        }

        while !job.isCancelled {
            let request = HttpRangeUtils.buildRequest(
                url: job.url,
                defaultHeaders: config.defaultHeaders,
                sourceHeaders: job.headers,
                rangeHeader: nil,
                timeoutSeconds: TimeInterval(config.connectTimeoutMs) / 1000.0
            )
            let dl = SingleConnectionPrecacheDownload(
                targetFileURL: targetFile,
                maxSingleFileBytes: config.maxSingleFileBytes,
                preloadBytes: job.preloadBytes
            ) { [weak self] written in
                let now = Date()
                guard now.timeIntervalSince(lastEmit) >= 0.15 else { return }
                lastEmit = now
                let elapsed = max(0.05, now.timeIntervalSince(startedAt))
                self?.emitProgress(
                    CacheProgressData(
                        url: job.url.absoluteString,
                        cacheKey: job.cacheKey,
                        state: .downloading,
                        cachedBytes: written,
                        totalBytes: meta.totalLength > 0 ? meta.totalLength : nil,
                        completedSegments: 0,
                        totalSegments: meta.totalLength > 0 ? 1 : nil,
                        activeThreads: 1,
                        bytesPerSecond: Double(written) / elapsed,
                        errorMessage: nil
                    )
                )
            }
            job.setSingleDownload(dl)
            let res = dl.execute(
                request: request,
                readTimeoutSeconds: TimeInterval(config.readTimeoutMs) / 1000.0
            )
            job.setSingleDownload(nil)

            if job.isCancelled || res.cancelled {
                return
            }
            if res.exceededLimit {
                store.removeCache(in: job.cacheDir, cacheKey: job.cacheKey)
                return
            }

            let isRetryable = HttpRangeUtils.isRetryableStatusCode(res.statusCode)
                || (res.error != nil && HttpRangeUtils.isRetryableError(res.error!))
            if (res.statusCode != 200 && res.statusCode != 206) || res.error != nil {
                if isRetryable && attempt < config.maxRetryCount {
                    attempt += 1
                    let delay = HttpRangeUtils.computeBackoffSeconds(
                        baseDelayMs: config.retryBaseDelayMs,
                        attempt: attempt
                    )
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    continue
                }
                emitProgress(
                    CacheProgressData(
                        url: job.url.absoluteString,
                        cacheKey: job.cacheKey,
                        state: res.writtenBytes > 0 ? .partial : .notCached,
                        cachedBytes: res.writtenBytes,
                        totalBytes: meta.totalLength > 0 ? meta.totalLength : nil,
                        completedSegments: 0,
                        totalSegments: meta.totalLength > 0 ? 1 : nil,
                        activeThreads: 0,
                        bytesPerSecond: 0,
                        errorMessage: res.error?.localizedDescription ?? "HTTP \(res.statusCode)"
                    )
                )
                return
            }

            let isFullDownload = (job.preloadBytes == nil || job.preloadBytes! <= 0)
                && res.writtenBytes > 0
                && (meta.totalLength <= 0 || res.writtenBytes >= meta.totalLength)

            if isFullDownload {
                let nowMs = Int64(Date().timeIntervalSince1970 * 1000.0)
                let finalMeta = MediaCacheEntryMeta(
                    schemaVersion: MediaCacheEntryMeta.currentSchemaVersion,
                    url: meta.url,
                    totalLength: res.writtenBytes,
                    chunkSize: res.writtenBytes,
                    chunkCount: 1,
                    contentType: meta.contentType,
                    ext: meta.ext,
                    etag: meta.etag,
                    lastModified: meta.lastModified,
                    supportsRange: false,
                    createdAtMs: meta.createdAtMs,
                    updatedAtMs: nowMs
                )
                finalMeta.write(to: partDir)
                _ = store.finalizeChunk(in: partDir, chunkIndex: 0, expectedLength: res.writtenBytes)
                _ = store.tryPromoteIfComplete(
                    in: job.cacheDir,
                    cacheKey: job.cacheKey,
                    hasActiveWriter: hasActiveChunkWriter
                )
                eviction.evictIfNeeded(
                    in: job.cacheDir,
                    config: config,
                    hasActiveWriter: hasActiveChunkWriter
                )
                emitProgress(
                    CacheProgressData(
                        url: job.url.absoluteString,
                        cacheKey: job.cacheKey,
                        state: .complete,
                        cachedBytes: res.writtenBytes,
                        totalBytes: res.writtenBytes,
                        completedSegments: 1,
                        totalSegments: 1,
                        activeThreads: 0,
                        bytesPerSecond: 0,
                        errorMessage: nil
                    )
                )
            } else {
                eviction.evictIfNeeded(
                    in: job.cacheDir,
                    config: config,
                    hasActiveWriter: hasActiveChunkWriter
                )
                emitProgress(
                    CacheProgressData(
                        url: job.url.absoluteString,
                        cacheKey: job.cacheKey,
                        state: res.writtenBytes > 0 ? .partial : .notCached,
                        cachedBytes: res.writtenBytes,
                        totalBytes: meta.totalLength > 0 ? meta.totalLength : nil,
                        completedSegments: 0,
                        totalSegments: 1,
                        activeThreads: 0,
                        bytesPerSecond: 0,
                        errorMessage: nil
                    )
                )
            }
            return
        }
    }

    /// 仅取消指定 `cacheKey` 归属在线播放的分片预取任务（绝不误杀独立的后台 `precache` 任务）。
    ///
    /// Cancels only playback-owned chunk tasks for `cacheKey`, leaving standalone precaches intact.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func cancelPlaybackPrefetches(_ cacheKey: String) {
        stateLock.lock()
        playbackWindows.removeValue(forKey: cacheKey)
        var toCancel: [ActiveChunkTask] = []
        if var map = activeChunks[cacheKey] {
            for (idx, task) in map where !task.isPrecacheOwned {
                toCancel.append(task)
                map.removeValue(forKey: idx)
            }
            activeChunks[cacheKey] = map.isEmpty ? nil : map
        }
        stateLock.unlock()

        for task in toCancel {
            task.cancel()
        }
    }

    /// 仅取消指定 `cacheKey` 的全部活跃分片工作任务（不取消外层协调中的预加载任务）。
    ///
    /// Cancels all active chunk workers for `cacheKey` without cancelling the active precache job.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func cancelChunkWorkers(_ cacheKey: String) {
        stateLock.lock()
        playbackWindows.removeValue(forKey: cacheKey)
        let tasks = activeChunks.removeValue(forKey: cacheKey)?.values.map { $0 } ?? []
        stateLock.unlock()
        for t in tasks { t.cancel() }
    }

    /// 仅取消指定 `cacheKey` 的排队/活跃预加载任务及 `isPrecacheOwned == true` 分片（不中断在线播放）。
    ///
    /// Cancels only precache jobs and `isPrecacheOwned` chunk workers for `cacheKey`,
    /// preserving active playback chunks.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func cancelPrecacheTasks(_ cacheKey: String) {
        stateLock.lock()
        var precacheTasks: [ActiveChunkTask] = []
        if var map = activeChunks[cacheKey] {
            for (idx, task) in map where task.isPrecacheOwned {
                precacheTasks.append(task)
                map.removeValue(forKey: idx)
            }
            activeChunks[cacheKey] = map.isEmpty ? nil : map
        }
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

        for t in precacheTasks { t.cancel() }
        activeJob?.cancel()
        for job in removedPending {
            job.cancel()
            job.completeCallbacks()
        }
    }

    /// 取消指定 `cacheKey` 对应的全部活跃分片下载与预加载任务（用于删除缓存与销毁）。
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
            job.completeCallbacks()
        }
    }

    /// 取消全部活跃与排队中的后台预加载任务（仅取消 `isPrecacheOwned == true` 分片，保留正在播放的分片）。
    ///
    /// Cancels all active and queued background precache jobs and `isPrecacheOwned` chunks,
    /// preserving active playback chunks.
    func cancelAllPrecaches() {
        stateLock.lock()
        let pending = pendingPrecaches
        pendingPrecaches.removeAll()
        let actives = Array(activePrecaches.values)
        var tasksToCancel: [ActiveChunkTask] = []
        for job in actives {
            if var map = activeChunks[job.cacheKey] {
                for (idx, task) in map where task.isPrecacheOwned {
                    tasksToCancel.append(task)
                    map.removeValue(forKey: idx)
                }
                activeChunks[job.cacheKey] = map.isEmpty ? nil : map
            }
        }
        stateLock.unlock()

        for job in pending {
            job.cancel()
            job.completeCallbacks()
        }
        for job in actives { job.cancel() }
        for t in tasksToCancel { t.cancel() }
    }

    private func emitProgress(_ data: CacheProgressData) {
        onProgress?(data)
    }
}
