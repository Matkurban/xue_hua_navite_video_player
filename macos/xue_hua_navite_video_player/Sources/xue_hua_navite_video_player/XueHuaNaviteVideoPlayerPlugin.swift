import Cocoa
import FlutterMacOS
import Foundation

/// macOS 插件主协调入口类：实现 `FlutterPlugin` 与 `PlayerHostApi`，
/// 将播放、多线程分片缓存、探测、显示器亮度与原生窗口全屏委托给各模块化子组件。
///
/// Thin macOS plugin coordinator implementing `FlutterPlugin` and `PlayerHostApi`,
/// delegating playback, multi-threaded segmented caching, probing, display brightness,
/// and native window fullscreen management to modular subdirectories.
public class XueHuaNaviteVideoPlayerPlugin: NSObject, FlutterPlugin, PlayerHostApi {
    private var registrar: FlutterPluginRegistrar?
    private var videoPlayer: NativeVideoPlayer?
    private let eventPump = PlayerEventPump()
    private let brightnessController = DisplayBrightnessController()
    private let fullscreenController = WindowFullscreenController()

    deinit {
        cleanupLifecycle()
    }

    /// Flutter macOS 插件注册入口。
    ///
    /// Registers the macOS plugin, Pigeon host API, fullscreen observer, and `PlatformView` factory.
    ///
    /// - Parameter registrar: Flutter macOS 插件注册器。Flutter macOS plugin registrar.
    public static func register(with registrar: FlutterPluginRegistrar) {
        let instance = XueHuaNaviteVideoPlayerPlugin()
        instance.registrar = registrar
        registrar.publish(instance)
        instance.eventPump.start(registrar: registrar)

        MediaCacheManager.shared.setProgressListener { [weak instance] progress in
            instance?.eventPump.enqueueCacheProgress(progress)
        }

        let player = NativeVideoPlayer(
            windowProvider: { [weak instance] in instance?.hostWindow() },
            eventEmitter: { [weak instance] event in
                instance?.eventPump.enqueuePlayerEvent(event)
            }
        )
        instance.videoPlayer = player
        PlayerHostApiSetup.register(api: instance, registrar: registrar)

        registrar.register(
            PlayerPlatformViewFactory(
                playerProvider: { [weak instance] in instance?.videoPlayer }
            ),
            withId: kPlayerPlatformViewType
        )
        instance.fullscreenController.startObserving(
            windowProvider: { [weak instance] in instance?.hostWindow() },
            onChange: { [weak instance] isFullscreen in
                instance?.eventPump.enqueueWindowFullscreen(isFullscreen)
            }
        )
    }

    /// 从 Flutter 引擎解绑时清理全部监听、事件泵与原生播放器资源。
    ///
    /// Detaches from the Flutter engine and cleans up all native resources.
    ///
    /// - Parameter registrar: Flutter macOS 插件注册器。Flutter macOS plugin registrar.
    public func detachFromEngine(for registrar: FlutterPluginRegistrar) {
        MediaCacheManager.shared.setProgressListener(nil)
        PlayerHostApiSetup.unregister(api: self, registrar: registrar)
        cleanupLifecycle()
        self.registrar = nil
    }

    private func cleanupLifecycle() {
        let fallbackWindow = Thread.isMainThread ? hostWindow() : registrar?.view?.window
        fullscreenController.restore(fallbackWindow: fallbackWindow)
        fullscreenController.stopObserving()
        brightnessController.restore()
        videoPlayer?.dispose()
        eventPump.stop()
    }

    private func hostWindow() -> NSWindow? {
        registrar?.view?.window ?? NSApp.keyWindow ?? NSApp.mainWindow
    }

    private func requirePlayer() throws -> NativeVideoPlayer {
        guard let player = videoPlayer else {
            throw PigeonError(code: "NO_PLAYER", message: "Player not initialized", details: nil)
        }
        return player
    }

    // MARK: - PlayerHostApi

    func create() async throws -> Int64 {
        let player = try requirePlayer()
        return await MainActor.run { player.create() }
    }

    func open(request: OpenMediaRequest) async throws {
        let player = try requirePlayer()
        let normalizedHeaders = PlayerConcurrencyHelpers.normalizeHeaders(request.headers)
        let prep = await MainActor.run {
            player.beginOpen(
                url: request.url,
                castUrl: request.castUrl,
                cacheKey: request.cacheKey,
                headers: normalizedHeaders,
                enableCache: request.enableCache
            )
        }
        guard let prep else { return }

        let (isReadableFile, cachedFileURL): (Bool, URL?) = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let readable = !prep.mediaUrl.isFileURL
                    || FileManager.default.isReadableFile(atPath: prep.mediaUrl.path)
                let resolved = readable
                    ? NativeVideoPlayer.resolveCompleteCacheURL(
                        mediaUrl: prep.mediaUrl,
                        cacheKey: request.cacheKey,
                        enableCache: request.enableCache,
                        isAirPlayActive: prep.keepCastPlayer
                    )
                    : nil
                continuation.resume(returning: (readable, resolved))
            }
        }

        await MainActor.run {
            player.finishOpen(
                generation: prep.generation,
                mediaUrl: prep.mediaUrl,
                keepCastPlayer: prep.keepCastPlayer,
                isReadableFile: isReadableFile,
                preResolvedCacheURL: cachedFileURL
            )
        }
    }

    func play() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.play() }
    }

    func pause() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.pause() }
    }

    func seek(positionMs: Int64) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.seek(positionMs: Int(positionMs)) }
    }

    func setVolume(volume: Double) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.setVolume(volume: Float(volume)) }
    }

    func setSpeed(speed: Double) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.setSpeed(speed: Float(speed)) }
    }

    func setAspectRatioMode(mode: NativeAspectRatioMode) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.setAspectRatioMode(mode) }
    }

    func setVideoViewSize(width _: Double, height _: Double, devicePixelRatio _: Double) throws {
        // AVPlayerLayer PlatformView auto-resizes via layout().
    }

    func showCastPicker() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.showCastPicker() }
    }

    func stopCasting() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.stopCasting() }
    }

    func dispose() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { [weak self] in
            self?.brightnessController.restore()
            player.dispose()
        }
    }

    func getBrightness() throws -> Double {
        brightnessController.getBrightness()
    }

    func setBrightness(value: Double) throws {
        brightnessController.setBrightness(value)
    }

    func setWindowFullscreen(value: Bool) throws {
        PlayerConcurrencyHelpers.runOnMainThread { [weak self] in
            guard let self else { return }
            self.fullscreenController.setFullscreen(value, window: self.hostWindow())
        }
    }

    func takeSnapshot() async throws -> SnapshotData? {
        let player = try requirePlayer()
        return try await player.takeSnapshot()
    }

    func getDuration(request: DurationProbeRequest) async throws -> Int64? {
        let headers = PlayerConcurrencyHelpers.normalizeHeaders(request.headers)
        return await MediaProbeService.getDuration(
            url: request.url,
            timeoutMs: Int(request.timeoutMs),
            cacheKey: request.cacheKey,
            headers: headers
        )
    }

    func extractCovers(request: CoverExtractRequest) async throws -> [CoverFrameData] {
        let headers = PlayerConcurrencyHelpers.normalizeHeaders(request.headers)
        let outputDir = request.outputDir.isEmpty ? NSTemporaryDirectory() : request.outputDir
        return await MediaProbeService.extractCovers(
            url: request.url,
            count: Int(request.count),
            candidates: Int(request.candidates),
            minBrightness: request.minBrightness,
            outputDir: outputDir,
            cacheKey: request.cacheKey,
            headers: headers
        )
    }

    func configureCache(request: CacheConfigRequest) async throws {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                MediaCacheManager.shared.configure(request: request)
                continuation.resume()
            }
        }
    }

    func precache(request: PrecacheRequest) async throws {
        guard !request.url.isEmpty else { return }
        await withCheckedContinuation { continuation in
            let gate = OneShotGate()
            MediaCacheManager.shared.precache(request: request) {
                if gate.tryEnter() {
                    continuation.resume()
                }
            }
        }
    }

    func cancelPrecache(cacheKey: String) throws {
        MediaCacheManager.shared.cancelPrecache(cacheKey: cacheKey)
    }

    func cancelAllPrecaches() throws {
        MediaCacheManager.shared.cancelAllPrecaches()
    }

    func isCached(request: CacheEntryRequest) async throws -> Bool {
        let rawKey = (request.cacheKey?.isEmpty == false)
            ? request.cacheKey!
            : MediaCacheManager.sha1Hex(request.url)
        guard !rawKey.isEmpty else { return false }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: MediaCacheManager.shared.isCached(
                        cacheKey: rawKey,
                        cacheDir: request.cacheDir
                    )
                )
            }
        }
    }

    func getCacheStatus(request: CacheEntryRequest) async throws -> CacheStatusData {
        let rawKey = (request.cacheKey?.isEmpty == false)
            ? request.cacheKey!
            : MediaCacheManager.sha1Hex(request.url)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: MediaCacheManager.shared.getCacheStatus(
                        cacheKey: rawKey,
                        cacheDir: request.cacheDir
                    )
                )
            }
        }
    }

    func getCacheSize(cacheDir: String?) async throws -> Int64 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: MediaCacheManager.shared.getCacheSizeSync(cacheDir: cacheDir)
                )
            }
        }
    }

    func removeCache(request: CacheEntryRequest) async throws {
        let rawKey = (request.cacheKey?.isEmpty == false)
            ? request.cacheKey!
            : MediaCacheManager.sha1Hex(request.url)
        guard !rawKey.isEmpty else { return }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                MediaCacheManager.shared.removeCacheSync(
                    cacheKey: rawKey,
                    cacheDir: request.cacheDir
                )
                continuation.resume()
            }
        }
    }

    func clearCache(cacheDir: String?) async throws {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                MediaCacheManager.shared.clearCacheSync(cacheDir: cacheDir)
                continuation.resume()
            }
        }
    }

    func clearExpiredCache(cacheDir: String?) async throws -> Int64 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: MediaCacheManager.shared.clearExpiredCacheSync(cacheDir: cacheDir)
                )
            }
        }
    }

    func pinCacheKey(cacheKey: String) throws {
        MediaCacheManager.shared.pin(cacheKey)
    }

    func unpinCacheKey(cacheKey: String) throws {
        MediaCacheManager.shared.unpin(cacheKey)
    }
}
