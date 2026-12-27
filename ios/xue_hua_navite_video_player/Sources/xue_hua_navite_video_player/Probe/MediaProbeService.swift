import AVFoundation
import Foundation

/// iOS 媒体离线/在线探测服务：提供不起播时长探测与非黑候选封面帧抽取。
///
/// iOS media probing service for async duration lookup and non-black cover
/// candidate extraction via `AVURLAsset` and `AVAssetImageGenerator`.
enum MediaProbeService {
    /// 构建用于探测或抽帧的 `AVURLAsset`（优先命中完整本地缓存文件，网络流合并默认与单源 HTTP 头）。
    ///
    /// Builds an `AVURLAsset` for probing, preferring complete cached files and applying
    /// merged default and per-source HTTP headers for network streams.
    ///
    /// - Parameters:
    ///   - mediaURL: 目标媒体 URL。Target media URL.
    ///   - cacheKey: 可选 40 位 SHA-1 缓存键。Optional SHA-1 cache key.
    ///   - headers: 可选自定义 HTTP 请求头。Optional custom HTTP headers.
    /// - Returns: 配置完成的 `AVURLAsset`。Configured `AVURLAsset`.
    static func makeProbeAsset(
        mediaURL: URL,
        cacheKey: String?,
        headers: [String: String]?
    ) -> AVURLAsset {
        if let key = cacheKey, !key.isEmpty,
           let cachedURL = MediaCacheManager.shared.completeFileURL(cacheKey: key)
        {
            return AVURLAsset(url: cachedURL)
        }
        if let scheme = mediaURL.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            let merged = HttpRangeUtils.mergeHeaders(
                defaultHeaders: MediaCacheManager.shared.currentConfig().defaultHeaders,
                sourceHeaders: headers
            )
            return AVURLAsset(url: mediaURL, options: ["AVURLAssetHTTPHeaderFieldsKey": merged])
        }
        return AVURLAsset(url: mediaURL)
    }

    /// 异步探测媒体总时长（毫秒），失败或超时返回 `nil`。
    ///
    /// Probes total media duration in milliseconds, returning `nil` on failure or timeout.
    ///
    /// - Parameters:
    ///   - url: 目标媒体 URL 或本地路径。Target media URL or path.
    ///   - timeoutMs: 超时时长（毫秒）。Timeout in milliseconds.
    ///   - cacheKey: 可选缓存键。Optional cache key.
    ///   - headers: 可选自定义 HTTP 请求头。Optional custom HTTP headers.
    /// - Returns: 媒体总时长（毫秒），失败返回 `nil`。Total duration in ms or `nil`.
    static func getDuration(
        url: String,
        timeoutMs: Int,
        cacheKey: String? = nil,
        headers: [String: String]? = nil
    ) async -> Int64? {
        guard let mediaURL = PlayerConcurrencyHelpers.mediaURL(from: url) else {
            return nil
        }
        let asset = makeProbeAsset(mediaURL: mediaURL, cacheKey: cacheKey, headers: headers)
        guard let seconds = await loadDurationSeconds(asset: asset, timeoutMs: timeoutMs) else {
            return nil
        }
        return Int64((seconds * 1000).rounded())
    }

    /// 异步从媒体中抽取若干非黑候选封面帧并按平均亮度降序返回。
    ///
    /// Extracts up to `count` non-black candidate cover frames sorted by descending brightness.
    ///
    /// - Parameters:
    ///   - url: 目标媒体 URL 或本地路径。Target media URL or path.
    ///   - count: 期望返回的封面帧数量。Desired number of cover frames.
    ///   - candidates: 内部采样的候选帧总数。Total candidate timestamps to sample.
    ///   - minBrightness: 过滤暗帧的最小亮度阈值（`0.0..1.0`）。Minimum brightness threshold.
    ///   - outputDir: 封面 PNG 输出目录路径。Output directory for extracted PNGs.
    ///   - cacheKey: 可选缓存键。Optional cache key.
    ///   - headers: 可选自定义 HTTP 请求头。Optional custom HTTP headers.
    /// - Returns: 按亮度降序排列的 `CoverFrameData` 数组。Sorted array of `CoverFrameData`.
    static func extractCovers(
        url: String,
        count: Int,
        candidates: Int,
        minBrightness: Double,
        outputDir: String,
        cacheKey: String? = nil,
        headers: [String: String]? = nil
    ) async -> [CoverFrameData] {
        guard count > 0, let mediaURL = PlayerConcurrencyHelpers.mediaURL(from: url) else {
            return []
        }
        let asset = makeProbeAsset(mediaURL: mediaURL, cacheKey: cacheKey, headers: headers)
        guard let durationSeconds = await loadDurationSeconds(asset: asset, timeoutMs: 15_000) else {
            return []
        }

        try? FileManager.default.createDirectory(
            atPath: outputDir,
            withIntermediateDirectories: true,
            attributes: nil
        )

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        generator.maximumSize = CGSize(width: 1280, height: 720)

        let lower = durationSeconds * 0.05
        let upper = durationSeconds * 0.95
        let span = max(upper - lower, 0.1)
        let n = max(candidates, count)
        var cmTimes: [CMTime] = []
        cmTimes.reserveCapacity(n)
        for i in 0..<n {
            let t = lower + span * (Double(i) + 0.5) / Double(n)
            cmTimes.append(CMTime(seconds: t, preferredTimescale: 600))
        }
        guard !cmTimes.isEmpty else { return [] }

        if #available(iOS 16.0, macOS 13.0, *) {
            var frames: [CoverFrameData] = []
            for await result in generator.images(for: cmTimes) {
                if case let .success(requestedTime, cg, _) = result {
                    let brightness = ImageUtils.averageBrightness(cgImage: cg)
                    if brightness >= minBrightness {
                        let ms = Int64(CMTimeGetSeconds(requestedTime) * 1000)
                        let name = "cover-\(abs(url.hashValue))-\(ms).png"
                        let outPath = (outputDir as NSString).appendingPathComponent(name)
                        if ImageUtils.writePNG(cgImage: cg, to: outPath) {
                            frames.append(
                                CoverFrameData(
                                    path: outPath,
                                    positionMs: ms,
                                    brightness: brightness
                                )
                            )
                        }
                    }
                }
            }
            ImageUtils.trimCoverCache(in: outputDir)
            let sorted = frames.sorted { $0.brightness > $1.brightness }
            return Array(sorted.prefix(count))
        } else {
            let times = cmTimes.map { NSValue(time: $0) }
            return await withCheckedContinuation { continuation in
                let lock = NSLock()
                var remaining = times.count
                var frames: [CoverFrameData] = []
                generator.generateCGImagesAsynchronously(forTimes: times) {
                    requestedTime, cgImage, _, status, _ in
                    var captured: CoverFrameData?
                    if status == .succeeded, let cg = cgImage {
                        let brightness = ImageUtils.averageBrightness(cgImage: cg)
                        if brightness >= minBrightness {
                            let ms = Int64(CMTimeGetSeconds(requestedTime) * 1000)
                            let name = "cover-\(abs(url.hashValue))-\(ms).png"
                            let outPath = (outputDir as NSString).appendingPathComponent(name)
                            if ImageUtils.writePNG(cgImage: cg, to: outPath) {
                                captured = CoverFrameData(
                                    path: outPath,
                                    positionMs: ms,
                                    brightness: brightness
                                )
                            }
                        }
                    }

                    lock.lock()
                    if let captured { frames.append(captured) }
                    remaining -= 1
                    let done = (remaining == 0)
                    let snapshot = done ? frames : []
                    lock.unlock()

                    if done {
                        ImageUtils.trimCoverCache(in: outputDir)
                        let sorted = snapshot.sorted { $0.brightness > $1.brightness }
                        continuation.resume(returning: Array(sorted.prefix(count)))
                    }
                }
            }
        }
    }

    /// 异步加载 `AVURLAsset` 的媒体总时长（秒），带严格超时保护。
    ///
    /// Asynchronously loads `duration` in seconds from `asset` with a timeout guard.
    ///
    /// - Parameters:
    ///   - asset: 目标 `AVURLAsset`。Target `AVURLAsset`.
    ///   - timeoutMs: 超时时长（毫秒）。Timeout in milliseconds.
    /// - Returns: 有效正时长（秒）或 `nil`。Positive duration in seconds or `nil`.
    static func loadDurationSeconds(asset: AVURLAsset, timeoutMs: Int) async -> Double? {
        let timeoutNs = UInt64(max(timeoutMs, 1)) * 1_000_000
        if #available(iOS 16.0, macOS 13.0, *) {
            let assetBox = WeakBox(asset)
            let timeoutTask = Task {
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard !Task.isCancelled else { return }
                assetBox.value?.cancelLoading()
            }
            defer { timeoutTask.cancel() }
            guard let duration = try? await asset.load(.duration) else {
                return nil
            }
            let seconds = CMTimeGetSeconds(duration)
            guard seconds.isFinite, seconds > 0 else {
                return nil
            }
            return seconds
        } else {
            return await withCheckedContinuation { continuation in
                let gate = OneShotGate()
                var timeoutTask: Task<Void, Never>?

                func finish(with value: Double?) {
                    if gate.tryEnter() {
                        timeoutTask?.cancel()
                        continuation.resume(returning: value)
                    }
                }

                timeoutTask = Task {
                    try? await Task.sleep(nanoseconds: timeoutNs)
                    guard !Task.isCancelled else { return }
                    asset.cancelLoading()
                    finish(with: nil)
                }

                asset.loadValuesAsynchronously(forKeys: ["duration"]) {
                    var error: NSError?
                    let status = asset.statusOfValue(forKey: "duration", error: &error)
                    guard status == .loaded else {
                        finish(with: nil)
                        return
                    }
                    let seconds = CMTimeGetSeconds(asset.duration)
                    guard seconds.isFinite, seconds > 0 else {
                        finish(with: nil)
                        return
                    }
                    finish(with: seconds)
                }
            }
        }
    }
}
