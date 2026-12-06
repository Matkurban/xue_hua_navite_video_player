import 'package:flutter/foundation.dart';

/// 网络媒体磁盘缓存与多线程分片下载全局配置。
///
/// Global configuration for on-disk network media caching and multi-threaded
/// segmented downloading across all supported platforms.
@immutable
class VideoCacheConfig {
  /// 默认最大磁盘缓存总容量（512 MiB）。
  ///
  /// Default maximum total disk cache capacity (512 MiB).
  static const int defaultMaxCacheBytes = 512 * 1024 * 1024;

  /// 默认单个视频允许写入缓存的最大字节数（256 MiB）。
  ///
  /// Default maximum byte size of a single media file eligible for caching (256 MiB).
  static const int defaultMaxSingleFileBytes = 256 * 1024 * 1024;

  /// 默认是否启用多线程分片下载（`true`）。
  ///
  /// Default flag controlling multi-threaded segmented downloads (`true`).
  static const bool defaultEnableSegmentedDownload = true;

  /// 默认单媒体最大并发下载线程数（`3`）。
  ///
  /// Default maximum concurrent chunk worker threads per media item (`3`).
  static const int defaultConcurrentDownloadThreads = 3;

  /// 默认固定分片大小（2 MiB）。
  ///
  /// Default fixed segment size in bytes (2 MiB).
  static const int defaultSegmentSizeBytes = 2 * 1024 * 1024;

  /// 允许配置的最小分片大小（256 KiB）。
  ///
  /// Minimum allowed segment size in bytes (256 KiB).
  static const int minSegmentSizeBytes = 256 * 1024;

  /// 默认启用多线程分片下载的最小文件体积阈值（4 MiB）。
  ///
  /// Default minimum file size in bytes required to enable segmented downloading (4 MiB).
  static const int defaultMinSegmentedFileSizeBytes = 4 * 1024 * 1024;

  /// 默认播放游标前方并发预取的分片数量（`3`）。
  ///
  /// Default number of upcoming segments ahead of the playback cursor to prefetch (`3`).
  static const int defaultPrefetchAheadSegments = 3;

  /// 默认 HTTP 连接建立超时时长（15 秒）。
  ///
  /// Default HTTP connection establishment timeout (15 seconds).
  static const Duration defaultConnectTimeout = Duration(seconds: 15);

  /// 默认 HTTP 读取超时时长（20 秒）。
  ///
  /// Default HTTP socket read timeout (20 seconds).
  static const Duration defaultReadTimeout = Duration(seconds: 20);

  /// 默认单分片瞬时错误最大重试次数（`3`）。
  ///
  /// Default maximum retry attempts per segment on transient errors (`3`).
  static const int defaultMaxRetryCount = 3;

  /// 默认指数退避基础延迟（500 毫秒）。
  ///
  /// Default base delay for exponential retry backoff (500 ms).
  static const Duration defaultRetryBaseDelay = Duration(milliseconds: 500);

  /// 默认全局并发预加载任务上限（`2`）。
  ///
  /// Default global maximum concurrent precache tasks (`2`).
  static const int defaultMaxConcurrentPrecacheTasks = 2;

  /// 默认是否校验断点续传内容一致性（`true`）。
  ///
  /// Default flag for `ETag` / `Last-Modified` / `Content-Length` integrity checks (`true`).
  static const bool defaultValidateContentIntegrity = true;

  /// 是否全局启用网络视频与实况照片磁盘缓存（默认 `true`）。
  ///
  /// Whether disk caching is enabled globally for network media sources (defaults to `true`).
  final bool enabled;

  /// 磁盘缓存总容量上限（字节，默认 512 MiB）。超出后按 LRU 自动淘汰非活跃缓存。
  ///
  /// Maximum total disk cache size in bytes before LRU eviction kicks in.
  final int maxCacheBytes;

  /// 单个媒体文件允许写入缓存的最大体积（字节，默认 256 MiB）。
  /// 超过该阈值的超大长视频将自动旁路直连，避免单个视频挤占整个缓存池。
  ///
  /// Maximum size in bytes of a single media file eligible to be written to disk cache.
  final int maxSingleFileBytes;

  /// 自定义磁盘缓存根目录路径；为 `null` 时默认使用系统临时目录下的插件专属缓存目录。
  ///
  /// Optional custom root directory path for cached media files.
  final String? cacheDirectory;

  /// 全局自定义缓存键生成器。
  ///
  /// 适用于带动态防盗链签名的云存储地址（如 OSS / S3 / CDN URL 中的临时 `sign`、`token`、`t` 参数），
  /// 可将不同签名周期的 [Uri] 映射为同一稳定字符串以保持缓存命中。
  ///
  /// Optional callback that maps a network [Uri] into a stable cache identity string.
  final String Function(Uri uri)? cacheKeyBuilder;

  /// 是否全局启用多线程分片并发下载（默认 `true`）。
  ///
  /// Whether multi-threaded segmented downloading is globally enabled (defaults to `true`).
  final bool enableSegmentedDownload;

  /// 单个媒体允许同时运行的并发分片下载线程数（范围 `1..16`，默认 `3`）。
  ///
  /// Maximum concurrent chunk worker threads per media item (`1..16`, defaults to `3`).
  final int concurrentDownloadThreads;

  /// 固定分片大小（字节，必须 `>= 256 KiB`，默认 `2 MiB`）。
  ///
  /// Fixed chunk size in bytes (`>= 256 KiB`, defaults to `2 MiB`).
  final int segmentSizeBytes;

  /// 启用多线程分片下载的最小文件体积阈值（字节，默认 `4 MiB`）。
  /// 小于该阈值的文件自动回退单连接下载以避免额外握手开销。
  ///
  /// Minimum file size in bytes to engage multi-threaded segmented downloading
  /// (smaller files use single-connection download to avoid extra round-trip overhead).
  final int minSegmentedFileSizeBytes;

  /// 在线播放时位于当前播放游标前方并发预取的分片数量（必须 `>= 0`，默认 `3`）。
  ///
  /// Number of upcoming segments ahead of the active playback cursor to prefetch concurrently.
  final int prefetchAheadSegments;

  /// HTTP 建立连接超时时长（必须大于 `Duration.zero`，默认 15 秒）。
  ///
  /// HTTP connection establishment timeout (must be `> Duration.zero`).
  final Duration connectTimeout;

  /// HTTP Socket 读取/分片停滞超时时长（必须大于 `Duration.zero`，默认 20 秒）。
  ///
  /// HTTP socket read / chunk stall timeout (must be `> Duration.zero`).
  final Duration readTimeout;

  /// 单个分片遭遇瞬时网络错误（5xx、429、408、超时、断连）时的最大重试次数（默认 `3`）。
  ///
  /// Maximum retry attempts per chunk on transient errors (5xx, 429, 408, socket timeout).
  final int maxRetryCount;

  /// 指数退避重试的基础延迟时间（默认 500 毫秒；实际延迟 `base * 2^(attempt-1)` 并附加随机抖动）。
  ///
  /// Base delay for exponential retry backoff (`base * 2^(attempt-1)` plus jitter).
  final Duration retryBaseDelay;

  /// 全局并发 `precache` 预加载任务队列上限（必须 `>= 1`，默认 `2`）。
  ///
  /// Global concurrency cap for simultaneous `precache` tasks (`>= 1`, defaults to `2`).
  final int maxConcurrentPrecacheTasks;

  /// 可选全局默认 HTTP 请求头（与单源 `headers` 合并，单源请求头按大小写不敏感优先覆盖全局）。
  ///
  /// Optional global default HTTP headers merged with per-source headers (per-source overrides case-insensitively).
  final Map<String, String>? defaultHeaders;

  /// 可选缓存有效期 TTL（`null` 表示永不过期；非空时必须大于 `Duration.zero`）。
  ///
  /// Optional cache TTL (`null` never expires; if non-null must be `> Duration.zero`).
  final Duration? maxCacheAge;

  /// 断点续传时是否校验 `ETag` / `Last-Modified` / `Content-Length` 一致性（默认 `true`）。
  /// 不一致时自动清理旧 `.part` 目录并重新下载，防止跨版本字节拼接损坏文件。
  ///
  /// Whether to validate `ETag` / `Last-Modified` / `Content-Length` on resume and reset
  /// stale `.part` directories on mismatch (defaults to `true`).
  final bool validateContentIntegrity;

  /// 创建磁盘缓存与多线程分片下载配置对象。
  ///
  /// Creates a [VideoCacheConfig] instance.
  ///
  /// - [enabled]：是否全局启用磁盘缓存，默认 `true`。Whether caching is enabled globally.
  /// - [maxCacheBytes]：磁盘缓存总容量上限（字节，必须 `>= 0`）。Maximum total cache size in bytes.
  /// - [maxSingleFileBytes]：单文件缓存上限（字节，必须 `>= 0`）。Maximum single-file cache size in bytes.
  /// - [cacheDirectory]：可选自定义缓存目录路径。Optional custom cache directory.
  /// - [cacheKeyBuilder]：可选稳定缓存键生成回调。Optional stable cache-key builder.
  /// - [enableSegmentedDownload]：是否启用多线程分片下载，默认 `true`。Whether segmented downloading is enabled.
  /// - [concurrentDownloadThreads]：单媒体最大并发线程数（`1..16`，默认 `3`）。Max concurrent download threads.
  /// - [segmentSizeBytes]：固定分片大小（`>= 256 KiB`，默认 `2 MiB`）。Fixed segment size in bytes.
  /// - [minSegmentedFileSizeBytes]：启用多线程分片的最小文件体积（`>= 0`，默认 `4 MiB`）。Min file size for segmented mode.
  /// - [prefetchAheadSegments]：播放前瞻并发预取分片数（`>= 0`，默认 `3`）。Lookahead prefetch segments.
  /// - [connectTimeout]：HTTP 连接超时（`> Duration.zero`，默认 15s）。HTTP connect timeout.
  /// - [readTimeout]：HTTP 读取超时（`> Duration.zero`，默认 20s）。HTTP read timeout.
  /// - [maxRetryCount]：分片最大重试次数（`>= 0`，默认 `3`）。Max retry attempts per chunk.
  /// - [retryBaseDelay]：指数退避基础延迟（`>= Duration.zero`，默认 500ms）。Base retry backoff delay.
  /// - [maxConcurrentPrecacheTasks]：全局并发预加载任务上限（`>= 1`，默认 `2`）。Max concurrent precache tasks.
  /// - [defaultHeaders]：可选全局默认 HTTP 请求头。Optional global default HTTP headers.
  /// - [maxCacheAge]：可选缓存 TTL（非空时必须 `> Duration.zero`）。Optional cache TTL.
  /// - [validateContentIntegrity]：是否校验断点续传一致性（默认 `true`）。Whether to validate content integrity.
  // Non-const so runtime assertions can validate positive/non-negative Duration bounds.
  // ignore: prefer_const_constructors_in_immutables
  VideoCacheConfig({
    this.enabled = true,
    this.maxCacheBytes = defaultMaxCacheBytes,
    this.maxSingleFileBytes = defaultMaxSingleFileBytes,
    this.cacheDirectory,
    this.cacheKeyBuilder,
    this.enableSegmentedDownload = defaultEnableSegmentedDownload,
    this.concurrentDownloadThreads = defaultConcurrentDownloadThreads,
    this.segmentSizeBytes = defaultSegmentSizeBytes,
    this.minSegmentedFileSizeBytes = defaultMinSegmentedFileSizeBytes,
    this.prefetchAheadSegments = defaultPrefetchAheadSegments,
    this.connectTimeout = defaultConnectTimeout,
    this.readTimeout = defaultReadTimeout,
    this.maxRetryCount = defaultMaxRetryCount,
    this.retryBaseDelay = defaultRetryBaseDelay,
    this.maxConcurrentPrecacheTasks = defaultMaxConcurrentPrecacheTasks,
    this.defaultHeaders,
    this.maxCacheAge,
    this.validateContentIntegrity = defaultValidateContentIntegrity,
  }) : assert(maxCacheBytes >= 0, 'maxCacheBytes must be >= 0'),
       assert(maxSingleFileBytes >= 0, 'maxSingleFileBytes must be >= 0'),
       assert(
         concurrentDownloadThreads >= 1 && concurrentDownloadThreads <= 16,
         'concurrentDownloadThreads must be within 1..16',
       ),
       assert(
         segmentSizeBytes >= minSegmentSizeBytes,
         'segmentSizeBytes must be >= 256 KiB (262144)',
       ),
       assert(minSegmentedFileSizeBytes >= 0, 'minSegmentedFileSizeBytes must be >= 0'),
       assert(prefetchAheadSegments >= 0, 'prefetchAheadSegments must be >= 0'),
       assert(
         connectTimeout > Duration.zero,
         'connectTimeout must be > Duration.zero',
       ),
       assert(readTimeout > Duration.zero, 'readTimeout must be > Duration.zero'),
       assert(maxRetryCount >= 0, 'maxRetryCount must be >= 0'),
       assert(retryBaseDelay >= Duration.zero, 'retryBaseDelay must be >= Duration.zero'),
       assert(maxConcurrentPrecacheTasks >= 1, 'maxConcurrentPrecacheTasks must be >= 1'),
       assert(
         maxCacheAge == null || maxCacheAge > Duration.zero,
         'maxCacheAge must be > Duration.zero when provided',
       );

  /// 创建修改部分字段后的新配置。
  ///
  /// Creates a copy of this configuration with the given fields replaced.
  ///
  /// - [enabled]：替换后的缓存总开关。Updated enabled flag.
  /// - [maxCacheBytes]：替换后的总容量上限（字节）。Updated total capacity limit.
  /// - [maxSingleFileBytes]：替换后的单文件上限（字节）。Updated single-file size limit.
  /// - [cacheDirectory]：替换后的缓存目录路径。Updated cache directory path.
  /// - [clearCacheDirectory]：为 `true` 时显式清空 [cacheDirectory] 为 `null`。Clears [cacheDirectory] when `true`.
  /// - [cacheKeyBuilder]：替换后的缓存键生成器。Updated cache key builder.
  /// - [clearCacheKeyBuilder]：为 `true` 时显式清空 [cacheKeyBuilder] 为 `null`。Clears [cacheKeyBuilder] when `true`.
  /// - [enableSegmentedDownload]：替换后的多线程分片开关。Updated segmented download flag.
  /// - [concurrentDownloadThreads]：替换后的并发下载线程数。Updated concurrent thread count.
  /// - [segmentSizeBytes]：替换后的固定分片大小（字节）。Updated segment size in bytes.
  /// - [minSegmentedFileSizeBytes]：替换后的最小分片文件阈值（字节）。Updated min segmented file size.
  /// - [prefetchAheadSegments]：替换后的前瞻预取分片数。Updated lookahead segment count.
  /// - [connectTimeout]：替换后的连接超时。Updated connect timeout.
  /// - [readTimeout]：替换后的读取超时。Updated read timeout.
  /// - [maxRetryCount]：替换后的最大重试次数。Updated max retry count.
  /// - [retryBaseDelay]：替换后的基础退避延迟。Updated base retry delay.
  /// - [maxConcurrentPrecacheTasks]：替换后的全局并发预热任务上限。Updated max concurrent precache tasks.
  /// - [defaultHeaders]：替换后的全局默认 HTTP 请求头。Updated default HTTP headers.
  /// - [clearDefaultHeaders]：为 `true` 时显式清空 [defaultHeaders] 为 `null`。Clears [defaultHeaders] when `true`.
  /// - [maxCacheAge]：替换后的缓存 TTL。Updated max cache age TTL.
  /// - [clearMaxCacheAge]：为 `true` 时显式清空 [maxCacheAge] 为 `null`。Clears [maxCacheAge] when `true`.
  /// - [validateContentIntegrity]：替换后的内容一致性校验开关。Updated content integrity check flag.
  ///
  /// 返回值 / Returns：合并修改后的新 [VideoCacheConfig] 实例。Updated [VideoCacheConfig] copy.
  VideoCacheConfig copyWith({
    bool? enabled,
    int? maxCacheBytes,
    int? maxSingleFileBytes,
    String? cacheDirectory,
    bool clearCacheDirectory = false,
    String Function(Uri uri)? cacheKeyBuilder,
    bool clearCacheKeyBuilder = false,
    bool? enableSegmentedDownload,
    int? concurrentDownloadThreads,
    int? segmentSizeBytes,
    int? minSegmentedFileSizeBytes,
    int? prefetchAheadSegments,
    Duration? connectTimeout,
    Duration? readTimeout,
    int? maxRetryCount,
    Duration? retryBaseDelay,
    int? maxConcurrentPrecacheTasks,
    Map<String, String>? defaultHeaders,
    bool clearDefaultHeaders = false,
    Duration? maxCacheAge,
    bool clearMaxCacheAge = false,
    bool? validateContentIntegrity,
  }) {
    return VideoCacheConfig(
      enabled: enabled ?? this.enabled,
      maxCacheBytes: maxCacheBytes ?? this.maxCacheBytes,
      maxSingleFileBytes: maxSingleFileBytes ?? this.maxSingleFileBytes,
      cacheDirectory: clearCacheDirectory ? null : (cacheDirectory ?? this.cacheDirectory),
      cacheKeyBuilder: clearCacheKeyBuilder ? null : (cacheKeyBuilder ?? this.cacheKeyBuilder),
      enableSegmentedDownload: enableSegmentedDownload ?? this.enableSegmentedDownload,
      concurrentDownloadThreads: concurrentDownloadThreads ?? this.concurrentDownloadThreads,
      segmentSizeBytes: segmentSizeBytes ?? this.segmentSizeBytes,
      minSegmentedFileSizeBytes: minSegmentedFileSizeBytes ?? this.minSegmentedFileSizeBytes,
      prefetchAheadSegments: prefetchAheadSegments ?? this.prefetchAheadSegments,
      connectTimeout: connectTimeout ?? this.connectTimeout,
      readTimeout: readTimeout ?? this.readTimeout,
      maxRetryCount: maxRetryCount ?? this.maxRetryCount,
      retryBaseDelay: retryBaseDelay ?? this.retryBaseDelay,
      maxConcurrentPrecacheTasks: maxConcurrentPrecacheTasks ?? this.maxConcurrentPrecacheTasks,
      defaultHeaders: clearDefaultHeaders ? null : (defaultHeaders ?? this.defaultHeaders),
      maxCacheAge: clearMaxCacheAge ? null : (maxCacheAge ?? this.maxCacheAge),
      validateContentIntegrity: validateContentIntegrity ?? this.validateContentIntegrity,
    );
  }

  /// 序列化为可同步给原生层的参数字典。
  ///
  /// Serializes this configuration into a map suitable for native channel sync.
  ///
  /// - [resolvedCacheDir]：已解析的缓存根目录绝对路径。Resolved absolute cache directory path.
  ///
  /// 返回值 / Returns：包含完整缓存与多线程分片策略的键值映射。Serialized configuration map.
  Map<String, dynamic> toChannelMap({required String resolvedCacheDir}) {
    return <String, dynamic>{
      'enabled': enabled,
      'maxCacheBytes': maxCacheBytes,
      'maxSingleFileBytes': maxSingleFileBytes,
      'cacheDir': resolvedCacheDir,
      'enableSegmentedDownload': enableSegmentedDownload,
      'concurrentDownloadThreads': concurrentDownloadThreads,
      'segmentSizeBytes': segmentSizeBytes,
      'minSegmentedFileSizeBytes': minSegmentedFileSizeBytes,
      'prefetchAheadSegments': prefetchAheadSegments,
      'connectTimeoutMs': connectTimeout.inMilliseconds,
      'readTimeoutMs': readTimeout.inMilliseconds,
      'maxRetryCount': maxRetryCount,
      'retryBaseDelayMs': retryBaseDelay.inMilliseconds,
      'maxConcurrentPrecacheTasks': maxConcurrentPrecacheTasks,
      'defaultHeaders': defaultHeaders,
      'maxCacheAgeMs': maxCacheAge?.inMilliseconds,
      'validateContentIntegrity': validateContentIntegrity,
    };
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is VideoCacheConfig &&
          other.enabled == enabled &&
          other.maxCacheBytes == maxCacheBytes &&
          other.maxSingleFileBytes == maxSingleFileBytes &&
          other.cacheDirectory == cacheDirectory &&
          other.cacheKeyBuilder == cacheKeyBuilder &&
          other.enableSegmentedDownload == enableSegmentedDownload &&
          other.concurrentDownloadThreads == concurrentDownloadThreads &&
          other.segmentSizeBytes == segmentSizeBytes &&
          other.minSegmentedFileSizeBytes == minSegmentedFileSizeBytes &&
          other.prefetchAheadSegments == prefetchAheadSegments &&
          other.connectTimeout == connectTimeout &&
          other.readTimeout == readTimeout &&
          other.maxRetryCount == maxRetryCount &&
          other.retryBaseDelay == retryBaseDelay &&
          other.maxConcurrentPrecacheTasks == maxConcurrentPrecacheTasks &&
          mapEquals(other.defaultHeaders, defaultHeaders) &&
          other.maxCacheAge == maxCacheAge &&
          other.validateContentIntegrity == validateContentIntegrity;

  @override
  int get hashCode => Object.hash(
    enabled,
    maxCacheBytes,
    maxSingleFileBytes,
    cacheDirectory,
    cacheKeyBuilder,
    enableSegmentedDownload,
    concurrentDownloadThreads,
    segmentSizeBytes,
    minSegmentedFileSizeBytes,
    prefetchAheadSegments,
    connectTimeout,
    readTimeout,
    maxRetryCount,
    retryBaseDelay,
    maxConcurrentPrecacheTasks,
    defaultHeaders == null
        ? null
        : Object.hashAllUnordered(
            defaultHeaders!.entries.map((e) => Object.hash(e.key, e.value)),
          ),
    maxCacheAge,
    validateContentIntegrity,
  );
}
