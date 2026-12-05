import AVFoundation
import Foundation

/// 基于 [ChunkedDiskStore] 与 [SegmentedDownloadScheduler] 的 `AVAssetResourceLoaderDelegate` 实现。
///
/// 负责拦截自定义 `xhcache-http` / `xhcache-https` URL 的媒体数据请求：
/// - 完整缓存命中直读本地文件并以准确扩展名/MIME 推断 UTI（修复 Bug #4）；
/// - 严格按照 `dataReq.requestedOffset + Int64(dataReq.requestedLength)` 计算请求结束边界（修复 Bug #3）；
/// - 元数据请求在 `totalLength <= 0` 时绝不提前 finish（修复 Bug #6）；
/// - 由多线程分片调度器并发拉取当前分片与前瞻分片，支持 Seek 抢占与实时尾部流式喂给 `AVPlayer`，
///   遇到 0 字节早断时按 `maxRetryCount` 有界退避后显式报错退出（修复 Bug #5）。
///
/// `AVAssetResourceLoaderDelegate` backed by `ChunkedDiskStore` and `SegmentedDownloadScheduler`
/// fixing Apple range overshoot, UTI MIME hardcoding, metadata-only finish, and infinite EOF loops.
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

    /// 销毁当前加载器、标记失效并中止所有正在进行的 `AVAssetResourceLoadingRequest`。
    ///
    /// Invalidates this loader and fails any pending `AVAssetResourceLoadingRequest`s cleanly.
    func invalidate() {
        stateLock.lock()
        invalidated = true
        let pending = Array(activeRequests.values)
        activeRequests.removeAll()
        stateLock.unlock()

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

    /// `AVAssetResourceLoaderDelegate` 取消回调：标记请求已取消以立即停止后台读取。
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
        stateLock.unlock()
    }

    private func finishTracking(_ loadingRequest: AVAssetResourceLoadingRequest) {
        let id = ObjectIdentifier(loadingRequest)
        stateLock.lock()
        activeRequests.removeValue(forKey: id)
        cancelledRequests.remove(id)
        stateLock.unlock()
    }

    private func processRequest(_ loadingRequest: AVAssetResourceLoadingRequest) {
        defer { finishTracking(loadingRequest) }
        guard !isRequestCancelled(loadingRequest) else { return }

        let mgr = MediaCacheManager.shared
        let cacheDir = mgr.resolveCacheDir()

        // 1. Complete cached file fast path.
        if let completeURL = mgr.completeFileURL(cacheKey: cacheKey) {
            mgr.diskStore.touchFileBestEffort(completeURL)
            fulfillFromCompleteFile(loadingRequest: loadingRequest, fileURL: completeURL)
            return
        }

        // 2. Ensure Schema v2 metadata is loaded/probed.
        let meta = resolveMetadata(cacheDir: cacheDir)
        guard !isRequestCancelled(loadingRequest) else { return }

        guard let meta, meta.totalLength > 0 else {
            // Bug #6 fix: NEVER finish a metadata-only request when totalLength <= 0.
            let err = NSError(
                domain: "MediaCacheResourceLoader",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Unable to resolve media length"]
            )
            loadingRequest.finishLoading(with: err)
            return
        }

        if let infoReq = loadingRequest.contentInformationRequest {
            infoReq.contentType = HttpRangeUtils.uti(
                forMimeType: meta.contentType,
                fallbackExt: meta.ext
            )
            infoReq.contentLength = meta.totalLength
            infoReq.isByteRangeAccessSupported = meta.supportsRange
        }

        guard let dataReq = loadingRequest.dataRequest else {
            // Metadata-only request with valid positive totalLength.
            loadingRequest.finishLoading()
            return
        }

        // Bug #3 fix: compute endExclusive relative to requestedOffset (NOT currentOffset).
        let requestedStart = dataReq.requestedOffset
        let rawEndExclusive: Int64 = dataReq.requestsAllDataToEndOfResource
            ? meta.totalLength
            : (requestedStart + Int64(dataReq.requestedLength))
        let reqEndExclusive = min(meta.totalLength, rawEndExclusive)
        var cursor = max(requestedStart, dataReq.currentOffset)

        if cursor >= reqEndExclusive {
            loadingRequest.finishLoading()
            return
        }

        let cfg = mgr.currentConfig()
        var zeroProgressRetries = 0

        while cursor < reqEndExclusive && !isRequestCancelled(loadingRequest) {
            // Check if full file got promoted mid-stream.
            if let promoted = mgr.completeFileURL(cacheKey: cacheKey) {
                if serveSliceFromFile(
                    fileURL: promoted,
                    fileOffset: cursor,
                    length: reqEndExclusive - cursor,
                    dataReq: dataReq,
                    loadingRequest: loadingRequest
                ) {
                    cursor = reqEndExclusive
                    break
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

            guard let (chunkFileURL, availableBytes) = mgr.scheduler.waitForChunkData(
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
            ) else {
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
            }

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

            if serveSliceFromFile(
                fileURL: chunkFileURL,
                fileOffset: localStart,
                length: toRead,
                dataReq: dataReq,
                loadingRequest: loadingRequest
            ) {
                cursor += toRead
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

        if !isRequestCancelled(loadingRequest) && !loadingRequest.isFinished {
            loadingRequest.finishLoading()
        }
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

    private func serveSliceFromFile(
        fileURL: URL,
        fileOffset: Int64,
        length: Int64,
        dataReq: AVAssetResourceLoadingDataRequest,
        loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { handle.compatClose() }
        do {
            try handle.compatSeek(toOffset: UInt64(fileOffset))
            var remaining = length
            while remaining > 0 && !isRequestCancelled(loadingRequest) {
                let toRead = Int(min(remaining, 64 * 1024))
                let data = try handle.compatRead(upToCount: toRead)
                if data.isEmpty { break }
                dataReq.respond(with: data)
                remaining -= Int64(data.count)
            }
            return remaining < length || length == 0
        } catch {
            return false
        }
    }
}
