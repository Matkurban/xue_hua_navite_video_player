import Foundation

/// Apple（iOS / macOS）媒体磁盘缓存与多线程分片下载配置快照（与 Dart `VideoCacheConfig` 一一对应）。
///
/// Immutable Apple (iOS / macOS) media cache and multi-threaded segmented download
/// configuration mirroring Dart's `VideoCacheConfig`.
struct CacheConfig: Sendable {
    /// 默认最大磁盘缓存总容量（512 MiB）。Default max total cache capacity (512 MiB).
    static let defaultMaxCacheBytes: Int64 = 512 * 1024 * 1024
    /// 默认单文件缓存上限（256 MiB）。Default max single-file cache size (256 MiB).
    static let defaultMaxSingleFileBytes: Int64 = 256 * 1024 * 1024
    /// 默认单媒体并发下载线程数（3）。Default concurrent download threads per media item (3).
    static let defaultConcurrentThreads: Int = 3
    /// 默认固定分片大小（2 MiB）。Default fixed segment size (2 MiB).
    static let defaultSegmentSizeBytes: Int64 = 2 * 1024 * 1024
    /// 允许的最小分片大小（256 KiB）。Minimum allowed segment size (256 KiB).
    static let minSegmentSizeBytes: Int64 = 256 * 1024
    /// 默认启用多线程分片的最小文件体积阈值（4 MiB）。Default min segmented file size (4 MiB).
    static let defaultMinSegmentedFileSizeBytes: Int64 = 4 * 1024 * 1024
    /// 默认前瞻预取分片数（3）。Default lookahead prefetch segment count (3).
    static let defaultPrefetchAheadSegments: Int = 3
    /// 默认 HTTP 连接超时（15 秒）。Default HTTP connect timeout (15s).
    static let defaultConnectTimeoutMs: Int64 = 15_000
    /// 默认 HTTP 读取超时（20 秒）。Default HTTP read timeout (20s).
    static let defaultReadTimeoutMs: Int64 = 20_000
    /// 默认单分片最大重试次数（3）。Default max retry count per chunk (3).
    static let defaultMaxRetryCount: Int = 3
    /// 默认指数退避基础延迟（500 毫秒）。Default exponential retry backoff base delay (500ms).
    static let defaultRetryBaseDelayMs: Int64 = 500
    /// 默认全局并发预加载任务上限（2）。Default global max concurrent precache tasks (2).
    static let defaultMaxConcurrentPrecacheTasks: Int = 2

    /// 是否全局启用磁盘缓存。Whether disk caching is globally enabled.
    let enabled: Bool
    /// 磁盘缓存总容量上限（字节）。Maximum total disk cache capacity in bytes.
    let maxCacheBytes: Int64
    /// 单文件缓存上限（字节）。Maximum single-file cache size in bytes.
    let maxSingleFileBytes: Int64
    /// 可选自定义缓存根目录路径。Optional custom cache root directory path.
    let cacheDir: String?
    /// 是否启用多线程分片下载。Whether multi-threaded segmented download is enabled.
    let enableSegmentedDownload: Bool
    /// 单媒体最大并发下载线程数（`1..16`）。Maximum concurrent chunk threads (`1..16`).
    let concurrentDownloadThreads: Int
    /// 固定分片大小（字节）。Fixed segment size in bytes.
    let segmentSizeBytes: Int64
    /// 启用多线程分片下载的最小文件体积阈值（字节）。Min file size for segmented mode.
    let minSegmentedFileSizeBytes: Int64
    /// 在线播放前瞻并发预取分片数。Lookahead prefetch segment count.
    let prefetchAheadSegments: Int
    /// HTTP 连接超时（毫秒）。HTTP connect timeout in ms.
    let connectTimeoutMs: Int64
    /// HTTP 读取超时（毫秒）。HTTP read timeout in ms.
    let readTimeoutMs: Int64
    /// 单分片最大重试次数。Maximum retry attempts per chunk.
    let maxRetryCount: Int
    /// 指数退避基础延迟（毫秒）。Base retry backoff delay in ms.
    let retryBaseDelayMs: Int64
    /// 全局并发预加载任务上限。Maximum concurrent precache tasks.
    let maxConcurrentPrecacheTasks: Int
    /// 可选全局默认 HTTP 请求头。Optional global default HTTP headers.
    let defaultHeaders: [String: String]?
    /// 可选缓存 TTL 过期时间（毫秒，`nil` 表示永不过期）。Optional cache TTL in ms.
    let maxCacheAgeMs: Int64?
    /// 断点续传时是否校验 `ETag` / `Last-Modified` / `Content-Length` 一致性。
    /// Whether to validate `ETag` / `Last-Modified` / `Content-Length` on resume.
    let validateContentIntegrity: Bool

    /// 创建默认配置实例。
    ///
    /// Creates a [CacheConfig] instance with default or custom values.
    ///
    /// - Parameters:
    ///   - enabled: 是否全局启用磁盘缓存。Whether caching is enabled globally.
    ///   - maxCacheBytes: 总容量上限（字节）。Max total cache size in bytes.
    ///   - maxSingleFileBytes: 单文件上限（字节）。Max single-file cache size in bytes.
    ///   - cacheDir: 可选自定义缓存目录。Optional custom cache directory.
    ///   - enableSegmentedDownload: 是否启用多线程分片下载。Whether segmented downloading is enabled.
    ///   - concurrentDownloadThreads: 并发下载线程数。Concurrent download threads.
    ///   - segmentSizeBytes: 固定分片大小（字节）。Fixed segment size in bytes.
    ///   - minSegmentedFileSizeBytes: 启用分片的最小文件体积。Min file size for segmented mode.
    ///   - prefetchAheadSegments: 前瞻预取分片数。Lookahead segment count.
    ///   - connectTimeoutMs: 连接超时（毫秒）。Connect timeout in ms.
    ///   - readTimeoutMs: 读取超时（毫秒）。Read timeout in ms.
    ///   - maxRetryCount: 最大重试次数。Max retry attempts.
    ///   - retryBaseDelayMs: 基础退避延迟（毫秒）。Base retry backoff delay in ms.
    ///   - maxConcurrentPrecacheTasks: 全局并发预加载任务上限。Max concurrent precache tasks.
    ///   - defaultHeaders: 可选全局默认 HTTP 请求头。Optional default HTTP headers.
    ///   - maxCacheAgeMs: 可选缓存 TTL（毫秒）。Optional cache TTL in ms.
    ///   - validateContentIntegrity: 是否校验断点续传一致性。Whether to validate content integrity.
    init(
        enabled: Bool = true,
        maxCacheBytes: Int64 = CacheConfig.defaultMaxCacheBytes,
        maxSingleFileBytes: Int64 = CacheConfig.defaultMaxSingleFileBytes,
        cacheDir: String? = nil,
        enableSegmentedDownload: Bool = true,
        concurrentDownloadThreads: Int = CacheConfig.defaultConcurrentThreads,
        segmentSizeBytes: Int64 = CacheConfig.defaultSegmentSizeBytes,
        minSegmentedFileSizeBytes: Int64 = CacheConfig.defaultMinSegmentedFileSizeBytes,
        prefetchAheadSegments: Int = CacheConfig.defaultPrefetchAheadSegments,
        connectTimeoutMs: Int64 = CacheConfig.defaultConnectTimeoutMs,
        readTimeoutMs: Int64 = CacheConfig.defaultReadTimeoutMs,
        maxRetryCount: Int = CacheConfig.defaultMaxRetryCount,
        retryBaseDelayMs: Int64 = CacheConfig.defaultRetryBaseDelayMs,
        maxConcurrentPrecacheTasks: Int = CacheConfig.defaultMaxConcurrentPrecacheTasks,
        defaultHeaders: [String: String]? = nil,
        maxCacheAgeMs: Int64? = nil,
        validateContentIntegrity: Bool = true
    ) {
        self.enabled = enabled
        self.maxCacheBytes = max(0, maxCacheBytes)
        self.maxSingleFileBytes = max(0, maxSingleFileBytes)
        self.cacheDir = (cacheDir?.isEmpty == false) ? cacheDir : nil
        self.enableSegmentedDownload = enableSegmentedDownload
        self.concurrentDownloadThreads = min(max(concurrentDownloadThreads, 1), 16)
        self.segmentSizeBytes = max(CacheConfig.minSegmentSizeBytes, segmentSizeBytes)
        self.minSegmentedFileSizeBytes = max(0, minSegmentedFileSizeBytes)
        self.prefetchAheadSegments = max(0, prefetchAheadSegments)
        self.connectTimeoutMs = max(1_000, connectTimeoutMs)
        self.readTimeoutMs = max(1_000, readTimeoutMs)
        self.maxRetryCount = max(0, maxRetryCount)
        self.retryBaseDelayMs = max(0, retryBaseDelayMs)
        self.maxConcurrentPrecacheTasks = max(1, maxConcurrentPrecacheTasks)
        self.defaultHeaders = (defaultHeaders?.isEmpty == false) ? defaultHeaders : nil
        self.maxCacheAgeMs = (maxCacheAgeMs != nil && maxCacheAgeMs! > 0) ? maxCacheAgeMs : nil
        self.validateContentIntegrity = validateContentIntegrity
    }

    /// 从 Pigeon `CacheConfigRequest` 构建边界钳制后的 `CacheConfig`。
    ///
    /// Builds a clamped `CacheConfig` from an incoming Pigeon `CacheConfigRequest`.
    ///
    /// - Parameter request: 来自 Flutter 侧的缓存配置请求。Incoming Pigeon request.
    /// - Returns: 规范化后的 `CacheConfig` 实例。Normalized `CacheConfig`.
    static func fromRequest(_ request: CacheConfigRequest) -> CacheConfig {
        return CacheConfig(
            enabled: request.enabled,
            maxCacheBytes: request.maxCacheBytes,
            maxSingleFileBytes: request.maxSingleFileBytes,
            cacheDir: request.cacheDir,
            enableSegmentedDownload: request.enableSegmentedDownload,
            concurrentDownloadThreads: Int(request.concurrentDownloadThreads),
            segmentSizeBytes: request.segmentSizeBytes,
            minSegmentedFileSizeBytes: request.minSegmentedFileSizeBytes,
            prefetchAheadSegments: Int(request.prefetchAheadSegments),
            connectTimeoutMs: request.connectTimeoutMs,
            readTimeoutMs: request.readTimeoutMs,
            maxRetryCount: Int(request.maxRetryCount),
            retryBaseDelayMs: request.retryBaseDelayMs,
            maxConcurrentPrecacheTasks: Int(request.maxConcurrentPrecacheTasks),
            defaultHeaders: request.defaultHeaders,
            maxCacheAgeMs: request.maxCacheAgeMs,
            validateContentIntegrity: request.validateContentIntegrity
        )
    }
}
