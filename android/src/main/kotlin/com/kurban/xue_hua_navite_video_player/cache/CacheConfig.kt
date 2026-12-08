package com.kurban.xue_hua_navite_video_player.cache

import com.kurban.xue_hua_navite_video_player.CacheConfigRequest

/**
 * Android 端媒体磁盘缓存与多线程分片下载配置快照（与 Dart 侧 `VideoCacheConfig` 一一对应）。
 *
 * Immutable Android media cache and multi-threaded segmented download configuration
 * mirroring Dart's `VideoCacheConfig`.
 *
 * @property enabled 是否全局启用磁盘缓存。Whether disk caching is globally enabled.
 * @property maxCacheBytes 磁盘缓存总容量上限（字节）。Maximum total disk cache size in bytes.
 * @property maxSingleFileBytes 单文件允许写入缓存的最大字节数。Maximum single-file size in bytes.
 * @property cacheDir 可选自定义缓存根目录路径。Optional custom cache root directory path.
 * @property enableSegmentedDownload 是否启用多线程分片下载。Whether segmented downloading is enabled.
 * @property concurrentDownloadThreads 单媒体最大并发下载线程数（`1..16`）。Max concurrent download threads (`1..16`).
 * @property segmentSizeBytes 固定分片大小（字节，默认 2 MiB）。Fixed segment size in bytes (default 2 MiB).
 * @property minSegmentedFileSizeBytes 启用多线程分片下载的最小文件体积阈值（字节）。Min file size for segmented mode.
 * @property prefetchAheadSegments 在线播放前瞻并发预取分片数。Lookahead segments to prefetch ahead of cursor.
 * @property connectTimeoutMs HTTP 连接建立超时（毫秒）。HTTP connect timeout in milliseconds.
 * @property readTimeoutMs HTTP Socket 读取超时（毫秒）。HTTP socket read timeout in milliseconds.
 * @property maxRetryCount 单分片瞬时错误最大重试次数。Max retry count per chunk on transient errors.
 * @property retryBaseDelayMs 指数退避重试基础延迟（毫秒）。Base exponential retry backoff delay in ms.
 * @property maxConcurrentPrecacheTasks 全局并发预加载任务上限。Global max concurrent precache tasks.
 * @property defaultHeaders 可选全局默认 HTTP 请求头。Optional global default HTTP headers.
 * @property maxCacheAgeMs 可选缓存 TTL 过期时间（毫秒，`null` 表示永不过期）。Optional TTL in ms (`null` never expires).
 * @property validateContentIntegrity 断点续传时是否校验 `ETag` / `Last-Modified` / `Content-Length`。
 *   Whether to validate `ETag` / `Last-Modified` / `Content-Length` integrity on resume.
 */
internal data class CacheConfig(
    val enabled: Boolean = true,
    val maxCacheBytes: Long = DEFAULT_MAX_CACHE_BYTES,
    val maxSingleFileBytes: Long = DEFAULT_MAX_SINGLE_FILE_BYTES,
    val cacheDir: String? = null,
    val enableSegmentedDownload: Boolean = true,
    val concurrentDownloadThreads: Int = DEFAULT_CONCURRENT_THREADS,
    val segmentSizeBytes: Long = DEFAULT_SEGMENT_SIZE_BYTES,
    val minSegmentedFileSizeBytes: Long = DEFAULT_MIN_SEGMENTED_FILE_BYTES,
    val prefetchAheadSegments: Int = DEFAULT_PREFETCH_AHEAD_SEGMENTS,
    val connectTimeoutMs: Int = DEFAULT_CONNECT_TIMEOUT_MS,
    val readTimeoutMs: Int = DEFAULT_READ_TIMEOUT_MS,
    val maxRetryCount: Int = DEFAULT_MAX_RETRY_COUNT,
    val retryBaseDelayMs: Long = DEFAULT_RETRY_BASE_DELAY_MS,
    val maxConcurrentPrecacheTasks: Int = DEFAULT_MAX_CONCURRENT_PRECACHE_TASKS,
    val defaultHeaders: Map<String, String>? = null,
    val maxCacheAgeMs: Long? = null,
    val validateContentIntegrity: Boolean = true,
) {
    /**
     * 伴生对象：定义 Android 缓存引擎默认参数常量与 Pigeon 请求转换方法。
     *
     * Companion object holding default constants and Pigeon request conversion helpers.
     */
    companion object {
        /** 默认最大磁盘缓存总容量（512 MiB）。Default max total cache size (512 MiB). */
        const val DEFAULT_MAX_CACHE_BYTES: Long = 512L * 1024L * 1024L

        /** 默认单文件缓存上限（256 MiB）。Default max single-file cache size (256 MiB). */
        const val DEFAULT_MAX_SINGLE_FILE_BYTES: Long = 256L * 1024L * 1024L

        /** 默认单媒体并发下载线程数（3）。Default concurrent download threads per media item (3). */
        const val DEFAULT_CONCURRENT_THREADS: Int = 3

        /** 默认固定分片大小（2 MiB）。Default fixed segment size (2 MiB). */
        const val DEFAULT_SEGMENT_SIZE_BYTES: Long = 2L * 1024L * 1024L

        /** 允许的最小分片大小（256 KiB）。Minimum allowed segment size (256 KiB). */
        const val MIN_SEGMENT_SIZE_BYTES: Long = 256L * 1024L

        /** 默认启用多线程分片的最小文件体积阈值（4 MiB）。Default min segmented file size (4 MiB). */
        const val DEFAULT_MIN_SEGMENTED_FILE_BYTES: Long = 4L * 1024L * 1024L

        /** 默认前瞻预取分片数（3）。Default lookahead prefetch segments (3). */
        const val DEFAULT_PREFETCH_AHEAD_SEGMENTS: Int = 3

        /** 默认 HTTP 连接超时（15 秒）。Default HTTP connect timeout (15s). */
        const val DEFAULT_CONNECT_TIMEOUT_MS: Int = 15_000

        /** 默认 HTTP 读取超时（20 秒）。Default HTTP read timeout (20s). */
        const val DEFAULT_READ_TIMEOUT_MS: Int = 20_000

        /** 默认最大重试次数（3）。Default max retry count (3). */
        const val DEFAULT_MAX_RETRY_COUNT: Int = 3

        /** 默认退避基础延迟（500 毫秒）。Default retry backoff base delay (500ms). */
        const val DEFAULT_RETRY_BASE_DELAY_MS: Long = 500L

        /** 默认全局并发预加载任务上限（2）。Default global max concurrent precache tasks (2). */
        const val DEFAULT_MAX_CONCURRENT_PRECACHE_TASKS: Int = 2

        /**
         * 将 Pigeon [CacheConfigRequest] 转换为经过边界钳制的 [CacheConfig] 实例。
         *
         * Converts a Pigeon [CacheConfigRequest] into a clamped [CacheConfig] instance.
         *
         * @param request 来自 Flutter 侧的缓存配置请求。Incoming Pigeon cache config request.
         * @return 规范化后的 [CacheConfig] 对象。Normalized [CacheConfig] instance.
         */
        fun fromRequest(request: CacheConfigRequest): CacheConfig {
            return CacheConfig(
                enabled = request.enabled,
                maxCacheBytes = request.maxCacheBytes.coerceAtLeast(0L),
                maxSingleFileBytes = request.maxSingleFileBytes.coerceAtLeast(0L),
                cacheDir = request.cacheDir?.takeIf { it.isNotBlank() },
                enableSegmentedDownload = request.enableSegmentedDownload,
                concurrentDownloadThreads = request.concurrentDownloadThreads.toInt()
                    .coerceIn(1, 16),
                segmentSizeBytes = request.segmentSizeBytes.coerceAtLeast(MIN_SEGMENT_SIZE_BYTES),
                minSegmentedFileSizeBytes = request.minSegmentedFileSizeBytes.coerceAtLeast(0L),
                prefetchAheadSegments = request.prefetchAheadSegments.toInt().coerceAtLeast(0),
                connectTimeoutMs = request.connectTimeoutMs.toInt().coerceAtLeast(1_000),
                readTimeoutMs = request.readTimeoutMs.toInt().coerceAtLeast(1_000),
                maxRetryCount = request.maxRetryCount.toInt().coerceAtLeast(0),
                retryBaseDelayMs = request.retryBaseDelayMs.coerceAtLeast(0L),
                maxConcurrentPrecacheTasks = request.maxConcurrentPrecacheTasks.toInt()
                    .coerceAtLeast(1),
                defaultHeaders = request.defaultHeaders?.takeIf { it.isNotEmpty() },
                maxCacheAgeMs = request.maxCacheAgeMs?.takeIf { it > 0L },
                validateContentIntegrity = request.validateContentIntegrity,
            )
        }
    }
}
