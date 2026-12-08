package com.kurban.xue_hua_navite_video_player.cache

import android.content.Context
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.database.StandaloneDatabaseProvider
import androidx.media3.datasource.DataSink
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import androidx.media3.datasource.FileDataSource
import androidx.media3.datasource.cache.Cache
import androidx.media3.datasource.cache.CacheDataSink
import androidx.media3.datasource.cache.CacheDataSource
import androidx.media3.datasource.cache.CacheEvictor
import androidx.media3.datasource.cache.CacheKeyFactory
import androidx.media3.datasource.cache.CacheSpan
import androidx.media3.datasource.cache.ContentMetadata
import androidx.media3.datasource.cache.SimpleCache
import java.io.File
import java.io.IOException
import java.util.TreeSet

/**
 * 动态可调容量的 Media3 LRU 淘汰器（修复 `onSpanRemoved` 重复扣减漂移问题，支持引用计数固定保护）。
 *
 * Dynamic-capacity Media3 LRU evictor with fixed `onSpanRemoved` accounting
 * (Bug #10 fix: decrements `currentSize` only when `leastRecentlyUsed.remove(span)` returns `true`).
 *
 * @property maxBytes 允许的最大缓存总字节数。Maximum total cache capacity in bytes.
 * @property isPinned 检查指定缓存键是否被固定的回调。Pin-check callback.
 */
@UnstableApi
internal class DynamicLruCacheEvictor(
    @Volatile var maxBytes: Long,
    private val isPinned: (String) -> Boolean,
) : CacheEvictor {

    private val leastRecentlyUsed = TreeSet<CacheSpan> { lhs, rhs ->
        val touchDelta = lhs.lastTouchTimestamp - rhs.lastTouchTimestamp
        when {
            touchDelta == 0L -> lhs.compareTo(rhs)
            touchDelta < 0L -> -1
            else -> 1
        }
    }

    private var currentSize: Long = 0L

    /**
     * 指示 Media3 `SimpleCache` 在读取分片时回调 [onSpanTouched] 以维护 LRU 顺序。
     *
     * Indicates that Media3 `SimpleCache` must notify [onSpanTouched] for LRU tracking.
     *
     * @return 固定返回 `true`。Always returns `true`.
     */
    override fun requiresCacheSpanTouches(): Boolean = true

    /** 缓存初始化完成回调。Callback invoked when the cache finishes initialization. */
    override fun onCacheInitialized() {}

    /**
     * 写入新缓存文件前预留足够空间。
     *
     * Evicts stale unpinned spans to reserve [length] bytes before writing a new file.
     *
     * @param cache 目标 [Cache] 实例。Target [Cache].
     * @param key 缓存键。Cache key.
     * @param position 写入起始偏移。Starting byte position.
     * @param length 期望写入字节长度。Expected write length.
     */
    @Synchronized
    override fun onStartFile(cache: Cache, key: String, position: Long, length: Long) {
        if (length != C.LENGTH_UNSET.toLong()) {
            evictCache(cache, length)
        }
    }

    /**
     * 记录新写入的 [CacheSpan] 并在超限时触发 LRU 淘汰。
     *
     * Tracks a newly added [CacheSpan] and evicts if capacity is exceeded.
     *
     * @param cache 目标 [Cache] 实例。Target [Cache].
     * @param span 新加入的缓存片段。Added [CacheSpan].
     */
    @Synchronized
    override fun onSpanAdded(cache: Cache, span: CacheSpan) {
        if (leastRecentlyUsed.add(span)) {
            currentSize += span.length
        }
        evictCache(cache, 0L)
    }

    /**
     * 移除已删除的 [CacheSpan] 并精确扣减总占用字节数。
     *
     * Removes a deleted [CacheSpan] and decrements tracked size only when present.
     *
     * @param cache 目标 [Cache] 实例。Target [Cache].
     * @param span 已移除的缓存片段。Removed [CacheSpan].
     */
    @Synchronized
    override fun onSpanRemoved(cache: Cache, span: CacheSpan) {
        // Bug #10 fix: only decrement currentSize when the span was actually tracked in the TreeSet.
        if (leastRecentlyUsed.remove(span)) {
            currentSize = (currentSize - span.length).coerceAtLeast(0L)
        }
    }

    /**
     * 更新被访问 [CacheSpan] 的 LRU 热度位置。
     *
     * Updates the LRU recency position of a touched [CacheSpan].
     *
     * @param cache 目标 [Cache] 实例。Target [Cache].
     * @param oldSpan 旧缓存片段。Previous [CacheSpan].
     * @param newSpan 更新后的缓存片段。Updated [CacheSpan].
     */
    @Synchronized
    override fun onSpanTouched(cache: Cache, oldSpan: CacheSpan, newSpan: CacheSpan) {
        onSpanRemoved(cache, oldSpan)
        onSpanAdded(cache, newSpan)
    }

    /**
     * 立即执行一次容量检查与 LRU 淘汰。
     *
     * Triggers an immediate LRU capacity eviction pass on [cache].
     *
     * @param cache 目标 Media3 [Cache] 实例。Target Media3 [Cache].
     */
    @Synchronized
    fun evictNow(cache: Cache) {
        evictCache(cache, 0L)
    }

    private fun evictCache(cache: Cache, requiredSpace: Long) {
        val limit = maxBytes.coerceAtLeast(0L)
        if (currentSize + requiredSpace <= limit) return

        val snapshot = ArrayList(leastRecentlyUsed)
        for (span in snapshot) {
            if (currentSize + requiredSpace <= limit) break
            if (isPinned(span.key)) continue
            try {
                cache.removeSpan(span)
            } catch (_: Throwable) {
            }
        }
    }
}

/**
 * 专用于 HLS (`.m3u8`) 与 DASH (`.mpd`) 自适应流媒体缓存的 Media3 `SimpleCache` 存储封装。
 *
 * Media3 `SimpleCache` store dedicated to HLS (`.m3u8`) and DASH (`.mpd`)
 * adaptive streaming manifests and segments, enforcing runtime `maxSingleFileBytes`
 * limits and TTL expiration.
 *
 * @property pinRegistry 线程安全的引用计数固定注册表。Thread-safe reference-counted pin registry.
 */
@UnstableApi
internal class HlsSimpleCacheStore(
    private val pinRegistry: CachePinRegistry,
) {
    private val lock = Any()
    private val cachesByDir = HashMap<String, Pair<SimpleCache, DynamicLruCacheEvictor>>()
    private var dbProvider: StandaloneDatabaseProvider? = null

    /** 默认按 `DataSpec.key` 或 URI 生成缓存键的工厂。Default cache key factory. */
    val cacheKeyFactory: CacheKeyFactory = CacheKeyFactory { dataSpec: DataSpec ->
        dataSpec.key ?: dataSpec.uri.toString()
    }

    /**
     * 获取或创建指定缓存根目录下的 `exo_simple_cache` 实例并同步上限。
     *
     * Returns or creates the `SimpleCache` under `<baseDir>/exo_simple_cache`.
     *
     * @param context Android 应用上下文。Android application context.
     * @param baseDir 缓存根目录。Cache root directory.
     * @param maxCacheBytes 缓存总容量上限（字节）。Maximum total cache bytes.
     * @return `(SimpleCache, DynamicLruCacheEvictor)` 对，初始化失败返回 `null`。Cache pair or `null`.
     */
    fun getOrCreate(
        context: Context,
        baseDir: File,
        maxCacheBytes: Long,
    ): Pair<SimpleCache, DynamicLruCacheEvictor>? {
        val exoDir = File(baseDir, "exo_simple_cache")
        val canonical = try {
            exoDir.canonicalPath
        } catch (_: Throwable) {
            exoDir.absolutePath
        }
        synchronized(lock) {
            cachesByDir[canonical]?.let { pair ->
                pair.second.maxBytes = maxCacheBytes
                return pair
            }
            return try {
                if (!exoDir.exists()) exoDir.mkdirs()
                val provider =
                    dbProvider ?: StandaloneDatabaseProvider(context.applicationContext).also {
                        dbProvider = it
                    }
                val evictor = DynamicLruCacheEvictor(maxCacheBytes, pinRegistry::isPinned)
                val cache = SimpleCache(exoDir, evictor, provider)
                val pair = Pair(cache, evictor)
                cachesByDir[canonical] = pair
                pair
            } catch (_: Throwable) {
                null
            }
        }
    }

    /**
     * 构建带实时写入字节上限保护的 Media3 `CacheDataSource.Factory`。
     *
     * Builds a Media3 `CacheDataSource.Factory` with runtime cumulative `maxSingleFileBytes`
     * enforcement (Bug #10 fix: aborts disk write even when initial `Content-Length` is unknown).
     *
     * @param context Android 应用上下文。Android application context.
     * @param baseDir 缓存根目录。Cache root directory.
     * @param upstreamFactory 上游数据源工厂。Upstream data source factory.
     * @param config 当前缓存配置。Active [CacheConfig].
     * @return 包装后的 [DataSource.Factory]。Wrapped [DataSource.Factory].
     */
    fun buildDataSourceFactory(
        context: Context,
        baseDir: File,
        upstreamFactory: DataSource.Factory,
        config: CacheConfig,
    ): DataSource.Factory {
        val cache =
            getOrCreate(context, baseDir, config.maxCacheBytes)?.first ?: return upstreamFactory
        val baseSinkFactory = CacheDataSink.Factory()
            .setCache(cache)
            .setFragmentSize(Long.MAX_VALUE)

        val boundedSinkFactory = DataSink.Factory {
            val delegate = baseSinkFactory.createDataSink()
            object : DataSink {
                private var writtenBytes = 0L

                /** 打开底层写入通道并校验单文件容量上限。Opens the underlying sink with single-file size checks. */
                override fun open(dataSpec: DataSpec) {
                    val limit = config.maxSingleFileBytes
                    if (limit <= 0L) throw IOException("Single file cache disabled")
                    if (dataSpec.length != C.LENGTH_UNSET.toLong() && dataSpec.length > limit) {
                        throw IOException("Media exceeds maxSingleFileBytes ($limit)")
                    }
                    val key = cacheKeyFactory.buildCacheKey(dataSpec)
                    val knownLen = ContentMetadata.getContentLength(cache.getContentMetadata(key))
                    if (knownLen != C.LENGTH_UNSET.toLong() && knownLen > limit) {
                        throw IOException("ContentLength ($knownLen) exceeds maxSingleFileBytes ($limit)")
                    }
                    writtenBytes = 0L
                    delegate.open(dataSpec)
                }

                /** 写入字节并实时累计校验不超过 `maxSingleFileBytes`。Writes bytes while enforcing cumulative size cap. */
                override fun write(buffer: ByteArray, offset: Int, length: Int) {
                    writtenBytes += length.toLong()
                    if (writtenBytes > config.maxSingleFileBytes) {
                        throw IOException("Cumulative bytes ($writtenBytes) exceeded maxSingleFileBytes")
                    }
                    delegate.write(buffer, offset, length)
                }

                /** 关闭底层写入通道。Closes the underlying cache sink. */
                override fun close() {
                    delegate.close()
                }
            }
        }

        return CacheDataSource.Factory()
            .setCache(cache)
            .setUpstreamDataSourceFactory(upstreamFactory)
            .setCacheReadDataSourceFactory(FileDataSource.Factory())
            .setCacheWriteDataSinkFactory(boundedSinkFactory)
            .setCacheKeyFactory(cacheKeyFactory)
            .setFlags(CacheDataSource.FLAG_IGNORE_CACHE_ON_ERROR)
    }

    /**
     * 检查 [cacheKey] 是否在 `SimpleCache` 中已完整缓存。
     *
     * Returns `true` if [cacheKey] is completely cached inside `SimpleCache`.
     *
     * @param context Android 上下文。Android context.
     * @param baseDir 缓存根目录。Cache root directory.
     * @param maxCacheBytes 缓存容量上限。Max cache bytes.
     * @param cacheKey 缓存键。Cache key.
     * @return 完整缓存返回 `true`。`true` if completely cached.
     */
    fun isCached(context: Context, baseDir: File, maxCacheBytes: Long, cacheKey: String): Boolean {
        val cache = getOrCreate(context, baseDir, maxCacheBytes)?.first ?: return false
        return try {
            val contentLength = ContentMetadata.getContentLength(cache.getContentMetadata(cacheKey))
            if (contentLength <= 0L) return false
            cache.getCachedBytes(cacheKey, 0L, contentLength) >= contentLength
        } catch (_: Throwable) {
            false
        }
    }

    /**
     * 返回 `SimpleCache` 当前占用的磁盘字节数。
     *
     * Returns disk bytes currently occupied by `SimpleCache`.
     *
     * @param context Android 上下文。Android context.
     * @param baseDir 缓存根目录。Cache root directory.
     * @param maxCacheBytes 缓存容量上限。Max cache bytes.
     * @return `SimpleCache` 已用字节数。Bytes used by `SimpleCache`.
     */
    fun getCacheSize(context: Context, baseDir: File, maxCacheBytes: Long): Long {
        val exoDir = File(baseDir, "exo_simple_cache")
        if (!exoDir.exists()) return 0L
        val cache = getOrCreate(context, baseDir, maxCacheBytes)?.first ?: return 0L
        return try {
            cache.cacheSpace.coerceAtLeast(0L)
        } catch (_: Throwable) {
            0L
        }
    }

    /**
     * 从 `SimpleCache` 中移除指定 [cacheKey]。
     *
     * Removes [cacheKey] from `SimpleCache`.
     *
     * @param context Android 上下文。Android context.
     * @param baseDir 缓存根目录。Cache root directory.
     * @param maxCacheBytes 缓存容量上限。Max cache bytes.
     * @param cacheKey 缓存键。Cache key.
     */
    fun removeCache(context: Context, baseDir: File, maxCacheBytes: Long, cacheKey: String) {
        val exoDir = File(baseDir, "exo_simple_cache")
        if (!exoDir.exists()) return
        val cache = getOrCreate(context, baseDir, maxCacheBytes)?.first ?: return
        try {
            cache.removeResource(cacheKey)
        } catch (_: Throwable) {
        }
    }

    /**
     * 清空 `SimpleCache` 中所有未被固定的资源。
     *
     * Clears all non-pinned resources from `SimpleCache`.
     *
     * @param context Android 上下文。Android context.
     * @param baseDir 缓存根目录。Cache root directory.
     * @param maxCacheBytes 缓存容量上限。Max cache bytes.
     */
    fun clearCache(context: Context, baseDir: File, maxCacheBytes: Long) {
        val exoDir = File(baseDir, "exo_simple_cache")
        if (!exoDir.exists()) return
        val cache = getOrCreate(context, baseDir, maxCacheBytes)?.first ?: return
        try {
            for (key in HashSet(cache.keys)) {
                if (pinRegistry.isPinned(key)) continue
                try {
                    cache.removeResource(key)
                } catch (_: Throwable) {
                }
            }
        } catch (_: Throwable) {
        }
    }

    /**
     * 清理 `SimpleCache` 中所有超过 [maxCacheAgeMs] 且未被固定的过期资源，返回释放总字节数。
     *
     * Purges non-pinned expired spans from `SimpleCache` and returns freed bytes.
     *
     * @param context Android 上下文。Android context.
     * @param baseDir 缓存根目录。Cache root directory.
     * @param maxCacheBytes 缓存容量上限。Max cache bytes.
     * @param maxCacheAgeMs 最大缓存存活时长（毫秒）。Maximum cache age in ms.
     * @return 释放的磁盘总字节数。Total freed bytes.
     */
    fun clearExpiredCache(
        context: Context,
        baseDir: File,
        maxCacheBytes: Long,
        maxCacheAgeMs: Long,
    ): Long {
        val exoDir = File(baseDir, "exo_simple_cache")
        if (!exoDir.exists()) return 0L
        val cache = getOrCreate(context, baseDir, maxCacheBytes)?.first ?: return 0L
        val nowMs = System.currentTimeMillis()
        var freed = 0L
        try {
            for (key in HashSet(cache.keys)) {
                if (pinRegistry.isPinned(key)) continue
                val spans = cache.getCachedSpans(key)
                if (spans.isEmpty()) continue
                val latestTouch = spans.maxOf { it.lastTouchTimestamp }
                if (CacheEvictionManager.isExpired(latestTouch, maxCacheAgeMs, nowMs)) {
                    val keyBytes = spans.sumOf { it.length.coerceAtLeast(0L) }
                    try {
                        cache.removeResource(key)
                        freed += keyBytes
                    } catch (_: Throwable) {
                    }
                }
            }
        } catch (_: Throwable) {
        }
        return freed
    }
}
