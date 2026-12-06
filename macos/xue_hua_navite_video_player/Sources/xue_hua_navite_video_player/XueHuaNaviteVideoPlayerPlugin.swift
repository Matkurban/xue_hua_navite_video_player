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

    /// 初始化原生播放器并返回纹理/视图标识。
    ///
    /// Initializes the native player and returns its texture/view identifier.
    ///
    /// - Returns: 播放器纹理或视图标识。Texture or view identifier.
    func create() async throws -> Int64 {
        let player = try requirePlayer()
        return await MainActor.run { player.create() }
    }

    /// 打开指定视频源，在后台检查本地文件可读性并预解析完整本地缓存后再交由主线程挂载播放。
    ///
    /// Opens the requested media source, verifying local file readability and pre-resolving any
    /// complete local cache on a background queue before attaching playback on the main actor.
    ///
    /// - Parameter request: 打开媒体请求参数。Media open request payload.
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

    /// 开始或恢复播放。
    ///
    /// Starts or resumes playback.
    func play() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.play() }
    }

    /// 暂停播放。
    ///
    /// Pauses playback.
    func pause() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.pause() }
    }

    /// 跳转至指定播放位置。
    ///
    /// Seeks playback to the target position.
    ///
    /// - Parameter positionMs: 目标播放时间（毫秒）。Target playback position in milliseconds.
    func seek(positionMs: Int64) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.seek(positionMs: Int(positionMs)) }
    }

    /// 设置播放音量。
    ///
    /// Sets the playback volume.
    ///
    /// - Parameter volume: 归一化音量（`0.0..1.0`）。Normalized volume in `[0.0, 1.0]`.
    func setVolume(volume: Double) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.setVolume(volume: Float(volume)) }
    }

    /// 设置倍速播放速率。
    ///
    /// Sets the playback speed multiplier.
    ///
    /// - Parameter speed: 播放倍率（如 `1.0`、`1.5`、`2.0`）。Playback rate multiplier.
    func setSpeed(speed: Double) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.setSpeed(speed: Float(speed)) }
    }

    /// 设置原生画面比例缩放模式。
    ///
    /// Sets the native aspect ratio / video gravity mode.
    ///
    /// - Parameter mode: 目标画面比例模式。Target aspect ratio mode.
    func setAspectRatioMode(mode: NativeAspectRatioMode) throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.setAspectRatioMode(mode) }
    }

    /// 更新视频渲染视口尺寸（macOS 端由 `AVPlayerLayer` 布局自动适配）。
    ///
    /// Updates the video viewport size (no-op on macOS because `AVPlayerLayer` auto-resizes in `layout()`).
    ///
    /// - Parameters:
    ///   - width: 逻辑宽度（像素）。Logical viewport width.
    ///   - height: 逻辑高度（像素）。Logical viewport height.
    ///   - devicePixelRatio: 设备像素比。Device pixel ratio.
    func setVideoViewSize(width _: Double, height _: Double, devicePixelRatio _: Double) throws {
        // AVPlayerLayer PlatformView auto-resizes via layout().
    }

    /// 弹出系统 AirPlay 投屏设备选择器。
    ///
    /// Presents the system AirPlay route picker.
    func showCastPicker() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.showCastPicker() }
    }

    /// 停止当前投屏并切回本地播放。
    ///
    /// Stops active casting and switches back to local playback.
    func stopCasting() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { player.stopCasting() }
    }

    /// 释放原生播放器资源并恢复显示器亮度。
    ///
    /// Disposes the native player and restores display brightness.
    func dispose() throws {
        let player = try requirePlayer()
        PlayerConcurrencyHelpers.runOnMainThread { [weak self] in
            self?.brightnessController.restore()
            player.dispose()
        }
    }

    /// 获取当前显示器亮度（`0.0..1.0`）。
    ///
    /// Returns the current display brightness in `[0.0, 1.0]`.
    ///
    /// - Returns: 当前归一化亮度值。Current normalized brightness.
    func getBrightness() throws -> Double {
        brightnessController.getBrightness()
    }

    /// 设置当前显示器亮度（`0.0..1.0`）。
    ///
    /// Sets the display brightness in `[0.0, 1.0]`.
    ///
    /// - Parameter value: 目标归一化亮度值。Target normalized brightness.
    func setBrightness(value: Double) throws {
        brightnessController.setBrightness(value)
    }

    /// 切换宿主 `NSWindow` 原生全屏状态。
    ///
    /// Toggles native fullscreen mode on the host `NSWindow`.
    ///
    /// - Parameter value: 是否进入全屏。Whether fullscreen should be enabled.
    func setWindowFullscreen(value: Bool) throws {
        PlayerConcurrencyHelpers.runOnMainThread { [weak self] in
            guard let self else { return }
            self.fullscreenController.setFullscreen(value, window: self.hostWindow())
        }
    }

    /// 抓取当前播放画面截图。
    ///
    /// Captures a snapshot of the current video frame.
    ///
    /// - Returns: 截图 PNG 数据与尺寸，失败时返回 `nil`。Snapshot payload or `nil`.
    func takeSnapshot() async throws -> SnapshotData? {
        let player = try requirePlayer()
        return try await player.takeSnapshot()
    }

    /// 探测指定媒体源的时长（毫秒）。
    ///
    /// Probes the total duration (in milliseconds) of a media source.
    ///
    /// - Parameter request: 时长探测请求。Duration probe request.
    /// - Returns: 媒体时长（毫秒），不可用时返回 `nil`。Duration in milliseconds, or `nil`.
    func getDuration(request: DurationProbeRequest) async throws -> Int64? {
        let headers = PlayerConcurrencyHelpers.normalizeHeaders(request.headers)
        return await MediaProbeService.getDuration(
            url: request.url,
            timeoutMs: Int(request.timeoutMs),
            cacheKey: request.cacheKey,
            headers: headers
        )
    }

    /// 从指定媒体源批量提取高质量封面候选帧。
    ///
    /// Extracts high-quality cover frame candidates from a media source.
    ///
    /// - Parameter request: 封面提取请求。Cover extraction request.
    /// - Returns: 提取出的封面帧列表。Extracted cover frames.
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

    /// 应用全局缓存引擎配置。
    ///
    /// Applies global cache engine configuration on a background queue.
    ///
    /// - Parameter request: 缓存配置请求。Cache configuration request.
    func configureCache(request: CacheConfigRequest) async throws {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                MediaCacheManager.shared.configure(request: request)
                continuation.resume()
            }
        }
    }

    /// 启动或续传指定视频源的多线程分片预缓存任务。
    ///
    /// Starts or resumes a multi-threaded segmented precache task for the requested URL.
    ///
    /// - Parameter request: 预缓存请求。Precache request.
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

    /// 取消指定 `cacheKey` 对应的活跃或排队预缓存任务。
    ///
    /// Cancels an active or queued precache task by `cacheKey`.
    ///
    /// - Parameter cacheKey: 缓存键。Cache key to cancel.
    func cancelPrecache(cacheKey: String) throws {
        MediaCacheManager.shared.cancelPrecache(cacheKey: cacheKey)
    }

    /// 取消全部活跃与排队中的预缓存任务。
    ///
    /// Cancels all active and queued precache tasks.
    func cancelAllPrecaches() throws {
        MediaCacheManager.shared.cancelAllPrecaches()
    }

    /// 检查指定视频是否已有完整本地缓存。
    ///
    /// Checks whether a complete local cache file exists for the requested entry.
    ///
    /// - Parameter request: 缓存条目查询请求。Cache entry request.
    /// - Returns: 存在完整缓存时返回 `true`。`true` if completely cached.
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

    /// 查询指定缓存条目的详细状态与字节进度。
    ///
    /// Returns detailed cache status and byte progress for the requested entry.
    ///
    /// - Parameter request: 缓存条目查询请求。Cache entry request.
    /// - Returns: 缓存状态数据。Detailed `CacheStatusData`.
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

    /// 统计缓存目录当前总占用字节数。
    ///
    /// Returns the total disk size (in bytes) of the specified or default cache directory.
    ///
    /// - Parameter cacheDir: 可选缓存目录路径。Optional custom cache directory.
    /// - Returns: 总占用字节数。Total cached bytes.
    func getCacheSize(cacheDir: String?) async throws -> Int64 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: MediaCacheManager.shared.getCacheSizeSync(cacheDir: cacheDir)
                )
            }
        }
    }

    /// 删除指定视频的本地缓存文件与分片工作目录。
    ///
    /// Removes the complete cache file and partial chunk directory for the requested entry.
    ///
    /// - Parameter request: 缓存条目删除请求。Cache entry removal request.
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

    /// 清空缓存目录（自动跳过正在播放或写入保护中的条目）。
    ///
    /// Clears the cache directory while skipping pinned or actively written entries.
    ///
    /// - Parameter cacheDir: 可选缓存目录路径。Optional custom cache directory.
    func clearCache(cacheDir: String?) async throws {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                MediaCacheManager.shared.clearCacheSync(cacheDir: cacheDir)
                continuation.resume()
            }
        }
    }

    /// 清理超过 TTL 有效期的过期缓存条目。
    ///
    /// Removes cache entries older than the configured TTL.
    ///
    /// - Parameter cacheDir: 可选缓存目录路径。Optional custom cache directory.
    /// - Returns: 实际释放的字节数。Total bytes reclaimed.
    func clearExpiredCache(cacheDir: String?) async throws -> Int64 {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: MediaCacheManager.shared.clearExpiredCacheSync(cacheDir: cacheDir)
                )
            }
        }
    }

    /// 增加指定 `cacheKey` 的活跃引用计数以防止被淘汰或清空。
    ///
    /// Increments the active pin reference count for `cacheKey` to protect it from eviction/clearing.
    ///
    /// - Parameter cacheKey: 需要保护的缓存键。Cache key to pin.
    func pinCacheKey(cacheKey: String) throws {
        MediaCacheManager.shared.pin(cacheKey)
    }

    /// 减少指定 `cacheKey` 的活跃引用计数。
    ///
    /// Decrements the active pin reference count for `cacheKey`.
    ///
    /// - Parameter cacheKey: 需要解除保护的缓存键。Cache key to unpin.
    func unpinCacheKey(cacheKey: String) throws {
        MediaCacheManager.shared.unpin(cacheKey)
    }
}
