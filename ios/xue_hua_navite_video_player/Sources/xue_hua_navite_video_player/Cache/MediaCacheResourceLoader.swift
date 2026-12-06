import AVFoundation
import Foundation

/// 直连透传流下载器（当媒体超出 `maxSingleFileBytes`、总长度未知或不支持 Range 时，不写盘直接透传给 `AVPlayer`）。
///
/// Direct passthrough `URLSessionDataDelegate` streaming data directly to an
/// `AVAssetResourceLoadingRequest` without writing to disk.
private final class PassthroughStreamDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let loadingRequest: AVAssetResourceLoadingRequest
    private let originalURL: URL
    private let requestedStart: Int64
    private let requestedEndExclusive: Int64?
    private let stateLock = NSLock()
    private var cancelled = false
    private var upstreamOffset: Int64 = 0
    private var deliveredBytes: Int64 = 0
    private var slice200 = false
    private var session: URLSession?
    private weak var dataTask: URLSessionDataTask?
    private let onComplete: () -> Void

    /// 创建直连透传下载器实例。
    ///
    /// Creates a `PassthroughStreamDownload` for `loadingRequest`.
    ///
    /// - Parameters:
    ///   - loadingRequest: 目标 `AVAssetResourceLoadingRequest`。Target loading request.
    ///   - originalURL: 原始远程媒体 URL。Original remote media URL.
    ///   - requestedStart: 请求起始偏移。Requested start offset.
    ///   - requestedEndExclusive: 可选请求结束偏移（不含）。Optional exclusive end offset.
    ///   - onComplete: 完成或取消清理回调。Completion callback.
    init(
        loadingRequest: AVAssetResourceLoadingRequest,
        originalURL: URL,
        requestedStart: Int64,
        requestedEndExclusive: Int64?,
        onComplete: @escaping () -> Void
    ) {
        self.loadingRequest = loadingRequest
        self.originalURL = originalURL
        self.requestedStart = requestedStart
        self.requestedEndExclusive = requestedEndExclusive
        self.onComplete = onComplete
        super.init()
    }

    /// 启动透传下载流。
    ///
    /// Starts the passthrough HTTP request with `request` and `readTimeoutSeconds`.
    ///
    /// - Parameters:
    ///   - request: 已构建的 `URLRequest`。Configured `URLRequest`.
    ///   - readTimeoutSeconds: Socket 读取超时（秒）。Read timeout in seconds.
    func start(request: URLRequest, readTimeoutSeconds: TimeInterval) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = readTimeoutSeconds
        cfg.timeoutIntervalForResource = max(120.0, readTimeoutSeconds * 6.0)
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let urlSession = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)

        stateLock.lock()
        if cancelled {
            stateLock.unlock()
            urlSession.invalidateAndCancel()
            onComplete()
            return
        }
        session = urlSession
        let task = urlSession.dataTask(with: request)
        dataTask = task
        stateLock.unlock()
        task.resume()
    }

    /// 取消透传下载流并释放会话。
    ///
    /// Cancels the active passthrough task and invalidates its `URLSession`.
    func cancel() {
        stateLock.lock()
        cancelled = true
        let task = dataTask
        let sess = session
        session = nil
        stateLock.unlock()
        task?.cancel()
        sess?.invalidateAndCancel()
    }

    /// 收到 HTTP 响应头后填充 `contentInformationRequest` 并决定是否接收响应体。
    ///
    /// Populates `contentInformationRequest` upon receiving HTTP headers.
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
        let isCancelled = cancelled
        stateLock.unlock()
        if isCancelled || loadingRequest.isCancelled {
            completionHandler(.cancel)
            return
        }
        if http.statusCode != 200 && http.statusCode != 206 {
            let err = NSError(
                domain: "MediaCacheResourceLoader",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode)"]
            )
            if !loadingRequest.isFinished && !loadingRequest.isCancelled {
                loadingRequest.finishLoading(with: err)
            }
            completionHandler(.cancel)
            return
        }

        let parsedCr = HttpRangeUtils.parseContentRange(
            HttpRangeUtils.headerValue(in: http, for: "Content-Range")
        )
        let rawCt = HttpRangeUtils.headerValue(in: http, for: "Content-Type")
        let mime = (rawCt?.isEmpty == false)
            ? String(rawCt!.split(separator: ";").first ?? "video/mp4").trimmingCharacters(in: .whitespaces)
            : "video/mp4"
        let ext = HttpRangeUtils.inferExtension(url: originalURL.absoluteString, contentType: mime)
        let acceptRanges = (HttpRangeUtils.headerValue(in: http, for: "Accept-Ranges") ?? "").lowercased()
        let supportsRange = http.statusCode == 206 || acceptRanges.contains("bytes")
        var totalLength: Int64 = parsedCr?.totalLength ?? -1
        if totalLength <= 0 && http.statusCode == 200 && http.expectedContentLength > 0 {
            totalLength = http.expectedContentLength
        }

        if let infoReq = loadingRequest.contentInformationRequest {
            infoReq.contentType = HttpRangeUtils.uti(forMimeType: mime, fallbackExt: ext)
            if totalLength > 0 {
                infoReq.contentLength = totalLength
            }
            infoReq.isByteRangeAccessSupported = supportsRange
        }

        if loadingRequest.dataRequest == nil {
            if !loadingRequest.isFinished && !loadingRequest.isCancelled {
                loadingRequest.finishLoading()
            }
            completionHandler(.cancel)
            return
        }

        stateLock.lock()
        if http.statusCode == 206 {
            upstreamOffset = parsedCr?.start ?? requestedStart
            slice200 = false
        } else {
            upstreamOffset = 0
            slice200 = requestedStart > 0 || requestedEndExclusive != nil
        }
        stateLock.unlock()
        completionHandler(.allow)
    }

    /// 收到数据块后按需切片并实时喂给 `loadingRequest.dataRequest`。
    ///
    /// Feeds received data slices directly to `loadingRequest.dataRequest`.
    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        stateLock.lock()
        if cancelled || loadingRequest.isCancelled {
            stateLock.unlock()
            dataTask.cancel()
            return
        }
        let chunkStart = upstreamOffset
        let chunkEnd = chunkStart + Int64(data.count)
        upstreamOffset = chunkEnd
        let needSlice = slice200
        stateLock.unlock()

        guard let dataReq = loadingRequest.dataRequest else {
            dataTask.cancel()
            return
        }

        var outData = data
        if needSlice {
            let wantStart = requestedStart
            let wantEnd = requestedEndExclusive ?? chunkEnd
            if chunkEnd <= wantStart {
                return
            }
            if chunkStart >= wantEnd {
                dataTask.cancel()
                return
            }
            let s = Int(max(0, wantStart - chunkStart))
            let e = Int(min(Int64(data.count), wantEnd - chunkStart))
            if e <= s { return }
            outData = (s == 0 && e == data.count) ? data : data.subdata(in: s..<e)
        } else if let endExcl = requestedEndExclusive {
            let remaining = endExcl - (requestedStart + deliveredBytes)
            if remaining <= 0 {
                dataTask.cancel()
                return
            }
            if Int64(outData.count) > remaining {
                outData = outData.subdata(in: 0..<Int(remaining))
            }
        }

        if !outData.isEmpty {
            dataReq.respond(with: outData)
            deliveredBytes += Int64(outData.count)
        }

        if let endExcl = requestedEndExclusive, requestedStart + deliveredBytes >= endExcl {
            dataTask.cancel()
        }
    }

    /// 透传任务结束回调：完成或报错结束 `loadingRequest` 并释放会话。
    ///
    /// Finishes `loadingRequest` and invalidates the `URLSession` on completion.
    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        stateLock.lock()
        let isCancelled = cancelled
        let sess = session
        session = nil
        stateLock.unlock()
        sess?.invalidateAndCancel()

        if !isCancelled && !loadingRequest.isFinished && !loadingRequest.isCancelled {
            if let err = error as NSError?,
               !(err.domain == NSURLErrorDomain && err.code == NSURLErrorCancelled)
            {
                loadingRequest.finishLoading(with: err)
            } else {
                loadingRequest.finishLoading()
            }
        }
        onComplete()
    }
}

/// 基于 [ChunkedDiskStore] 与 [SegmentedDownloadScheduler] 的 `AVAssetResourceLoaderDelegate` 实现。
///
/// 负责拦截自定义 `xhcache-http` / `xhcache-https` URL 的媒体数据请求：
/// - 完整缓存命中直读本地文件并以准确扩展名/MIME 推断 UTI（修复 Bug #4）；
/// - 严格按照 `dataReq.requestedOffset + Int64(dataReq.requestedLength)` 计算请求结束边界（修复 Bug #3）；
/// - 超大文件（`> maxSingleFileBytes`）、未知长度或不支持 Range 的流自动走直连透传不写盘；
/// - 由多线程分片调度器并发拉取当前分片与前瞻分片，支持 Seek 抢占、完整性冲突自动重探与实时尾部流式喂给 `AVPlayer`，
///   遇到 0 字节早断时按 `maxRetryCount` 有界退避后显式报错退出（修复 Bug #5）。
///
/// `AVAssetResourceLoaderDelegate` backed by `ChunkedDiskStore` and `SegmentedDownloadScheduler`
/// with direct passthrough fallback, exact delivered-byte tracking, and integrity recovery.
final class MediaCacheResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    private static let httpCustomScheme = "xhcache-http"
    private static let httpsCustomScheme = "xhcache-https"

    /// 用于拦截 `AVAssetResourceLoader` 回调的串行调度队列。
    ///
    /// Serial dispatch queue receiving `AVAssetResourceLoaderDelegate` callbacks.
    let loaderQueue = DispatchQueue(
        label: "com.kurban.xue_hua_navite_video_player.resource_loader",
        qos: .userInitiated
    )

    private let streamQueue = DispatchQueue(
        label: "com.kurban.xue_hua_navite_video_player.resource_loader.stream",
        qos: .userInitiated,
        attributes: .concurrent
    )

    private let originalURL: URL
    private let cacheKey: String
    private let headers: [String: String]?
    private let stateLock = NSLock()
    private var invalidated = false
    private var cancelledRequests = Set<ObjectIdentifier>()
    private var activeRequests: [ObjectIdentifier: AVAssetResourceLoadingRequest] = [:]
    private var activePassthroughs: [ObjectIdentifier: PassthroughStreamDownload] = [:]
    private var cachedMeta: MediaCacheEntryMeta?

    /// 将标准 `http(s)://` URL 转换为可被 `AVAssetResourceLoader` 拦截的自定义协议 URL。
    ///
    /// Rewrites an `http(s)://` URL into a custom `xhcache-http(s)://` scheme URL.
    ///
    /// - Parameter url: 原始远程媒体 URL。Original remote HTTP(S) URL.
    /// - Returns: 自定义协议 URL；非 HTTP(S) 协议返回 `nil`。Custom scheme URL or `nil`.
    static func makeCustomSchemeURL(from url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased()
        else {
            return nil
        }
        switch scheme {
        case "http":
            components.scheme = httpCustomScheme
        case "https":
            components.scheme = httpsCustomScheme
        default:
            return nil
        }
        return components.url
    }

    /// 创建媒体缓存资源加载代理实例。
    ///
    /// Creates a `MediaCacheResourceLoader` for `originalURL` and `cacheKey`.
    ///
    /// - Parameters:
    ///   - originalURL: 原始远程 HTTP(S) 媒体 URL。Original remote HTTP(S) URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - headers: 可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
    init(originalURL: URL, cacheKey: String, headers: [String: String]?) {
        self.originalURL = originalURL
        self.cacheKey = cacheKey
        self.headers = headers
        super.init()
    }

    /// 销毁当前加载器、标记失效、取消关联的播放预取任务并中止所有未完成请求。
    ///
    /// Invalidates this loader, cancels playback prefetch workers (without killing standalone
    /// precaches), attempts safe promotion, and cancels pending loading requests.
    func invalidate() {
        stateLock.lock()
        invalidated = true
        let pending = Array(activeRequests.values)
        activeRequests.removeAll()
        let passthroughs = Array(activePassthroughs.values)
        activePassthroughs.removeAll()
        stateLock.unlock()

        for stream in passthroughs {
            stream.cancel()
        }

        let err = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCancelled,
            userInfo: [NSLocalizedDescriptionKey: "Resource loader invalidated"]
        )
        for req in pending {
            if !req.isFinished && !req.isCancelled {
                req.finishLoading(with: err)
            }
        }

        let mgr = MediaCacheManager.shared
        mgr.scheduler.cancelPlaybackPrefetches(cacheKey)
        let cacheDir = mgr.resolveCacheDir()
        streamQueue.async { [cacheKey] in
            if !mgr.scheduler.hasActiveWriter(cacheKey) {
                if mgr.diskStore.tryPromoteIfComplete(
                    in: cacheDir,
                    cacheKey: cacheKey,
                    hasActiveWriter: mgr.scheduler.hasActiveWriter
                ) {
                    mgr.evictionManager.evictIfNeeded(
                        in: cacheDir,
                        config: mgr.currentConfig(),
                        hasActiveWriter: mgr.scheduler.hasActiveWriter
                    )
                }
            }
        }
    }

    private func isRequestCancelled(_ loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        stateLock.lock()
        defer { stateLock.unlock() }
        return invalidated || cancelledRequests.contains(id) || loadingRequest.isCancelled
    }

    /// `AVAssetResourceLoaderDelegate` 入口：接管媒体元数据与字节范围加载请求。
    ///
    /// `AVAssetResourceLoaderDelegate` callback accepting metadata and byte-range requests.
    ///
    /// - Parameters:
    ///   - resourceLoader: 关联的 `AVAssetResourceLoader`。Owning resource loader.
    ///   - loadingRequest: 待响应的加载请求。Incoming loading request.
    /// - Returns: 接管请求返回 `true`，加载器已失效返回 `false`。`true` if handled.
    func resourceLoader(
        _: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let id = ObjectIdentifier(loadingRequest)
        stateLock.lock()
        if invalidated {
            stateLock.unlock()
            return false
        }
        activeRequests[id] = loadingRequest
        stateLock.unlock()

        streamQueue.async { [weak self] in
            self?.processRequest(loadingRequest)
        }
        return true
    }

    /// `AVAssetResourceLoaderDelegate` 取消回调：标记请求已取消并立即中止透传流。
    ///
    /// Marks `loadingRequest` as cancelled when `AVPlayer` abandons it (e.g. during seek).
    ///
    /// - Parameters:
    ///   - resourceLoader: 关联的 `AVAssetResourceLoader`。Owning resource loader.
    ///   - loadingRequest: 被取消的加载请求。Cancelled loading request.
    func resourceLoader(
        _: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let id = ObjectIdentifier(loadingRequest)
        stateLock.lock()
        cancelledRequests.insert(id)
        activeRequests.removeValue(forKey: id)
        let passthrough = activePassthroughs.removeValue(forKey: id)
        stateLock.unlock()
        passthrough?.cancel()
    }

    private func finishTracking(_ loadingRequest: AVAssetResourceLoadingRequest) {
        let id = ObjectIdentifier(loadingRequest)
        stateLock.lock()
        activeRequests.removeValue(forKey: id)
        cancelledRequests.remove(id)
        activePassthroughs.removeValue(forKey: id)
        stateLock.unlock()
    }

    private func processRequest(_ loadingRequest: AVAssetResourceLoadingRequest) {
        guard !isRequestCancelled(loadingRequest) else {
            finishTracking(loadingRequest)
            return
        }

        let mgr = MediaCacheManager.shared
        let cacheDir = mgr.resolveCacheDir()
        let cfg = mgr.currentConfig()

        // 1. Complete cached file fast path.
        if let completeURL = mgr.completeFileURL(cacheKey: cacheKey) {
            mgr.diskStore.touchFileBestEffort(completeURL)
            fulfillFromCompleteFile(loadingRequest: loadingRequest, fileURL: completeURL)
            finishTracking(loadingRequest)
            return
        }

        // 2. Ensure Schema v2 metadata is loaded/probed.
        let initialMeta = resolveMetadata(cacheDir: cacheDir)
        guard !isRequestCancelled(loadingRequest) else {
            finishTracking(loadingRequest)
            return
        }

        // Bypass disk cache via direct passthrough when oversized, unknown-length, or non-Range.
        guard let initialMeta,
              initialMeta.totalLength > 0,
              initialMeta.totalLength <= cfg.maxSingleFileBytes,
              initialMeta.supportsRange
        else {
            startDirectPassthrough(loadingRequest: loadingRequest, config: cfg)
            return
        }

        defer { finishTracking(loadingRequest) }
        var meta = initialMeta

        if let infoReq = loadingRequest.contentInformationRequest {
            infoReq.contentType = HttpRangeUtils.uti(
                forMimeType: meta.contentType,
                fallbackExt: meta.ext
            )
            infoReq.contentLength = meta.totalLength
            infoReq.isByteRangeAccessSupported = meta.supportsRange
        }

        guard let dataReq = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return
        }

        // Bug #3 fix: compute endExclusive relative to requestedOffset (NOT currentOffset).
        let requestedStart = dataReq.requestedOffset
        let rawEndExclusive: Int64 = dataReq.requestsAllDataToEndOfResource
            ? meta.totalLength
            : (requestedStart + Int64(dataReq.requestedLength))
        var reqEndExclusive = min(meta.totalLength, rawEndExclusive)
        var cursor = max(requestedStart, dataReq.currentOffset)

        if cursor >= reqEndExclusive {
            loadingRequest.finishLoading()
            return
        }

        var zeroProgressRetries = 0
        var integrityRetries = 0

        while cursor < reqEndExclusive && !isRequestCancelled(loadingRequest) {
            // Check if full file got promoted mid-stream.
            if let promoted = mgr.completeFileURL(cacheKey: cacheKey) {
                let delivered = serveSliceFromFile(
                    fileURL: promoted,
                    fileOffset: cursor,
                    length: reqEndExclusive - cursor,
                    dataReq: dataReq,
                    loadingRequest: loadingRequest
                )
                if delivered > 0 {
                    cursor += delivered
                    if cursor >= reqEndExclusive { break }
                }
            }

            mgr.scheduler.schedulePlaybackWindow(
                cacheDir: cacheDir,
                cacheKey: cacheKey,
                url: originalURL,
                headers: headers,
                meta: meta,
                cursorByte: cursor
            )

            let chunkIdx = min(max(Int(cursor / meta.chunkSize), 0), meta.chunkCount - 1)
            let localStart = cursor - meta.chunkStartOffset(chunkIdx)
            let chunkEndGlobal = min(reqEndExclusive, meta.chunkEndExclusive(chunkIdx))
            let localTargetEnd = chunkEndGlobal - meta.chunkStartOffset(chunkIdx)

            let waitResult = mgr.scheduler.waitForChunkData(
                cacheDir: cacheDir,
                cacheKey: cacheKey,
                url: originalURL,
                headers: headers,
                meta: meta,
                chunkIndex: chunkIdx,
                localOffset: localStart,
                isCancelled: { [weak self] in
                    self?.isRequestCancelled(loadingRequest) ?? true
                }
            )

            switch waitResult {
            case .integrityMismatch:
                integrityRetries += 1
                stateLock.lock()
                cachedMeta = nil
                stateLock.unlock()
                if integrityRetries > 1 {
                    let err = NSError(
                        domain: "MediaCacheResourceLoader",
                        code: -7,
                        userInfo: [NSLocalizedDescriptionKey: "Content integrity mismatch persisted"]
                    )
                    if !loadingRequest.isFinished && !loadingRequest.isCancelled {
                        loadingRequest.finishLoading(with: err)
                    }
                    return
                }
                if let refreshed = mgr.scheduler.probeMetadata(
                    cacheDir: cacheDir,
                    cacheKey: cacheKey,
                    url: originalURL,
                    headers: headers
                ), refreshed.totalLength > 0 {
                    stateLock.lock()
                    cachedMeta = refreshed
                    stateLock.unlock()
                    meta = refreshed
                    reqEndExclusive = min(meta.totalLength, rawEndExclusive)
                    if cursor >= reqEndExclusive { break }
                    continue
                }
                let err = NSError(
                    domain: "MediaCacheResourceLoader",
                    code: -8,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to re-probe after integrity mismatch"]
                )
                if !loadingRequest.isFinished && !loadingRequest.isCancelled {
                    loadingRequest.finishLoading(with: err)
                }
                return

            case .failed:
                // Bug #5 fix: bounded retry instead of infinite spin on 0-byte EOF.
                zeroProgressRetries += 1
                if zeroProgressRetries > cfg.maxRetryCount {
                    let err = NSError(
                        domain: "MediaCacheResourceLoader",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: "Failed to load chunk \(chunkIdx)"]
                    )
                    if !loadingRequest.isFinished && !loadingRequest.isCancelled {
                        loadingRequest.finishLoading(with: err)
                    }
                    return
                }
                let backoff = HttpRangeUtils.computeBackoffSeconds(
                    baseDelayMs: cfg.retryBaseDelayMs,
                    attempt: zeroProgressRetries
                )
                if backoff > 0 { Thread.sleep(forTimeInterval: backoff) }
                continue

            case let .ready(chunkFileURL, availableBytes):
                let readEnd = min(localTargetEnd, availableBytes)
                let toRead = readEnd - localStart
                if toRead <= 0 {
                    zeroProgressRetries += 1
                    if zeroProgressRetries > cfg.maxRetryCount {
                        let err = NSError(
                            domain: "MediaCacheResourceLoader",
                            code: -4,
                            userInfo: [NSLocalizedDescriptionKey: "Zero bytes available for chunk \(chunkIdx)"]
                        )
                        if !loadingRequest.isFinished && !loadingRequest.isCancelled {
                            loadingRequest.finishLoading(with: err)
                        }
                        return
                    }
                    continue
                }

                let delivered = serveSliceFromFile(
                    fileURL: chunkFileURL,
                    fileOffset: localStart,
                    length: toRead,
                    dataReq: dataReq,
                    loadingRequest: loadingRequest
                )
                if delivered > 0 {
                    cursor += delivered
                    zeroProgressRetries = 0
                } else {
                    zeroProgressRetries += 1
                    if zeroProgressRetries > cfg.maxRetryCount {
                        let err = NSError(
                            domain: "MediaCacheResourceLoader",
                            code: -5,
                            userInfo: [NSLocalizedDescriptionKey: "Disk read error on chunk \(chunkIdx)"]
                        )
                        if !loadingRequest.isFinished && !loadingRequest.isCancelled {
                            loadingRequest.finishLoading(with: err)
                        }
                        return
                    }
                }
            }
        }

        if !isRequestCancelled(loadingRequest) && !loadingRequest.isFinished {
            loadingRequest.finishLoading()
        }
    }

    private func startDirectPassthrough(
        loadingRequest: AVAssetResourceLoadingRequest,
        config: CacheConfig
    ) {
        let id = ObjectIdentifier(loadingRequest)
        let dataReq = loadingRequest.dataRequest
        let requestedStart: Int64 = dataReq != nil ? max(dataReq!.requestedOffset, dataReq!.currentOffset) : 0
        let requestedEndExclusive: Int64? = {
            guard let dr = dataReq else { return nil }
            if dr.requestsAllDataToEndOfResource { return nil }
            return dr.requestedOffset + Int64(dr.requestedLength)
        }()

        let rangeHeader: String? = {
            guard dataReq != nil else { return "bytes=0-0" }
            if let endExcl = requestedEndExclusive, endExcl > requestedStart {
                return "bytes=\(requestedStart)-\(endExcl - 1)"
            }
            if requestedStart > 0 {
                return "bytes=\(requestedStart)-"
            }
            return nil
        }()

        let request = HttpRangeUtils.buildRequest(
            url: originalURL,
            defaultHeaders: config.defaultHeaders,
            sourceHeaders: headers,
            rangeHeader: rangeHeader,
            timeoutSeconds: TimeInterval(config.connectTimeoutMs) / 1000.0
        )

        let passthrough = PassthroughStreamDownload(
            loadingRequest: loadingRequest,
            originalURL: originalURL,
            requestedStart: requestedStart,
            requestedEndExclusive: requestedEndExclusive
        ) { [weak self] in
            self?.finishTracking(loadingRequest)
        }

        stateLock.lock()
        if invalidated || cancelledRequests.contains(id) || loadingRequest.isCancelled {
            stateLock.unlock()
            finishTracking(loadingRequest)
            return
        }
        activePassthroughs[id] = passthrough
        stateLock.unlock()

        passthrough.start(
            request: request,
            readTimeoutSeconds: TimeInterval(config.readTimeoutMs) / 1000.0
        )
    }

    private func resolveMetadata(cacheDir: URL) -> MediaCacheEntryMeta? {
        stateLock.lock()
        let existing = cachedMeta
        stateLock.unlock()
        if let existing, existing.totalLength > 0 {
            return existing
        }

        let mgr = MediaCacheManager.shared
        let partDir = mgr.diskStore.ensureV2PartDir(in: cacheDir, cacheKey: cacheKey)
        if let diskMeta = MediaCacheEntryMeta.read(from: partDir), diskMeta.totalLength > 0 {
            stateLock.lock()
            cachedMeta = diskMeta
            stateLock.unlock()
            return diskMeta
        }

        let probed = mgr.scheduler.probeMetadata(
            cacheDir: cacheDir,
            cacheKey: cacheKey,
            url: originalURL,
            headers: headers
        )
        if let probed, probed.totalLength > 0 {
            stateLock.lock()
            cachedMeta = probed
            stateLock.unlock()
        }
        return probed
    }

    private func fulfillFromCompleteFile(
        loadingRequest: AVAssetResourceLoadingRequest,
        fileURL: URL
    ) {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let totalLength = (attrs[.size] as? NSNumber)?.int64Value,
              totalLength > 0
        else {
            loadingRequest.finishLoading(
                with: NSError(
                    domain: "MediaCacheResourceLoader",
                    code: -6,
                    userInfo: [NSLocalizedDescriptionKey: "Cached file unavailable"]
                )
            )
            return
        }

        // Bug #4 fix: infer actual MIME type from file extension instead of hardcoding "video/mp4".
        let ext = fileURL.pathExtension.isEmpty ? ".mp4" : ".\(fileURL.pathExtension.lowercased())"
        let actualMime = HttpRangeUtils.mimeType(forExtension: ext)

        if let infoReq = loadingRequest.contentInformationRequest {
            infoReq.contentType = HttpRangeUtils.uti(forMimeType: actualMime, fallbackExt: ext)
            infoReq.contentLength = totalLength
            infoReq.isByteRangeAccessSupported = true
        }

        guard let dataReq = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return
        }

        // Bug #3 fix: requestedLength is relative to requestedOffset, NOT currentOffset.
        let requestedStart = dataReq.requestedOffset
        let rawEndExclusive: Int64 = dataReq.requestsAllDataToEndOfResource
            ? totalLength
            : (requestedStart + Int64(dataReq.requestedLength))
        let reqEndExclusive = min(totalLength, rawEndExclusive)
        let startOffset = max(requestedStart, dataReq.currentOffset)

        if startOffset < reqEndExclusive {
            _ = serveSliceFromFile(
                fileURL: fileURL,
                fileOffset: startOffset,
                length: reqEndExclusive - startOffset,
                dataReq: dataReq,
                loadingRequest: loadingRequest
            )
        }
        if !isRequestCancelled(loadingRequest) && !loadingRequest.isFinished {
            loadingRequest.finishLoading()
        }
    }

    /// 从本地文件 `fileURL` 偏移 `fileOffset` 处读取最多 `length` 字节喂给 `dataReq`，返回实际投递字节数。
    ///
    /// Reads up to `length` bytes from `fileURL` at `fileOffset` into `dataReq` and returns
    /// the exact number of bytes delivered (preventing cursor overshoot on short reads).
    ///
    /// - Parameters:
    ///   - fileURL: 目标本地文件 URL。Source local file URL.
    ///   - fileOffset: 文件内读取起始偏移。Starting byte offset in file.
    ///   - length: 本次期望读取的最大字节数。Maximum bytes to deliver.
    ///   - dataReq: 目标 `AVAssetResourceLoadingDataRequest`。Target data request.
    ///   - loadingRequest: 所属加载请求（用于取消检查）。Owning loading request.
    /// - Returns: 实际投递给 `dataReq.respond(with:)` 的字节数。Exact delivered byte count.
    private func serveSliceFromFile(
        fileURL: URL,
        fileOffset: Int64,
        length: Int64,
        dataReq: AVAssetResourceLoadingDataRequest,
        loadingRequest: AVAssetResourceLoadingRequest
    ) -> Int64 {
        guard length > 0, let handle = try? FileHandle(forReadingFrom: fileURL) else { return 0 }
        defer { handle.compatClose() }
        do {
            try handle.compatSeek(toOffset: UInt64(fileOffset))
            var delivered: Int64 = 0
            while delivered < length && !isRequestCancelled(loadingRequest) {
                let toRead = Int(min(length - delivered, 64 * 1024))
                let data = try handle.compatRead(upToCount: toRead)
                if data.isEmpty { break }
                dataReq.respond(with: data)
                delivered += Int64(data.count)
            }
            return delivered
        } catch {
            return 0
        }
    }
}
