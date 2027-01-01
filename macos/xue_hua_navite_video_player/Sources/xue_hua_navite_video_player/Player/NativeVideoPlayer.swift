import AVFoundation
import Cocoa
import Foundation

/// macOS `AVPlayer` 原生播放封装：管理播放生命周期、KVO 监听、沙盒文件可读性校验、
/// 安全作用域文件授权、多线程分片缓存代理与 AirPlay 远程 URL 无缝切换。
///
/// macOS `AVPlayer` wrapper managing playback lifecycle, KVO observers, App Sandbox
/// readability checks, security-scoped file access, segmented `MediaCacheResourceLoader`
/// routing, and AirPlay remote URL handoff.
final class NativeVideoPlayer: NSObject {
    /// 打开媒体前阶段生成的代际与 URL 准备结果。
    ///
    /// Preparation state returned by `beginOpen` for asynchronous cache and readability checks.
    struct OpenPreparation {
        /// 当前打开代际编号（防并发切源竞态）。Open generation token.
        let generation: Int
        /// 已解析的媒体 URL。Resolved media URL.
        let mediaUrl: URL
        /// 是否处于活跃 AirPlay 外接播放状态。Whether AirPlay external playback is active.
        let keepCastPlayer: Bool
    }

    private let eventEmitter: (PlayerEventData) -> Void
    private let windowProvider: (() -> NSWindow?)?
    private let airPlayController = AirPlayController()
    private let snapshotService = SnapshotService()

    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var timeObserver: Any?
    private var desiredRate: Float = 1.0
    private var wantsToPlay = false
    private var waitingForRate = false
    private var playbackLikelyToKeepUp = true
    private var playbackBufferEmpty = false
    private var statusObservation: NSKeyValueObservation?
    private var presentationSizeObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var externalPlaybackObservation: NSKeyValueObservation?
    private var keepUpObservation: NSKeyValueObservation?
    private var bufferEmptyObservation: NSKeyValueObservation?
    private var loadedTimeRangesObservation: NSKeyValueObservation?
    private var resourceLoader: MediaCacheResourceLoader?
    private var didPlayToEndObserver: NSObjectProtocol?
    private var failedToPlayToEndObserver: NSObjectProtocol?
    private var wasExternalPlaybackActive = false
    private weak var hostedPlayerLayer: AVPlayerLayer?
    private var videoGravity: AVLayerVideoGravity = .resizeAspect
    private var currentUrl: String?
    private var currentCastUrl: String?
    private var currentCacheKey: String?
    private var currentHeaders: [String: String]?
    private var currentEnableCache: Bool?
    private var lastReportedBufferedMs: Int = -1
    private var openGeneration = 0
    private var securityScopedURLs = Set<URL>()

    /// 创建原生 macOS 播放器实例。
    ///
    /// Creates a macOS `NativeVideoPlayer` emitting events through `eventEmitter`.
    ///
    /// - Parameters:
    ///   - windowProvider: 获取当前宿主 `NSWindow` 的闭包（用于 AirPlay 弹窗锚点）。Host `NSWindow` provider.
    ///   - eventEmitter: 播放器事件回调闭包。Callback receiving `PlayerEventData`.
    init(
        windowProvider: (() -> NSWindow?)? = nil,
        eventEmitter: @escaping (PlayerEventData) -> Void
    ) {
        self.windowProvider = windowProvider
        self.eventEmitter = eventEmitter
        super.init()
    }

    /// 绑定 `AVPlayerLayer` 并同步当前画面填充模式与播放器实例。
    ///
    /// Attaches an `AVPlayerLayer` and binds it to the active `AVPlayer`.
    ///
    /// - Parameter layer: 目标 `AVPlayerLayer`。Target `AVPlayerLayer`.
    func attachPlayerLayer(_ layer: AVPlayerLayer) {
        hostedPlayerLayer = layer
        layer.videoGravity = videoGravity
        layer.player = player
    }

    /// 解绑 `AVPlayerLayer`。
    ///
    /// Detaches `layer` from this player.
    ///
    /// - Parameter layer: 待解绑的 `AVPlayerLayer`。Layer to detach.
    func detachPlayerLayer(_ layer: AVPlayerLayer) {
        if hostedPlayerLayer === layer { hostedPlayerLayer = nil }
        if layer.player === player { layer.player = nil }
    }

    /// 设置画面宽高比适应模式 `mode`。
    ///
    /// Sets `AVLayerVideoGravity` corresponding to `mode`.
    ///
    /// - Parameter mode: 目标适应模式。Target `NativeAspectRatioMode`.
    func setAspectRatioMode(_ mode: NativeAspectRatioMode) {
        switch mode {
        case .fill: videoGravity = .resizeAspectFill
        case .stretch: videoGravity = .resize
        case .fit: videoGravity = .resizeAspect
        }
        hostedPlayerLayer?.videoGravity = videoGravity
    }

    /// 初始化播放会话并上报初始投屏状态。
    ///
    /// Initializes the playback session and returns texture placeholder `0`.
    ///
    /// - Returns: PlatformView 占位纹理 ID `0`。Texture placeholder `0`.
    func create() -> Int64 {
        emitCastState()
        return 0
    }

    /// 在后台线程解析完整缓存文件 URL（未命中返回 `nil`）。
    ///
    /// Resolves a complete cached local file URL if caching is enabled and not AirPlay casting.
    ///
    /// - Parameters:
    ///   - mediaUrl: 目标媒体 URL。Target media URL.
    ///   - cacheKey: 可选缓存键。Optional cache key.
    ///   - enableCache: 可选单源缓存开关。Optional per-source cache flag.
    ///   - isAirPlayActive: 当前是否处于 AirPlay 投屏状态。Whether AirPlay is active.
    /// - Returns: 命中的本地完整文件 URL 或 `nil`。Complete local file URL or `nil`.
    static func resolveCompleteCacheURL(
        mediaUrl: URL,
        cacheKey: String?,
        enableCache: Bool?,
        isAirPlayActive: Bool
    ) -> URL? {
        guard !isAirPlayActive,
              let scheme = mediaUrl.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        let mgr = MediaCacheManager.shared
        let resolvedKey = (cacheKey?.isEmpty == false)
            ? cacheKey!
            : MediaCacheManager.sha1Hex(mediaUrl.absoluteString)
        let useCache = (enableCache ?? mgr.enabled)
            && mgr.maxCacheBytes > 0
            && mgr.maxSingleFileBytes > 0
            && !MediaCacheManager.isStreamingManifest(url: mediaUrl.absoluteString)
        guard useCache else { return nil }
        return mgr.completeFileURL(cacheKey: resolvedKey)
    }

    /// 准备打开新媒体源（递增代际、清理旧状态并获取安全作用域授权）。
    ///
    /// Begins opening a new media source on the main actor.
    ///
    /// - Parameters:
    ///   - url: 目标媒体 URL。Target media URL.
    ///   - castUrl: 可选投屏专用远程 URL。Optional remote cast URL.
    ///   - cacheKey: 可选缓存键。Optional cache key.
    ///   - headers: 可选自定义 HTTP 请求头。Optional custom HTTP headers.
    ///   - enableCache: 可选单源缓存开关。Optional per-source cache flag.
    /// - Returns: 准备结果 `OpenPreparation`，URL 无效返回 `nil`。Preparation state or `nil`.
    func beginOpen(
        url: String,
        castUrl: String? = nil,
        cacheKey: String? = nil,
        headers: [String: String]? = nil,
        enableCache: Bool? = nil
    ) -> OpenPreparation? {
        openGeneration += 1
        let targetOpenGen = openGeneration

        let keepCastPlayer = (player?.isExternalPlaybackActive == true)
        if keepCastPlayer {
            cleanupPlayerItemObservers()
        } else {
            cleanupPlayer()
        }
        guard targetOpenGen == openGeneration else { return nil }

        wantsToPlay = false
        currentUrl = url
        currentCastUrl = castUrl
        currentCacheKey = cacheKey
        currentHeaders = headers
        currentEnableCache = enableCache

        let targetUrlString: String
        if keepCastPlayer,
           let remoteCast = castUrl,
           remoteCast.hasPrefix("http://") || remoteCast.hasPrefix("https://")
        {
            targetUrlString = remoteCast
        } else {
            targetUrlString = url
        }

        guard let mediaUrl = PlayerConcurrencyHelpers.mediaURL(from: targetUrlString) else {
            emitError("Invalid URL: \(url)")
            return nil
        }

        if mediaUrl.isFileURL && mediaUrl.startAccessingSecurityScopedResource() {
            securityScopedURLs.insert(mediaUrl)
        }
        return OpenPreparation(
            generation: targetOpenGen,
            mediaUrl: mediaUrl,
            keepCastPlayer: keepCastPlayer
        )
    }

    /// 完成媒体源打开流程、校验本地沙盒权限并挂载 `AVPlayerItem` 与 KVO 监听。
    ///
    /// Finishes opening the prepared media URL after sandbox readability check and cache resolution.
    ///
    /// - Parameters:
    ///   - generation: 打开代际编号。Open generation token.
    ///   - mediaUrl: 目标媒体 URL。Target media URL.
    ///   - keepCastPlayer: 是否复用当前 AirPlay 播放器。Whether to reuse AirPlay player.
    ///   - isReadableFile: 本地文件是否具备读取权限。Whether local file is readable.
    ///   - preResolvedCacheURL: 后台预解析的完整缓存文件 URL。Pre-resolved complete cache URL.
    func finishOpen(
        generation: Int,
        mediaUrl: URL,
        keepCastPlayer: Bool,
        isReadableFile: Bool,
        preResolvedCacheURL: URL?
    ) {
        guard generation == openGeneration else { return }

        if mediaUrl.isFileURL, !isReadableFile {
            emitError(
                "The file couldn't be opened because you don't have permission to view it. "
                    + "On macOS App Sandbox, open files via a user-selected bookmark "
                    + "or place them in the app container (e.g. temporary directory)."
            )
            return
        }

        let (asset, loader) = Self.buildPlaybackAsset(
            mediaUrl: mediaUrl,
            cacheKey: currentCacheKey,
            headers: currentHeaders,
            enableCache: currentEnableCache,
            isAirPlayActive: keepCastPlayer,
            preResolvedCacheURL: preResolvedCacheURL,
            cacheLookupDone: true
        )
        resourceLoader = loader
        let item = AVPlayerItem(asset: asset)
        playerItem = item
        attachItemObservers(item: item)

        if keepCastPlayer, let existingPlayer = player {
            existingPlayer.replaceCurrentItem(with: item)
        } else {
            let newPlayer = AVPlayer(playerItem: item)
            newPlayer.allowsExternalPlayback = true
            player = newPlayer
            hostedPlayerLayer?.player = newPlayer
            hostedPlayerLayer?.videoGravity = videoGravity
            airPlayController.attachPlayer(newPlayer)

            let interval = CMTime(value: 1, timescale: 10)
            timeObserver = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) {
                [weak self] time in
                if let ms = self?.milliseconds(from: time) {
                    self?.emitPosition(Int64(ms))
                }
            }
            timeControlObservation = newPlayer.observe(\.timeControlStatus, options: [.new, .initial]) {
                [weak self] player, _ in
                self?.emitTimeControlStatus(player.timeControlStatus)
            }
            externalPlaybackObservation = newPlayer.observe(\.isExternalPlaybackActive, options: [.new, .initial]) {
                [weak self] player, _ in
                guard let self else { return }
                let active = player.isExternalPlaybackActive
                if !self.wasExternalPlaybackActive, active {
                    if self.resourceLoader != nil || self.currentUrl?.hasPrefix("file://") == true,
                       let remoteCast = self.currentCastUrl,
                       remoteCast.hasPrefix("http://") || remoteCast.hasPrefix("https://")
                    {
                        self.switchItemForAirPlay(
                            remoteUrl: remoteCast,
                            resumeTime: player.currentTime(),
                            shouldResume: self.wantsToPlay || player.rate > 0
                        )
                    }
                } else if self.wasExternalPlaybackActive, !active {
                    self.wantsToPlay = false
                    player.pause()
                }
                self.wasExternalPlaybackActive = active
                self.emitCastState()
            }
        }

        emitCastState()
        emitPlaying(false)
        emitBuffering(true)
    }

    /// 开始或恢复播放；若已播完则自动从 `0` 重播。
    ///
    /// Starts or resumes playback, rewinding to zero if at end of stream.
    func play() {
        guard playerItem?.status != .failed else { return }
        wantsToPlay = true
        if let item = playerItem {
            let current = CMTimeGetSeconds(player?.currentTime() ?? .zero)
            let duration = CMTimeGetSeconds(item.duration)
            if duration.isFinite, duration > 0, current >= duration - 0.05 {
                player?.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
        player?.playImmediately(atRate: desiredRate)
    }

    /// 暂停播放。
    ///
    /// Pauses playback.
    func pause() {
        wantsToPlay = false
        player?.pause()
    }

    /// 精确跳转至指定毫秒时间点 `positionMs`，并在落地完成时即时上报真实位置。
    ///
    /// Seeks accurately to `positionMs` milliseconds and immediately emits the landed position.
    ///
    /// - Parameter positionMs: 目标位置（毫秒）。Target position in milliseconds.
    func seek(positionMs: Int) {
        let time = CMTime(value: CMTimeValue(positionMs), timescale: 1000)
        player?.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) {
            [weak self] finished in
            guard let self, finished else { return }
            let landedTime = self.player?.currentTime() ?? time
            if let ms = self.milliseconds(from: landedTime) {
                self.emitPosition(Int64(ms))
            }
            if self.wantsToPlay {
                self.player?.playImmediately(atRate: self.desiredRate)
            }
        }
    }

    /// 设置音量 `volume`（`0.0..1.0`）。
    ///
    /// Sets `AVPlayer.volume`.
    ///
    /// - Parameter volume: 目标音量值。Target volume (`0.0..1.0`).
    func setVolume(volume: Float) {
        player?.volume = volume
    }

    /// 设置播放倍速 `speed`。
    ///
    /// Sets playback rate `speed`.
    ///
    /// - Parameter speed: 目标倍速。Target playback speed.
    func setSpeed(speed: Float) {
        desiredRate = speed
        guard let player else { return }
        if player.timeControlStatus == .playing || player.rate > 0 {
            player.rate = speed
        }
    }

    /// 在宿主窗口唤起系统原生 AirPlay 路由选择弹窗。
    ///
    /// Presents the native macOS AirPlay route picker popover.
    func showCastPicker() {
        airPlayController.showRoutePicker(player: player, hostWindow: windowProvider?())
    }

    /// 停止 AirPlay 投屏并恢复本地播放状态。
    ///
    /// Disconnects AirPlay external playback and returns locally.
    func stopCasting() {
        guard let player else { return }
        let currentTime = player.currentTime()
        wantsToPlay = false
        player.pause()
        if player.isExternalPlaybackActive {
            player.allowsExternalPlayback = false
            DispatchQueue.main.async { [weak self] in
                guard let self, let player = self.player else { return }
                player.allowsExternalPlayback = true
                player.seek(to: currentTime, toleranceBefore: .zero, toleranceAfter: .zero)
                self.wasExternalPlaybackActive = false
                self.emitCastState()
            }
        } else {
            emitCastState()
        }
    }

    /// 异步截取当前播放位置视频画面为 PNG `SnapshotData`。
    ///
    /// Captures the current playback frame as PNG `SnapshotData`.
    ///
    /// - Returns: PNG 编码的 `SnapshotData`。PNG-encoded `SnapshotData`.
    func takeSnapshot() async throws -> SnapshotData? {
        let (asset, playhead): (AVAsset, CMTime) = try await MainActor.run {
            guard currentUrl != nil else {
                throw PigeonError(code: "NO_MEDIA", message: "No media loaded", details: nil)
            }
            let time = player?.currentTime() ?? .zero
            if let cachedFileURL = MediaCacheManager.shared.completeFileURL(cacheKey: currentCacheKey) {
                return (AVURLAsset(url: cachedFileURL), time)
            }
            if let itemAsset = playerItem?.asset {
                return (itemAsset, time)
            }
            if let urlString = currentUrl, let mediaUrl = URL(string: urlString) {
                return (
                    MediaProbeService.makeProbeAsset(
                        mediaURL: mediaUrl,
                        cacheKey: currentCacheKey,
                        headers: currentHeaders
                    ),
                    time
                )
            }
            throw PigeonError(code: "NO_MEDIA", message: "No media loaded", details: nil)
        }
        return try await snapshotService.capture(asset: asset, at: playhead)
    }

    /// 释放播放器、KVO 监听、资源加载器、安全作用域权限与 AirPlay 控制器。
    ///
    /// Disposes `AVPlayer`, KVO observers, `MediaCacheResourceLoader`, security-scoped URLs, and AirPlay.
    func dispose() {
        openGeneration += 1
        snapshotService.cancelAll()
        cleanupPlayer()
        airPlayController.dispose()
        currentUrl = nil
        currentCastUrl = nil
        currentCacheKey = nil
        currentHeaders = nil
        currentEnableCache = nil
    }

    // MARK: - Private Helpers

    private static func buildPlaybackAsset(
        mediaUrl: URL,
        cacheKey: String?,
        headers: [String: String]?,
        enableCache: Bool?,
        isAirPlayActive: Bool,
        preResolvedCacheURL: URL? = nil,
        cacheLookupDone: Bool = false
    ) -> (AVURLAsset, MediaCacheResourceLoader?) {
        let scheme = mediaUrl.scheme?.lowercased() ?? ""
        if scheme == "http" || scheme == "https" {
            let mgr = MediaCacheManager.shared
            let resolvedKey = (cacheKey?.isEmpty == false)
                ? cacheKey!
                : MediaCacheManager.sha1Hex(mediaUrl.absoluteString)
            let useCache = (enableCache ?? mgr.enabled)
                && mgr.maxCacheBytes > 0
                && mgr.maxSingleFileBytes > 0
                && !MediaCacheManager.isStreamingManifest(url: mediaUrl.absoluteString)

            if !isAirPlayActive, useCache {
                if let localFileURL = preResolvedCacheURL
                    ?? (cacheLookupDone ? nil : mgr.completeFileURL(cacheKey: resolvedKey))
                {
                    return (AVURLAsset(url: localFileURL), nil)
                }
                if let customURL = MediaCacheResourceLoader.makeCustomSchemeURL(from: mediaUrl) {
                    let loader = MediaCacheResourceLoader(
                        originalURL: mediaUrl,
                        cacheKey: resolvedKey,
                        headers: headers
                    )
                    let asset = AVURLAsset(url: customURL)
                    asset.resourceLoader.setDelegate(loader, queue: loader.loaderQueue)
                    return (asset, loader)
                }
            }

            let merged = HttpRangeUtils.mergeHeaders(
                defaultHeaders: mgr.currentConfig().defaultHeaders,
                sourceHeaders: headers
            )
            return (AVURLAsset(url: mediaUrl, options: ["AVURLAssetHTTPHeaderFieldsKey": merged]), nil)
        }
        return (AVURLAsset(url: mediaUrl), nil)
    }

    private func switchItemForAirPlay(remoteUrl: String, resumeTime: CMTime, shouldResume: Bool) {
        guard let existingPlayer = player, let url = URL(string: remoteUrl) else { return }
        cleanupPlayerItemObservers()
        let (asset, _) = Self.buildPlaybackAsset(
            mediaUrl: url,
            cacheKey: currentCacheKey,
            headers: currentHeaders,
            enableCache: false,
            isAirPlayActive: true
        )
        let item = AVPlayerItem(asset: asset)
        playerItem = item
        attachItemObservers(item: item)
        existingPlayer.replaceCurrentItem(with: item)
        let seconds = CMTimeGetSeconds(resumeTime)
        if seconds.isFinite, seconds > 0 {
            existingPlayer.seek(to: resumeTime, toleranceBefore: .zero, toleranceAfter: .zero) {
                [weak self] _ in
                guard let self, shouldResume else { return }
                self.player?.playImmediately(atRate: self.desiredRate)
            }
        } else if shouldResume {
            existingPlayer.playImmediately(atRate: desiredRate)
        }
    }

    private func attachItemObservers(item: AVPlayerItem) {
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard let self else { return }
            switch item.status {
            case .readyToPlay:
                if let durationMs = self.milliseconds(from: item.duration) {
                    self.emitDuration(Int64(durationMs))
                    if (item.asset as? AVURLAsset)?.url.isFileURL == true {
                        self.lastReportedBufferedMs = durationMs
                        self.emitBuffered(Int64(durationMs))
                    }
                }
                self.publishBufferedRanges(item: item)
                self.publishBuffering()
            case .failed:
                self.emitError(item.error?.localizedDescription ?? "Unknown error")
            default:
                break
            }
        }

        let reportSize: (CGSize) -> Void = { [weak self] size in
            guard size.width > 0, size.height > 0 else { return }
            self?.emitVideoSize(width: Double(size.width), height: Double(size.height))
        }
        if item.presentationSize.width > 0, item.presentationSize.height > 0 {
            reportSize(item.presentationSize)
        }
        presentationSizeObservation = item.observe(\.presentationSize, options: [.new, .initial]) {
            item, _ in
            reportSize(item.presentationSize)
        }
        loadedTimeRangesObservation = item.observe(\.loadedTimeRanges, options: [.new, .initial]) {
            [weak self] item, _ in
            self?.publishBufferedRanges(item: item)
        }
        keepUpObservation = item.observe(\.isPlaybackLikelyToKeepUp, options: [.new, .initial]) {
            [weak self] item, _ in
            self?.playbackLikelyToKeepUp = item.isPlaybackLikelyToKeepUp
            self?.publishBuffering()
        }
        bufferEmptyObservation = item.observe(\.isPlaybackBufferEmpty, options: [.new, .initial]) {
            [weak self] item, _ in
            self?.playbackBufferEmpty = item.isPlaybackBufferEmpty
            self?.publishBuffering()
        }
        didPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            self?.wantsToPlay = false
            self?.emitPlaying(false)
            self?.emitCompleted()
        }
        failedToPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.wantsToPlay = false
            self?.emitError(error?.localizedDescription ?? "Unknown error")
        }
    }

    private func publishBufferedRanges(item: AVPlayerItem) {
        var maxEndSeconds: Double = 0
        for value in item.loadedTimeRanges {
            let end = CMTimeGetSeconds(CMTimeRangeGetEnd(value.timeRangeValue))
            if end.isFinite, end > maxEndSeconds { maxEndSeconds = end }
        }
        guard maxEndSeconds > 0 else { return }
        let ms = Int((maxEndSeconds * 1000).rounded())
        if ms != lastReportedBufferedMs {
            lastReportedBufferedMs = ms
            emitBuffered(Int64(ms))
        }
    }

    private func emitCastState() {
        if player?.isExternalPlaybackActive == true {
            eventEmitter(
                PlayerEventData(
                    kind: .castState,
                    castState: .connected,
                    castDeviceName: "AirPlay"
                )
            )
        } else {
            eventEmitter(PlayerEventData(kind: .castState, castState: .notConnected))
        }
    }

    private func emitPosition(_ ms: Int64) { eventEmitter(PlayerEventData(kind: .position, intValue: ms)) }
    private func emitBuffered(_ ms: Int64) { eventEmitter(PlayerEventData(kind: .buffered, intValue: ms)) }
    private func emitDuration(_ ms: Int64) { eventEmitter(PlayerEventData(kind: .duration, intValue: ms)) }
    private func emitPlaying(_ playing: Bool) { eventEmitter(PlayerEventData(kind: .playing, boolValue: playing)) }
    private func emitBuffering(_ buffering: Bool) { eventEmitter(PlayerEventData(kind: .buffering, boolValue: buffering)) }
    private func emitError(_ msg: String) { eventEmitter(PlayerEventData(kind: .error, message: msg)) }
    private func emitCompleted() { eventEmitter(PlayerEventData(kind: .completed)) }
    private func emitVideoSize(width: Double, height: Double) {
        eventEmitter(PlayerEventData(kind: .videoSize, width: width, height: height))
    }

    private func milliseconds(from time: CMTime) -> Int? {
        let seconds = CMTimeGetSeconds(time)
        guard seconds.isFinite, seconds >= 0 else { return nil }
        return Int((seconds * 1000).rounded())
    }

    private func emitTimeControlStatus(_ status: AVPlayer.TimeControlStatus) {
        switch status {
        case .playing:
            waitingForRate = false
            emitPlaying(true)
            publishBuffering()
        case .waitingToPlayAtSpecifiedRate:
            waitingForRate = true
            if wantsToPlay { emitPlaying(true) }
            publishBuffering()
        case .paused:
            waitingForRate = false
            emitPlaying(false)
            publishBuffering()
        @unknown default:
            break
        }
    }

    private func publishBuffering() {
        let buffering = waitingForRate || !playbackLikelyToKeepUp || playbackBufferEmpty
        if !wantsToPlay, !waitingForRate {
            emitBuffering(false)
            return
        }
        emitBuffering(buffering)
    }

    private func stopSecurityScopedAccess() {
        for url in securityScopedURLs { url.stopAccessingSecurityScopedResource() }
        securityScopedURLs.removeAll()
    }

    private func cleanupPlayerItemObservers() {
        if let observer = didPlayToEndObserver {
            NotificationCenter.default.removeObserver(observer)
            didPlayToEndObserver = nil
        }
        if let observer = failedToPlayToEndObserver {
            NotificationCenter.default.removeObserver(observer)
            failedToPlayToEndObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
        presentationSizeObservation?.invalidate()
        presentationSizeObservation = nil
        loadedTimeRangesObservation?.invalidate()
        loadedTimeRangesObservation = nil
        keepUpObservation?.invalidate()
        keepUpObservation = nil
        bufferEmptyObservation?.invalidate()
        bufferEmptyObservation = nil
        resourceLoader?.invalidate()
        resourceLoader = nil
        lastReportedBufferedMs = -1
        waitingForRate = false
        playbackLikelyToKeepUp = true
        playbackBufferEmpty = false
        playerItem = nil
    }

    private func cleanupPlayer() {
        stopSecurityScopedAccess()
        if let observer = timeObserver {
            player?.removeTimeObserver(observer)
            timeObserver = nil
        }
        cleanupPlayerItemObservers()
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        externalPlaybackObservation?.invalidate()
        externalPlaybackObservation = nil
        wasExternalPlaybackActive = false
        hostedPlayerLayer?.player = nil
        airPlayController.attachPlayer(nil)
        player?.pause()
        player = nil
    }
}
