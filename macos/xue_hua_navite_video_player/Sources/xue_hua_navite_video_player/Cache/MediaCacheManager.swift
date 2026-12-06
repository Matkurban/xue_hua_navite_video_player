import Foundation

/// Apple（iOS / macOS）进程级媒体缓存总控门面。
///
/// 统一协调 [ChunkedDiskStore]、[CachePinRegistry]、[CacheEvictionManager] 与
/// [SegmentedDownloadScheduler]，提供同步配置、流式多线程预加载、只读缓存查询、
/// 引用计数固定保护、TTL 过期清理与 LRU 容量淘汰。
///
/// Process-wide Apple media cache coordinator facade managing configuration,
/// streaming multi-threaded precaching, read-only status inspection, reference-counted
/// pinning, TTL expiration, and LRU eviction.
final class MediaCacheManager: @unchecked Sendable {
    /// 进程级全局单例实例。Process-wide singleton instance.
    static let shared = MediaCacheManager()

    private let configLock = NSLock()
    private var _config = CacheConfig()

    /// 引用计数固定注册表。Reference-counted pin registry.
    let pinRegistry = CachePinRegistry()
    /// Schema v2 固定分片磁盘存储层。Schema v2 disk store.
    let diskStore = ChunkedDiskStore()
    /// LRU / TTL 缓存治理器。LRU / TTL eviction manager.
    let evictionManager: CacheEvictionManager
    /// 多线程分片下载调度器。Multi-threaded segmented download scheduler.
    let scheduler: SegmentedDownloadScheduler

    private init() {
        let ev = CacheEvictionManager(pinRegistry: pinRegistry)
        self.evictionManager = ev
        self.scheduler = SegmentedDownloadScheduler(
            store: diskStore,
            eviction: ev,
            configProvider: { MediaCacheManager.shared.currentConfig() }
        )
    }

    /// 获取当前生效的缓存配置快照。
    ///
    /// Returns the currently active `CacheConfig` snapshot.
    ///
    /// - Returns: 当前 `CacheConfig` 实例。Active `CacheConfig`.
    func currentConfig() -> CacheConfig {
        configLock.lock()
        defer { configLock.unlock() }
        return _config
    }

    /// 全局缓存是否已启用。Whether caching is globally enabled.
    var enabled: Bool { currentConfig().enabled }
    /// 磁盘缓存总容量上限（字节）。Maximum total disk cache capacity in bytes.
    var maxCacheBytes: Int64 { currentConfig().maxCacheBytes }
    /// 单文件缓存上限（字节）。Maximum single-file cache size in bytes.
    var maxSingleFileBytes: Int64 { currentConfig().maxSingleFileBytes }

    /// 注册后台预加载实时进度监听器。
    ///
    /// Sets the progress listener forwarding `CacheProgressData` updates to Flutter.
    ///
    /// - Parameter listener: 进度回调闭包，传 `nil` 清除监听。Progress callback or `nil`.
    func setProgressListener(_ listener: ((CacheProgressData) -> Void)?) {
        scheduler.onProgress = listener
    }

    /// 计算输入字符串的 40 位十六进制 SHA-1 缓存键。
    ///
    /// Computes a 40-character hexadecimal SHA-1 hash for `input`.
    ///
    /// - Parameter input: 原始去重标识字符串。Raw identity string.
    /// - Returns: 40 位 SHA-1 哈希字符串。40-char SHA-1 key.
    static func sha1Hex(_ input: String) -> String {
        HttpRangeUtils.sha1Hex(input)
    }

    /// 判断 `url` 是否为自适应流媒体清单（`.m3u8` / `.mpd`）。
    ///
    /// Returns `true` if `url` points to an HLS/DASH manifest.
    ///
    /// - Parameter url: 目标 URL 字符串。Target URL string.
    /// - Returns: 为流媒体清单返回 `true`。`true` if streaming manifest.
    static func isStreamingManifest(url: String) -> Bool {
        HttpRangeUtils.isStreamingManifest(url: url)
    }

    /// 解析当前生效的磁盘缓存根目录（优先采用 `overrideDir`，其次配置目录，默认对齐 Dart 临时目录路径）。
    ///
    /// Resolves the active cache root directory, aligning fallback with Dart's temp path (Bug #6 fix).
    ///
    /// - Parameter overrideDir: 可选单次调用覆盖目录路径。Optional directory override.
    /// - Returns: 规范化后的缓存根目录 URL。Resolved cache root directory URL.
    func resolveCacheDir(overrideDir: String? = nil) -> URL {
        let cfg = currentConfig()
        let dirURL: URL
        if let custom = overrideDir, !custom.isEmpty {
            dirURL = URL(fileURLWithPath: custom, isDirectory: true)
        } else if let configured = cfg.cacheDir, !configured.isEmpty {
            dirURL = URL(fileURLWithPath: configured, isDirectory: true)
        } else {
            dirURL = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("xue_hua_navite_video_player/media_cache", isDirectory: true)
        }
        try? FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: nil
        )
        return dirURL
    }

    /// 同步应用新的全局缓存配置并同步完成淘汰或清理（修复 v2.9.1 异步未等待即返回的问题）。
    ///
    /// Applies a new `CacheConfigRequest` and synchronously completes eviction/clearing
    /// before returning (Bug #6 fix).
    ///
    /// - Parameter request: 来自 Pigeon 的缓存配置请求。Incoming Pigeon request.
    func configure(request: CacheConfigRequest) {
        let next = CacheConfig.fromRequest(request)
        configLock.lock()
        _config = next
        configLock.unlock()

        let dir = resolveCacheDir(overrideDir: next.cacheDir)
        if next.maxCacheBytes == 0 {
            clearCacheSync(cacheDir: dir.path)
        } else {
            evictionManager.evictIfNeeded(
                in: dir,
                config: next,
                hasActiveWriter: scheduler.hasActiveWriter
            )
        }
    }

    /// 引用计数加一，固定 `cacheKey` 防止活跃播放期间被淘汰。
    ///
    /// Increments the pin reference count for `cacheKey`.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func pin(_ cacheKey: String) {
        pinRegistry.pin(cacheKey)
    }

    /// 引用计数减一，归零后解除 `cacheKey` 固定保护。
    ///
    /// Decrements the pin reference count for `cacheKey`.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func unpin(_ cacheKey: String) {
        pinRegistry.unpin(cacheKey)
    }

    /// 查找 `cacheKey` 对应的完整本地缓存文件 URL（只读，不修改 LRU 时间戳）。
    ///
    /// Finds the complete cached file URL for `cacheKey` without mutating LRU timestamps.
    ///
    /// - Parameters:
    ///   - cacheKey: 可选 40 位 SHA-1 缓存键。Optional SHA-1 cache key.
    ///   - cacheDir: 可选缓存根目录路径。Optional cache root directory path.
    /// - Returns: 命中的完整缓存文件 URL，未命中或过期返回 `nil`。Complete file URL or `nil`.
    func completeFileURL(cacheKey: String?, cacheDir: String? = nil) -> URL? {
        guard let key = cacheKey, !key.isEmpty else { return nil }
        let dir = resolveCacheDir(overrideDir: cacheDir)
        return diskStore.findCompleteFile(
            in: dir,
            cacheKey: key,
            maxCacheAgeMs: currentConfig().maxCacheAgeMs,
            isPinned: pinRegistry.isPinned
        )
    }

    /// 查询 `cacheKey` 是否已完成 100% 磁盘落盘（先尝试提升已满 `.part` 目录，绝不修改 LRU 时间戳）。
    ///
    /// Returns `true` if `cacheKey` is completely cached on disk (promoting complete `.part/`
    /// directories first and never mutating file modification dates — Bug #6 fix).
    ///
    /// - Parameters:
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - cacheDir: 可选缓存根目录路径。Optional cache root directory path.
    /// - Returns: 已完成完整缓存返回 `true`，否则返回 `false`。`true` if completely cached.
    func isCached(cacheKey: String, cacheDir: String? = nil) -> Bool {
        let dir = resolveCacheDir(overrideDir: cacheDir)
        let cfg = currentConfig()
        if diskStore.findCompleteFile(
            in: dir,
            cacheKey: cacheKey,
            maxCacheAgeMs: cfg.maxCacheAgeMs,
            isPinned: pinRegistry.isPinned
        ) != nil {
            return true
        }
        if diskStore.tryPromoteIfComplete(
            in: dir,
            cacheKey: cacheKey,
            hasActiveWriter: scheduler.hasActiveWriter
        ) {
            return diskStore.findCompleteFile(
                in: dir,
                cacheKey: cacheKey,
                maxCacheAgeMs: cfg.maxCacheAgeMs,
                isPinned: pinRegistry.isPinned
            ) != nil
        }
        return false
    }

    /// 查询指定 `cacheKey` 的详细磁盘缓存状态与分片进度快照。
    ///
    /// Queries a detailed `CacheStatusData` snapshot for `cacheKey`.
    ///
    /// - Parameters:
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - cacheDir: 可选缓存根目录路径。Optional cache root directory path.
    /// - Returns: 包含状态、字节数与分片数的 `CacheStatusData`。Detailed status snapshot.
    func getCacheStatus(cacheKey: String, cacheDir: String? = nil) -> CacheStatusData {
        let dir = resolveCacheDir(overrideDir: cacheDir)
        return diskStore.getCacheStatus(
            in: dir,
            cacheKey: cacheKey,
            maxCacheAgeMs: currentConfig().maxCacheAgeMs,
            isDownloading: scheduler.hasActiveWriter(cacheKey),
            isPinned: pinRegistry.isPinned
        )
    }

    /// 启动流式多线程后台预加载任务（支持 `forceEnable` 单源覆盖）。
    ///
    /// Starts a streaming multi-threaded precache job honoring `forceEnable` (Bug #2 & #11 fixes).
    ///
    /// - Parameters:
    ///   - request: Pigeon 预加载请求参数。Incoming `PrecacheRequest`.
    ///   - completion: 完成或取消回调。Completion callback.
    func precache(request: PrecacheRequest, completion: @escaping () -> Void) {
        let cfg = currentConfig()
        let effectiveEnabled = cfg.enabled || request.forceEnable
        let effectiveSingleCap = request.maxSingleFileBytes > 0
            ? request.maxSingleFileBytes
            : cfg.maxSingleFileBytes
        let effectiveMaxCache = request.maxCacheBytes > 0
            ? request.maxCacheBytes
            : cfg.maxCacheBytes

        guard effectiveEnabled,
              effectiveMaxCache > 0,
              effectiveSingleCap > 0,
              !request.url.isEmpty,
              !Self.isStreamingManifest(url: request.url),
              let url = URL(string: request.url)
        else {
            completion()
            return
        }

        let cacheKey = (request.cacheKey?.isEmpty == false)
            ? request.cacheKey!
            : Self.sha1Hex(request.url)
        let dir = resolveCacheDir(overrideDir: request.cacheDir)
        scheduler.enqueuePrecache(
            url: url,
            cacheKey: cacheKey,
            cacheDir: dir,
            headers: request.headers,
            preloadBytes: request.preloadBytes,
            maxSingleFileBytesOverride: effectiveSingleCap,
            maxCacheBytesOverride: effectiveMaxCache,
            onDone: completion
        )
    }

    /// 取消指定 `cacheKey` 的进行中预加载任务。
    ///
    /// Cancels an active or queued precache task for `cacheKey`.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func cancelPrecache(cacheKey: String) {
        if !cacheKey.isEmpty {
            scheduler.cancelPrecacheTasks(cacheKey)
        }
    }

    /// 取消全部活跃与排队中的后台预加载任务。
    ///
    /// Cancels all active and queued background precache tasks.
    func cancelAllPrecaches() {
        scheduler.cancelAllPrecaches()
    }

    /// 同步计算指定缓存目录占用的总磁盘字节数。
    ///
    /// Synchronously computes total disk usage in bytes inside the cache directory.
    ///
    /// - Parameter cacheDir: 可选缓存根目录路径。Optional cache root directory path.
    /// - Returns: 磁盘占用总字节数。Total cached bytes on disk.
    func getCacheSizeSync(cacheDir: String? = nil) -> Int64 {
        let dir = resolveCacheDir(overrideDir: cacheDir)
        return CacheEvictionManager.computeSize(of: dir)
    }

    /// 同步删除指定 `cacheKey` 对应的完整文件与分片目录。
    ///
    /// Synchronously cancels any precache and deletes all cached files for `cacheKey`.
    ///
    /// - Parameters:
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - cacheDir: 可选缓存根目录路径。Optional cache root directory path.
    func removeCacheSync(cacheKey: String, cacheDir: String? = nil) {
        if !cacheKey.isEmpty {
            scheduler.cancelKeyTasks(cacheKey)
        }
        let dir = resolveCacheDir(overrideDir: cacheDir)
        diskStore.removeCache(in: dir, cacheKey: cacheKey)
    }

    /// 同步中止全部预加载任务并清空缓存目录中所有未固定的条目。
    ///
    /// Synchronously aborts all precaches and deletes all non-pinned entries.
    ///
    /// - Parameter cacheDir: 可选缓存根目录路径。Optional cache root directory path.
    func clearCacheSync(cacheDir: String? = nil) {
        cancelAllPrecaches()
        let dir = resolveCacheDir(overrideDir: cacheDir)
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for item in items {
            let name = item.lastPathComponent
            if let key = CacheEvictionManager.extractKey(fromEntryName: name),
               pinRegistry.isPinned(key) || scheduler.hasActiveWriter(key)
            {
                continue
            }
            try? fm.removeItem(at: item)
        }
    }

    /// 同步清理所有超过 `maxCacheAgeMs` 且未被固定的过期缓存条目，返回释放总字节数。
    ///
    /// Synchronously purges all non-pinned entries older than `maxCacheAgeMs`.
    ///
    /// - Parameter cacheDir: 可选缓存根目录路径。Optional cache root directory path.
    /// - Returns: 释放的磁盘总字节数。Total freed bytes.
    func clearExpiredCacheSync(cacheDir: String? = nil) -> Int64 {
        let dir = resolveCacheDir(overrideDir: cacheDir)
        return evictionManager.clearExpiredCache(
            in: dir,
            config: currentConfig(),
            hasActiveWriter: scheduler.hasActiveWriter
        )
    }
}
