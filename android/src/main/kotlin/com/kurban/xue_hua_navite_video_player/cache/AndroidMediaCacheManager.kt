package com.kurban.xue_hua_navite_video_player.cache

import android.content.Context
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DefaultDataSource
import androidx.media3.datasource.DefaultHttpDataSource
import com.kurban.xue_hua_navite_video_player.CacheConfigRequest
import com.kurban.xue_hua_navite_video_player.CacheProgressData
import com.kurban.xue_hua_navite_video_player.CacheStatusData
import com.kurban.xue_hua_navite_video_player.NativeCacheState
import com.kurban.xue_hua_navite_video_player.PrecacheRequest
import java.io.File

/**
 * Android 进程级媒体缓存总控门面（统一协调渐进式多线程分片引擎与 HLS/DASH `SimpleCache`）。
 *
 * - 渐进式媒体（`.mp4` / `.mov` / `.webm` / `.mp3` / `.m4a` 等）由 [ChunkedDiskStore] +
 *   [SegmentedDownloadScheduler] + [ChunkedMediaDataSource] 驱动，与 Apple / Desktop 共享 Schema v2 磁盘协议；
 * - 自适应流媒体（`.m3u8` / `.mpd`）自动路由至 [HlsSimpleCacheStore]；
 * - 统一提供引用计数 `pin/unpin`、配置同步、进度推送、状态查询、LRU/TTL 淘汰与单源/全量清理。
 *
 * Process-wide Android media cache coordinator routing progressive media to the
 * multi-threaded segmented cache engine and HLS/DASH manifests to Media3 `SimpleCache`.
 */
@UnstableApi
internal object AndroidMediaCacheManager {
    private val pinRegistry = CachePinRegistry()
    private val diskStore = ChunkedDiskStore()
    private val evictionManager = CacheEvictionManager(pinRegistry)
    private val hlsStore = HlsSimpleCacheStore(pinRegistry)

    @Volatile
    private var config: CacheConfig = CacheConfig()

    private val scheduler = SegmentedDownloadScheduler(
        store = diskStore,
        eviction = evictionManager,
        configProvider = { config },
    )

    /**
     * 设置后台预加载实时进度回调监听器（由插件主类挂载并转发至 `PlayerFlutterApi.onCacheProgress`）。
     *
     * Sets the progress listener forwarding [CacheProgressData] updates to Flutter.
     *
     * @param listener 进度回调闭包，传 `null` 清除监听。Progress callback, or `null` to clear.
     */
    fun setProgressListener(listener: ((CacheProgressData) -> Unit)?) {
        scheduler.onProgress = listener
    }

    /**
     * 获取当前生效的缓存配置快照。
     *
     * Returns the currently active [CacheConfig] snapshot.
     *
     * @return 当前 [CacheConfig] 实例。Active [CacheConfig].
     */
    fun currentConfig(): CacheConfig = config

    /**
     * 解析当前生效的缓存根目录（优先采用传入的 [overrideDirPath]，其次采用全局配置目录，默认回退系统缓存目录）。
     *
     * Resolves the active cache root directory, creating it if missing.
     *
     * @param context Android 应用上下文。Android application context.
     * @param overrideDirPath 可选单次调用覆盖目录路径。Optional directory path override.
     * @return 规范化后的缓存根目录 [File]。Resolved cache root directory [File].
     */
    fun resolveCacheDir(context: Context, overrideDirPath: String? = null): File {
        val path = overrideDirPath?.takeIf { it.isNotBlank() }
            ?: config.cacheDir?.takeIf { it.isNotBlank() }
            ?: File(
                context.applicationContext.cacheDir,
                "xue_hua_navite_video_player/media_cache"
            ).absolutePath
        val dir = File(path)
        if (!dir.exists()) dir.mkdirs()
        return dir
    }

    /**
     * 应用来自 Flutter 侧的新全局缓存配置并立即同步容量治理。
     *
     * Applies a new [CacheConfigRequest] and triggers eviction or clearance as needed.
     *
     * @param context Android 应用上下文。Android application context.
     * @param request 来自 Pigeon 的缓存配置请求。Incoming Pigeon [CacheConfigRequest].
     */
    fun configure(context: Context, request: CacheConfigRequest) {
        val next = CacheConfig.fromRequest(request)
        config = next
        val dir = resolveCacheDir(context, next.cacheDir)
        if (next.maxCacheBytes == 0L) {
            clearCache(context, dir.absolutePath)
        } else {
            evictionManager.evictIfNeeded(dir, next, scheduler::hasActiveWriter)
            hlsStore.getOrCreate(context, dir, next.maxCacheBytes)?.let { (cache, evictor) ->
                evictor.maxBytes = next.maxCacheBytes
                evictor.evictNow(cache)
            }
        }
    }

    /**
     * 引用计数加一，固定 [cacheKey] 防止活跃播放或探测期间被 LRU/TTL 淘汰。
     *
     * Increments the reference pin count for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun pin(cacheKey: String?) {
        pinRegistry.pin(cacheKey)
    }

    /**
     * 引用计数减一，归零后解除 [cacheKey] 的淘汰保护。
     *
     * Decrements the reference pin count for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun unpin(cacheKey: String?) {
        pinRegistry.unpin(cacheKey)
    }

    /**
     * 构建合并全局默认请求头与单源请求头的 Media3 HTTP 数据源工厂。
     *
     * Builds a Media3 [DefaultHttpDataSource.Factory] applying merged default and per-source headers.
     *
     * @param headers 可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
     * @return 配置完成的 [DefaultHttpDataSource.Factory]。Configured HTTP data source factory.
     */
    fun buildHttpDataSourceFactory(headers: Map<String, String>? = null): DefaultHttpDataSource.Factory {
        val cfg = config
        val merged = HttpRangeUtils.mergeHeaders(cfg.defaultHeaders, headers)
        val factory = DefaultHttpDataSource.Factory()
            .setAllowCrossProtocolRedirects(true)
            .setConnectTimeoutMs(cfg.connectTimeoutMs)
            .setReadTimeoutMs(cfg.readTimeoutMs)

        val cleanHeaders = HashMap<String, String>()
        for ((k, v) in merged) {
            if (k.equals("user-agent", ignoreCase = true)) {
                factory.setUserAgent(v)
            } else {
                cleanHeaders[k] = v
            }
        }
        if (cleanHeaders.isNotEmpty()) {
            factory.setDefaultRequestProperties(cleanHeaders)
        }
        return factory
    }

    /**
     * 为 ExoPlayer 构建数据源工厂（渐进式媒体走多线程分片引擎，HLS/DASH 走 `SimpleCache`）。
     *
     * Builds a Media3 [DataSource.Factory] routing progressive URLs to [ChunkedMediaDataSource]
     * and adaptive manifests (`.m3u8`/`.mpd`) to [HlsSimpleCacheStore].
     *
     * @param context Android 应用上下文。Android application context.
     * @param url 可选待打开媒体 URL（用于识别 HLS/DASH 清单）。Optional media URL.
     * @param headers 可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
     * @param enableCacheOverride 可选单源缓存开关覆盖。Optional per-source cache flag override.
     * @return 适配当前媒体的 [DataSource.Factory]。Media3 [DataSource.Factory].
     */
    fun buildDataSourceFactory(
        context: Context,
        url: String? = null,
        headers: Map<String, String>? = null,
        enableCacheOverride: Boolean? = null,
    ): DataSource.Factory {
        val cfg = config
        val upstreamFactory = DefaultDataSource.Factory(
            context,
            buildHttpDataSourceFactory(headers),
        )
        val useCache = (enableCacheOverride ?: cfg.enabled) &&
                cfg.maxCacheBytes > 0L &&
                cfg.maxSingleFileBytes > 0L
        if (!useCache) {
            return upstreamFactory
        }

        val dir = resolveCacheDir(context)
        if (url != null && HttpRangeUtils.isStreamingManifestUrl(url)) {
            return hlsStore.buildDataSourceFactory(context, dir, upstreamFactory, cfg)
        }

        return DataSource.Factory {
            ChunkedMediaDataSource(
                cacheDir = dir,
                store = diskStore,
                scheduler = scheduler,
                pinRegistry = pinRegistry,
                configProvider = { config },
                headers = headers,
                fallbackFactory = upstreamFactory,
            )
        }
    }

    /**
     * 启动后台预加载任务（严格遵守 `forceEnable`、`cacheDir`、`maxSingleFileBytes` 与 `maxCacheBytes`）。
     *
     * Starts a background precache job honoring `forceEnable`, `cacheDir`, and size limits.
     *
     * @param context Android 应用上下文。Android application context.
     * @param request Pigeon 预加载请求参数。Incoming [PrecacheRequest].
     * @param onDone 完成或取消回调。Completion callback.
     */
    fun precache(
        context: Context,
        request: PrecacheRequest,
        onDone: () -> Unit,
    ) {
        val cfg = config
        val effectiveEnabled = cfg.enabled || request.forceEnable
        val effectiveSingleCap =
            request.maxSingleFileBytes.takeIf { it > 0L } ?: cfg.maxSingleFileBytes
        val effectiveMaxCache = request.maxCacheBytes.takeIf { it > 0L } ?: cfg.maxCacheBytes
        if (!effectiveEnabled || effectiveMaxCache <= 0L || effectiveSingleCap <= 0L) {
            onDone()
            return
        }
        if (request.url.isBlank() || HttpRangeUtils.isStreamingManifestUrl(request.url)) {
            onDone()
            return
        }

        val cacheKey =
            request.cacheKey?.takeIf { it.isNotBlank() } ?: HttpRangeUtils.sha1Hex(request.url)
        val dir = resolveCacheDir(context, request.cacheDir)
        scheduler.enqueuePrecache(
            url = request.url,
            cacheKey = cacheKey,
            cacheDir = dir,
            headers = request.headers,
            preloadBytes = request.preloadBytes,
            maxSingleFileBytesOverride = effectiveSingleCap,
            maxCacheBytesOverride = effectiveMaxCache,
            onDone = onDone,
        )
    }

    /**
     * 取消指定 [cacheKey] 对应的进行中预加载任务（不中断正在播放的视频分片）。
     *
     * Cancels an active or queued precache task for [cacheKey] without interrupting playback.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun cancelPrecache(cacheKey: String) {
        if (cacheKey.isNotBlank()) {
            scheduler.cancelPrecacheTasks(cacheKey)
        }
    }

    /**
     * 仅取消指定 [cacheKey] 归属在线播放的前瞻预取分片（不影响独立的后台预加载任务）。
     *
     * Cancels only playback-owned prefetch chunks for [cacheKey], preserving standalone precaches.
     *
     * @param cacheKey 可选 40 位 SHA-1 缓存键。Optional 40-character SHA-1 cache key.
     */
    fun cancelPlaybackPrefetches(cacheKey: String?) {
        if (!cacheKey.isNullOrBlank()) {
            scheduler.cancelPlaybackPrefetches(cacheKey)
        }
    }

    /**
     * 取消全部活跃与排队中的后台预加载任务。
     *
     * Cancels all active and queued precache tasks.
     */
    fun cancelAllPrecaches() {
        scheduler.cancelAllPrecaches()
    }

    /**
     * 检查 [cacheKey] 是否已完成 100% 磁盘落盘（同时覆盖渐进式缓存与 HLS `SimpleCache`）。
     *
     * Returns `true` if [cacheKey] is completely cached on disk.
     *
     * @param context Android 应用上下文。Android application context.
     * @param cacheDir 可选缓存目录路径。Optional cache directory path.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 完整缓存返回 `true`，否则返回 `false`。`true` if completely cached.
     */
    fun isCached(context: Context, cacheDir: String?, cacheKey: String): Boolean {
        val dir = resolveCacheDir(context, cacheDir)
        val cfg = config
        if (diskStore.findCompleteFile(
                dir,
                cacheKey,
                cfg.maxCacheAgeMs,
                pinRegistry::isPinned
            ) != null
        ) {
            return true
        }
        if (diskStore.tryPromoteIfComplete(dir, cacheKey, scheduler::hasActiveWriter)) {
            return diskStore.findCompleteFile(
                dir,
                cacheKey,
                cfg.maxCacheAgeMs,
                pinRegistry::isPinned
            ) != null
        }
        return hlsStore.isCached(context, dir, cfg.maxCacheBytes, cacheKey)
    }

    /**
     * 查询指定 [cacheKey] 的详细磁盘缓存状态与分片进度快照。
     *
     * Queries detailed [CacheStatusData] for [cacheKey].
     *
     * @param context Android 应用上下文。Android application context.
     * @param cacheDir 可选缓存目录路径。Optional cache directory path.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 包含缓存状态与分片数的 [CacheStatusData]。[CacheStatusData] snapshot.
     */
    fun getCacheStatus(context: Context, cacheDir: String?, cacheKey: String): CacheStatusData {
        val dir = resolveCacheDir(context, cacheDir)
        val cfg = config
        val status = diskStore.getCacheStatus(
            cacheDir = dir,
            cacheKey = cacheKey,
            maxCacheAgeMs = cfg.maxCacheAgeMs,
            isDownloading = scheduler.hasActiveWriter(cacheKey),
            isPinned = pinRegistry::isPinned,
        )
        if (status.state != NativeCacheState.NOT_CACHED) {
            return status
        }
        if (hlsStore.isCached(context, dir, cfg.maxCacheBytes, cacheKey)) {
            return CacheStatusData(
                cacheKey = cacheKey,
                state = NativeCacheState.COMPLETE,
                cachedBytes = 0L,
                totalBytes = null,
                completedSegments = 1L,
                totalSegments = 1L,
                lastModifiedMs = null,
            )
        }
        return status
    }

    /**
     * 若 [cacheKey] 已提升为完整本地媒体文件，返回其 [File] 供 `MediaMetadataRetriever` 离线读取。
     *
     * Returns the complete promoted local media [File] for [cacheKey] if available.
     *
     * @param context Android 应用上下文。Android application context.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 完整本地 [File]，未命中返回 `null`。Complete local [File] or `null`.
     */
    fun resolveCompleteCachedFile(context: Context, cacheKey: String?): File? {
        if (cacheKey.isNullOrBlank()) return null
        val dir = resolveCacheDir(context)
        return diskStore.findCompleteFile(
            dir,
            cacheKey,
            config.maxCacheAgeMs,
            pinRegistry::isPinned
        )
    }

    /**
     * 统计当前渐进式分片缓存与 HLS `SimpleCache` 占用的总磁盘字节数。
     *
     * Returns total cached disk usage across both progressive chunk cache and HLS `SimpleCache`.
     *
     * @param context Android 应用上下文。Android application context.
     * @param cacheDir 可选缓存目录路径。Optional cache directory path.
     * @return 磁盘占用总字节数。Total cached bytes on disk.
     */
    fun getCacheSize(context: Context, cacheDir: String?): Long {
        val dir = resolveCacheDir(context, cacheDir)
        val progressiveBytes = CacheEvictionManager.computeSize(dir)
        val hlsBytes = hlsStore.getCacheSize(context, dir, config.maxCacheBytes)
        return progressiveBytes + hlsBytes
    }

    /**
     * 取消并删除 [cacheKey] 对应的渐进式缓存与 HLS `SimpleCache` 条目。
     *
     * Cancels any precache and deletes all cached data for [cacheKey].
     *
     * @param context Android 应用上下文。Android application context.
     * @param cacheDir 可选缓存目录路径。Optional cache directory path.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun removeCache(context: Context, cacheDir: String?, cacheKey: String) {
        if (cacheKey.isNotBlank()) {
            scheduler.cancelKeyTasks(cacheKey)
        }
        val dir = resolveCacheDir(context, cacheDir)
        diskStore.removeCacheByKey(dir, cacheKey)
        hlsStore.removeCache(context, dir, config.maxCacheBytes, cacheKey)
    }

    /**
     * 中止全部预加载任务并清空所有未被固定的渐进式与 HLS 缓存条目。
     *
     * Aborts all precaches and clears all non-pinned progressive and HLS cache entries.
     *
     * @param context Android 应用上下文。Android application context.
     * @param cacheDir 可选缓存目录路径。Optional cache directory path.
     */
    fun clearCache(context: Context, cacheDir: String?) {
        cancelAllPrecaches()
        val dir = resolveCacheDir(context, cacheDir)
        if (dir.isDirectory) {
            val children = dir.listFiles() ?: emptyArray()
            for (child in children) {
                if (child.name == "exo_simple_cache") continue
                val key = CacheEvictionManager.extractKeyFromEntryName(child.name)
                if (key != null && (pinRegistry.isPinned(key) || scheduler.hasActiveWriter(key))) continue
                CacheEvictionManager.deleteRecursivelySafe(child)
            }
        }
        hlsStore.clearCache(context, dir, config.maxCacheBytes)
    }

    /**
     * 清理所有超过 `maxCacheAgeMs` 且未被固定的过期缓存条目，返回释放的总字节数。
     *
     * Purges all non-pinned entries older than `maxCacheAgeMs` and returns freed bytes.
     *
     * @param context Android 应用上下文。Android application context.
     * @param cacheDir 可选缓存目录路径。Optional cache directory path.
     * @return 释放的磁盘总字节数。Total freed disk space in bytes.
     */
    fun clearExpiredCache(context: Context, cacheDir: String?): Long {
        val cfg = config
        val maxAgeMs = cfg.maxCacheAgeMs ?: return 0L
        val dir = resolveCacheDir(context, cacheDir)
        val progressiveFreed =
            evictionManager.clearExpiredCache(dir, cfg, scheduler::hasActiveWriter)
        val hlsFreed = hlsStore.clearExpiredCache(context, dir, cfg.maxCacheBytes, maxAgeMs)
        return progressiveFreed + hlsFreed
    }
}
