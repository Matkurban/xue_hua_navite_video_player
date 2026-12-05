import 'package:pigeon/pigeon.dart';

/// 画面宽高比适应模式枚举。
///
/// Native video aspect-ratio scaling mode enum.
@ConfigurePigeon(
  PigeonOptions(
    appDirectory: 'example',
    configDirectory: '.',
    dartPackageName: 'xue_hua_navite_video_player',
    dartOut: 'lib/src/pigeon/player_api.g.dart',
    dartOptions: DartOptions(),
    kotlinOut: 'android/src/main/kotlin/com/kurban/xue_hua_navite_video_player/PlayerApi.g.kt',
    kotlinOptions: KotlinOptions(package: 'com.kurban.xue_hua_navite_video_player', useJni: true),
    swiftOut: <String>[
      'ios/xue_hua_navite_video_player/Sources/xue_hua_navite_video_player/PlayerApi.g.swift',
      'macos/xue_hua_navite_video_player/Sources/xue_hua_navite_video_player/PlayerApi.g.swift',
    ],
    swiftOptions: SwiftOptions(useFfi: true, ffiModuleName: 'xue_hua_navite_video_player'),
    cppHeaderOut: 'windows/player_api.g.h',
    cppSourceOut: 'windows/player_api.g.cpp',
    cppOptions: CppOptions(namespace: 'xue_hua_navite_video_player'),
    gobjectHeaderOut: 'linux/player_api.g.h',
    gobjectSourceOut: 'linux/player_api.g.c',
    gobjectOptions: GObjectOptions(module: 'XueHuaNaviteVideoPlayer'),
  ),
)
enum NativeAspectRatioMode {
  /// 保持宽高比完整适应容器（可能出现黑边）。
  ///
  /// Scales video proportionally to fit inside the viewport (letterbox/pillarbox).
  fit,

  /// 保持宽高比填满整个容器（可能裁剪边缘）。
  ///
  /// Scales video proportionally to fill the viewport (cropping overflow).
  fill,

  /// 不保持宽高比直接拉伸至填满容器。
  ///
  /// Stretches video to match the viewport bounds without preserving aspect ratio.
  stretch,
}

/// 无线投屏会话状态枚举。
///
/// Native wireless cast session state enum.
enum NativeCastState {
  /// 当前设备或环境不支持无线投屏。
  ///
  /// Wireless casting is unavailable on the current platform or environment.
  unavailable,

  /// 投屏功能可用但尚未连接任何设备。
  ///
  /// Casting is available and currently disconnected.
  notConnected,

  /// 正在建立与远程投屏设备的连接。
  ///
  /// Connecting to a remote cast receiver.
  connecting,

  /// 已成功连接至远程投屏设备。
  ///
  /// Connected to a remote cast receiver.
  connected,

  /// 正在断开与远程投屏设备的连接。
  ///
  /// Disconnecting from a remote cast receiver.
  disconnecting,
}

/// 原生播放器事件类型枚举。
///
/// Native player event type enum.
enum NativePlayerEventType {
  /// 当前播放进度位置更新事件（毫秒）。
  ///
  /// Current playback position update event (milliseconds).
  position,

  /// 当前已缓冲进度位置更新事件（毫秒）。
  ///
  /// Current buffered position update event (milliseconds).
  buffered,

  /// 媒体总时长解析完成事件（毫秒）。
  ///
  /// Total media duration resolved event (milliseconds).
  duration,

  /// 播放/暂停状态变更事件。
  ///
  /// Playing/paused state change event.
  playing,

  /// 缓冲加载状态变更事件。
  ///
  /// Buffering state change event.
  buffering,

  /// 播放错误事件。
  ///
  /// Playback error event.
  error,

  /// 媒体播放完成事件。
  ///
  /// Playback completion event.
  completed,

  /// 视频固有分辨率与旋转角度变更事件。
  ///
  /// Intrinsic video dimensions and rotation change event.
  videoSize,

  /// 无线投屏状态与设备名称变更事件。
  ///
  /// Wireless cast state and receiver name change event.
  castState,
}

/// 原生磁盘缓存条目状态枚举。
///
/// Native on-disk cache entry state enum.
enum NativeCacheState {
  /// 磁盘中不存在该媒体的缓存数据。
  ///
  /// No cached data exists on disk for this media entry.
  notCached,

  /// 磁盘中已存在部分分片缓存，尚未完整落盘且当前无活跃下载任务。
  ///
  /// One or more segments are cached on disk, not yet complete, and idle.
  partial,

  /// 正在活跃下载或后台预加载该媒体的分片数据。
  ///
  /// Actively downloading or precaching segments for this media entry.
  downloading,

  /// 该媒体已 100% 完整缓存并提升为可直接播放的本地文件。
  ///
  /// Media is 100% cached and promoted to a complete playable local file.
  complete,
}

/// 打开媒体播放源的请求参数对象。
///
/// Request payload for opening a media source in the native player.
class OpenMediaRequest {
  /// 创建打开媒体请求参数。
  ///
  /// Creates an [OpenMediaRequest].
  ///
  /// - [url]：待播放的媒体 URL 或本地文件路径。Target media URL or local file path.
  /// - [castUrl]：可选投屏专用远程 URL。Optional remote URL reserved for casting.
  /// - [cacheKey]：可选 40 位 SHA-1 缓存键。Optional 40-char SHA-1 cache key.
  /// - [headers]：可选自定义 HTTP 请求头。Optional custom HTTP request headers.
  /// - [enableCache]：可选单源缓存开关。Optional per-source cache enable override.
  OpenMediaRequest({
    required this.url,
    this.castUrl,
    this.cacheKey,
    this.headers,
    this.enableCache,
  });

  /// 待播放的媒体地址（`http(s)://`、`file://` 或本地回环代理地址）。
  ///
  /// Media URL to open (`http(s)://`, `file://`, or loopback proxy URL).
  String url;

  /// 无线投屏接收端使用的原始远程地址。
  ///
  /// Original remote URL reserved for wireless casting receivers.
  String? castUrl;

  /// 40 位十六进制 SHA-1 缓存键。
  ///
  /// 40-character hexadecimal SHA-1 cache key.
  String? cacheKey;

  /// 自定义 HTTP 请求头映射。
  ///
  /// Optional custom HTTP request headers.
  Map<String, String>? headers;

  /// 本次打开是否启用缓存。
  ///
  /// Whether caching is enabled for this open request.
  bool? enableCache;
}

/// 不起播探测媒体总时长的请求参数对象。
///
/// Request payload for probing media duration without starting playback.
class DurationProbeRequest {
  /// 创建时长探测请求参数。
  ///
  /// Creates a [DurationProbeRequest].
  ///
  /// - [url]：目标媒体 URL 或本地文件路径。Target media URL or file path.
  /// - [timeoutMs]：探测超时时长（毫秒）。Probe timeout in milliseconds.
  /// - [cacheKey]：可选 40 位 SHA-1 缓存键。Optional SHA-1 cache key.
  /// - [headers]：可选自定义 HTTP 请求头。Optional custom HTTP headers.
  DurationProbeRequest({required this.url, required this.timeoutMs, this.cacheKey, this.headers});

  /// 目标媒体地址。
  ///
  /// Target media URL or local file path.
  String url;

  /// 探测超时时间（毫秒）。
  ///
  /// Probe timeout in milliseconds.
  int timeoutMs;

  /// 可选缓存键。
  ///
  /// Optional cache key.
  String? cacheKey;

  /// 可选自定义 HTTP 请求头。
  ///
  /// Optional custom HTTP request headers.
  Map<String, String>? headers;
}

/// 不起播抽取视频候选封面帧的请求参数对象。
///
/// Request payload for extracting candidate video cover frames without playback.
class CoverExtractRequest {
  /// 创建封面抽帧请求参数。
  ///
  /// Creates a [CoverExtractRequest].
  ///
  /// - [url]：目标媒体 URL 或本地文件路径。Target media URL or file path.
  /// - [count]：期望返回的封面帧数量。Desired number of cover frames.
  /// - [candidates]：内部采样候选帧总数。Total candidate frames to sample.
  /// - [minBrightness]：过滤黑帧的最小平均亮度（`0.0..1.0`）。Minimum average brightness threshold.
  /// - [outputDir]：输出图片文件目录路径。Output directory path for extracted images.
  /// - [cacheKey]：可选缓存键。Optional cache key.
  /// - [headers]：可选自定义 HTTP 请求头。Optional custom HTTP headers.
  CoverExtractRequest({
    required this.url,
    required this.count,
    required this.candidates,
    required this.minBrightness,
    required this.outputDir,
    this.cacheKey,
    this.headers,
  });

  /// 目标媒体地址。
  ///
  /// Target media URL or local file path.
  String url;

  /// 期望返回的封面帧数量。
  ///
  /// Desired number of returned cover frames.
  int count;

  /// 内部采样候选帧总数。
  ///
  /// Total number of candidate timestamps sampled.
  int candidates;

  /// 过滤暗帧/黑帧的最小平均亮度阈值（`0.0..1.0`）。
  ///
  /// Minimum average brightness threshold (`0.0..1.0`) to reject dark frames.
  double minBrightness;

  /// 提取出的封面图落盘目录。
  ///
  /// Output directory where extracted cover PNG files are saved.
  String outputDir;

  /// 可选缓存键。
  ///
  /// Optional cache key.
  String? cacheKey;

  /// 可选自定义 HTTP 请求头。
  ///
  /// Optional custom HTTP request headers.
  Map<String, String>? headers;
}

/// 单张抽取出的视频封面候选帧数据。
///
/// Metadata and file location of a single extracted candidate cover frame.
class CoverFrameData {
  /// 创建封面帧数据对象。
  ///
  /// Creates a [CoverFrameData].
  ///
  /// - [path]：封面图本地路径或 Data URI。Local file path or Data URI.
  /// - [positionMs]：采样时间戳（毫秒）。Sampled timestamp in milliseconds.
  /// - [brightness]：画面平均亮度（`0.0..1.0`）。Average frame brightness (`0.0..1.0`).
  CoverFrameData({required this.path, required this.positionMs, required this.brightness});

  /// 封面图文件路径或 Data URI。
  ///
  /// Cover image file path or Data URI.
  String path;

  /// 帧采样位置（毫秒）。
  ///
  /// Frame timestamp in milliseconds.
  int positionMs;

  /// 画面 Rec.601 平均亮度（`0.0..1.0`）。
  ///
  /// Average Rec.601 frame luminance (`0.0..1.0`).
  double brightness;
}

/// 视频当前画面截图结果数据。
///
/// Result payload returned by a video snapshot capture.
class SnapshotData {
  /// 创建截图结果数据对象。
  ///
  /// Creates a [SnapshotData].
  ///
  /// - [bytes]：PNG 编码二进制字节（原生端）。PNG-encoded image bytes (native hosts).
  /// - [dataUri]：Base64 Data URI（Web 端）。Base64 Data URI (Web host).
  SnapshotData({this.bytes, this.dataUri});

  /// PNG 编码的截图二进制字节。
  ///
  /// PNG-encoded snapshot image bytes.
  Uint8List? bytes;

  /// Base64 编码的 Data URI 字符串。
  ///
  /// Base64-encoded Data URI string.
  String? dataUri;
}

/// 同步至原生缓存引擎的全局磁盘缓存与多线程分片下载配置请求。
///
/// Global disk cache and multi-threaded segmented download configuration synced to native engines.
class CacheConfigRequest {
  /// 创建原生缓存配置请求对象。
  ///
  /// Creates a [CacheConfigRequest].
  ///
  /// - [enabled]：全局缓存开关。Global cache enable flag.
  /// - [maxCacheBytes]：磁盘缓存总容量上限（字节）。Maximum total disk cache size in bytes.
  /// - [maxSingleFileBytes]：单文件缓存上限（字节）。Maximum single-file cache size in bytes.
  /// - [cacheDir]：可选自定义缓存根目录路径。Optional custom cache root directory path.
  /// - [enableSegmentedDownload]：是否启用多线程分片下载。Whether segmented downloading is enabled.
  /// - [concurrentDownloadThreads]：单媒体最大并发下载线程数。Max concurrent download threads per media.
  /// - [segmentSizeBytes]：固定分片大小（字节）。Fixed segment size in bytes.
  /// - [minSegmentedFileSizeBytes]：启用多线程分片的最小文件阈值（字节）。Minimum file size for segmented mode.
  /// - [prefetchAheadSegments]：播放游标前瞻并发预取分片数。Number of lookahead segments to prefetch.
  /// - [connectTimeoutMs]：HTTP 连接超时（毫秒）。HTTP connect timeout in milliseconds.
  /// - [readTimeoutMs]：HTTP 读取超时（毫秒）。HTTP socket read timeout in milliseconds.
  /// - [maxRetryCount]：分片瞬时错误最大重试次数。Max retry count per chunk on transient errors.
  /// - [retryBaseDelayMs]：指数退避基础延迟（毫秒）。Base exponential backoff delay in milliseconds.
  /// - [maxConcurrentPrecacheTasks]：全局并发预加载任务上限。Global max concurrent precache tasks.
  /// - [defaultHeaders]：可选全局默认 HTTP 请求头。Optional global default HTTP headers.
  /// - [maxCacheAgeMs]：可选缓存有效期 TTL（毫秒）。Optional cache TTL in milliseconds.
  /// - [validateContentIntegrity]：是否校验 ETag / Last-Modified / Content-Length 一致性。
  ///   Whether to validate ETag / Last-Modified / Content-Length integrity on resume.
  CacheConfigRequest({
    required this.enabled,
    required this.maxCacheBytes,
    required this.maxSingleFileBytes,
    this.cacheDir,
    this.enableSegmentedDownload = true,
    this.concurrentDownloadThreads = 3,
    this.segmentSizeBytes = 2 * 1024 * 1024,
    this.minSegmentedFileSizeBytes = 4 * 1024 * 1024,
    this.prefetchAheadSegments = 3,
    this.connectTimeoutMs = 15000,
    this.readTimeoutMs = 20000,
    this.maxRetryCount = 3,
    this.retryBaseDelayMs = 500,
    this.maxConcurrentPrecacheTasks = 2,
    this.defaultHeaders,
    this.maxCacheAgeMs,
    this.validateContentIntegrity = true,
  });

  /// 是否全局启用磁盘缓存。
  ///
  /// Whether disk caching is globally enabled.
  bool enabled;

  /// 磁盘缓存总容量上限（字节）。
  ///
  /// Maximum total disk cache capacity in bytes.
  int maxCacheBytes;

  /// 单个文件允许写入缓存的最大字节数。
  ///
  /// Maximum single-file size in bytes eligible for caching.
  int maxSingleFileBytes;

  /// 可选自定义缓存根目录路径。
  ///
  /// Optional custom cache root directory path.
  String? cacheDir;

  /// 是否启用多线程分片并发下载。
  ///
  /// Whether multi-threaded segmented downloading is enabled.
  bool enableSegmentedDownload;

  /// 单媒体最大并发下载线程数（`1..16`，默认 `3`）。
  ///
  /// Maximum concurrent download threads per media item (`1..16`, default `3`).
  int concurrentDownloadThreads;

  /// 固定分片大小（字节，默认 2 MiB）。
  ///
  /// Fixed segment size in bytes (default 2 MiB).
  int segmentSizeBytes;

  /// 启用多线程分片下载的最小文件体积阈值（字节，默认 4 MiB）。
  ///
  /// Minimum file size in bytes required to activate segmented mode (default 4 MiB).
  int minSegmentedFileSizeBytes;

  /// 播放游标前方并发预取的分片数量（默认 `3`）。
  ///
  /// Number of lookahead segments ahead of the playback cursor to prefetch (default `3`).
  int prefetchAheadSegments;

  /// HTTP 建立连接超时时长（毫秒，默认 `15000`）。
  ///
  /// HTTP connection timeout in milliseconds (default `15000`).
  int connectTimeoutMs;

  /// HTTP 读取分片数据超时时长（毫秒，默认 `20000`）。
  ///
  /// HTTP socket read timeout in milliseconds (default `20000`).
  int readTimeoutMs;

  /// 单分片遭遇瞬时错误时的最大重试次数（默认 `3`）。
  ///
  /// Maximum retry attempts per segment on transient errors (default `3`).
  int maxRetryCount;

  /// 指数退避重试的基础延迟时间（毫秒，默认 `500`）。
  ///
  /// Base delay in milliseconds for exponential retry backoff (default `500`).
  int retryBaseDelayMs;

  /// 全局并发预加载任务队列上限（默认 `2`）。
  ///
  /// Global maximum concurrent precache tasks (default `2`).
  int maxConcurrentPrecacheTasks;

  /// 可选全局默认 HTTP 请求头。
  ///
  /// Optional global default HTTP request headers.
  Map<String, String>? defaultHeaders;

  /// 可选缓存过期时间 TTL（毫秒，`null` 表示永不过期）。
  ///
  /// Optional cache entry TTL in milliseconds (`null` means never expire).
  int? maxCacheAgeMs;

  /// 断点续传时是否校验 `ETag` / `Last-Modified` / `Content-Length` 一致性（默认 `true`）。
  ///
  /// Whether to validate `ETag` / `Last-Modified` / `Content-Length` on resume (default `true`).
  bool validateContentIntegrity;
}

/// 后台预缓存指定网络媒体的请求参数对象。
///
/// Request payload for background precaching of a network media entry.
class PrecacheRequest {
  /// 创建预缓存请求参数。
  ///
  /// Creates a [PrecacheRequest].
  ///
  /// - [url]：目标网络媒体 URL。Target network media URL.
  /// - [cacheKey]：可选 40 位 SHA-1 缓存键。Optional SHA-1 cache key.
  /// - [cacheDir]：可选缓存根目录路径。Optional cache root directory.
  /// - [headers]：可选自定义 HTTP 请求头。Optional custom HTTP headers.
  /// - [preloadBytes]：可选预加载字节数上限；为 `null` 时下载完整文件。Optional byte cap (`null` for full file).
  /// - [maxSingleFileBytes]：单文件缓存上限（字节）。Maximum single-file cache size in bytes.
  /// - [maxCacheBytes]：总缓存容量上限（字节）。Maximum total cache capacity in bytes.
  /// - [forceEnable]：单源显式启用缓存标记（即使全局 `enabled == false` 仍允许预热）。
  ///   Per-source override allowing precache even when global `enabled == false`.
  PrecacheRequest({
    required this.url,
    this.cacheKey,
    this.cacheDir,
    this.headers,
    this.preloadBytes,
    required this.maxSingleFileBytes,
    required this.maxCacheBytes,
    this.forceEnable = false,
  });

  /// 目标网络媒体地址。
  ///
  /// Target network media URL.
  String url;

  /// 可选 40 位 SHA-1 缓存键。
  ///
  /// Optional 40-character SHA-1 cache key.
  String? cacheKey;

  /// 可选缓存根目录路径。
  ///
  /// Optional cache root directory path.
  String? cacheDir;

  /// 可选自定义 HTTP 请求头。
  ///
  /// Optional custom HTTP request headers.
  Map<String, String>? headers;

  /// 可选预加载字节数上限（`null` 表示完整下载）。
  ///
  /// Optional byte limit for head precaching (`null` for full file).
  int? preloadBytes;

  /// 单文件缓存上限（字节）。
  ///
  /// Maximum single-file size in bytes.
  int maxSingleFileBytes;

  /// 缓存总容量上限（字节）。
  ///
  /// Maximum total cache capacity in bytes.
  int maxCacheBytes;

  /// 是否忽略全局 `enabled == false` 强制允许本次单源预热。
  ///
  /// Whether to honor per-source `enableCache: true` even when global caching is disabled.
  bool forceEnable;
}

/// 查询或删除单条磁盘缓存记录的请求参数对象。
///
/// Request payload identifying a single cache entry for query or removal.
class CacheEntryRequest {
  /// 创建单条缓存定位请求。
  ///
  /// Creates a [CacheEntryRequest].
  ///
  /// - [url]：媒体原始 URL。Original media URL.
  /// - [cacheKey]：可选 40 位 SHA-1 缓存键。Optional 40-char SHA-1 cache key.
  /// - [cacheDir]：可选缓存根目录路径。Optional cache root directory path.
  CacheEntryRequest({required this.url, this.cacheKey, this.cacheDir});

  /// 媒体原始 URL。
  ///
  /// Original media URL.
  String url;

  /// 可选 40 位 SHA-1 缓存键。
  ///
  /// Optional 40-character SHA-1 cache key.
  String? cacheKey;

  /// 可选缓存根目录路径。
  ///
  /// Optional cache root directory path.
  String? cacheDir;
}

/// 单条媒体缓存的当前状态与分片落盘快照数据。
///
/// Snapshot of the current on-disk cache state and segment counts for a media entry.
class CacheStatusData {
  /// 创建缓存状态快照数据。
  ///
  /// Creates a [CacheStatusData].
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [state]：当前缓存状态枚举。Current [NativeCacheState].
  /// - [cachedBytes]：当前已落盘有效字节数。Bytes currently persisted on disk.
  /// - [totalBytes]：媒体总字节数（未知时为 `null`）。Total media size in bytes (`null` if unknown).
  /// - [completedSegments]：已完成校验落盘的分片数量。Count of completed segments.
  /// - [totalSegments]：总分片数量（未知时为 `null`）。Total segment count (`null` if unknown).
  /// - [lastModifiedMs]：最近修改时间戳（Unix 毫秒，未知时为 `null`）。Last modified timestamp in epoch ms.
  CacheStatusData({
    required this.cacheKey,
    required this.state,
    required this.cachedBytes,
    this.totalBytes,
    required this.completedSegments,
    this.totalSegments,
    this.lastModifiedMs,
  });

  /// 40 位十六进制 SHA-1 缓存键。
  ///
  /// 40-character hexadecimal SHA-1 cache key.
  String cacheKey;

  /// 当前缓存状态。
  ///
  /// Current cache entry state.
  NativeCacheState state;

  /// 当前已落盘的有效字节数。
  ///
  /// Number of valid cached bytes currently on disk.
  int cachedBytes;

  /// 媒体总字节数（未知时为 `null`）。
  ///
  /// Total media size in bytes, or `null` when unknown.
  int? totalBytes;

  /// 已完成的分片数量。
  ///
  /// Number of completed segments.
  int completedSegments;

  /// 总分片数量（未知时为 `null`）。
  ///
  /// Total number of segments, or `null` when unknown.
  int? totalSegments;

  /// 最近修改时间（Unix 毫秒时间戳）。
  ///
  /// Last modification timestamp in Unix epoch milliseconds.
  int? lastModifiedMs;
}

/// 后台预加载实时进度推送数据。
///
/// Real-time background precache progress event payload pushed from native to Flutter.
class CacheProgressData {
  /// 创建缓存进度推送数据。
  ///
  /// Creates a [CacheProgressData].
  ///
  /// - [url]：目标网络媒体 URL。Target network media URL.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [state]：当前缓存状态。Current [NativeCacheState].
  /// - [cachedBytes]：已缓存字节数。Cached bytes so far.
  /// - [totalBytes]：总字节数（未知时为 `null`）。Total bytes (`null` if unknown).
  /// - [completedSegments]：已完成分片数。Completed segment count.
  /// - [totalSegments]：总分片数（未知时为 `null`）。Total segment count (`null` if unknown).
  /// - [activeThreads]：当前并发下载线程数。Currently active download worker threads.
  /// - [bytesPerSecond]：实时下载速率（字节/秒）。Rolling download throughput in bytes/sec.
  /// - [errorMessage]：可选错误描述信息。Optional error description on failure.
  CacheProgressData({
    required this.url,
    required this.cacheKey,
    required this.state,
    required this.cachedBytes,
    this.totalBytes,
    required this.completedSegments,
    this.totalSegments,
    required this.activeThreads,
    required this.bytesPerSecond,
    this.errorMessage,
  });

  /// 目标网络媒体 URL。
  ///
  /// Target network media URL.
  String url;

  /// 40 位十六进制 SHA-1 缓存键。
  ///
  /// 40-character hexadecimal SHA-1 cache key.
  String cacheKey;

  /// 当前缓存状态。
  ///
  /// Current cache state.
  NativeCacheState state;

  /// 当前已缓存字节数。
  ///
  /// Total cached bytes so far.
  int cachedBytes;

  /// 媒体总字节数（未知时为 `null`）。
  ///
  /// Total media length in bytes, or `null` if unknown.
  int? totalBytes;

  /// 已完成分片数。
  ///
  /// Number of completed segments.
  int completedSegments;

  /// 总分片数（未知时为 `null`）。
  ///
  /// Total number of segments, or `null` if unknown.
  int? totalSegments;

  /// 当前活跃并发下载线程数。
  ///
  /// Number of currently active download threads.
  int activeThreads;

  /// 当前估算下载速率（字节/秒）。
  ///
  /// Rolling download throughput in bytes per second.
  double bytesPerSecond;

  /// 失败时的错误描述信息。
  ///
  /// Optional error message if the precache task failed.
  String? errorMessage;
}

/// 原生播放器上报至 Flutter 的通用事件载荷。
///
/// Generic event payload emitted by the native player to Flutter.
class PlayerEventData {
  /// 创建播放器事件载荷。
  ///
  /// Creates a [PlayerEventData].
  ///
  /// - [kind]：事件类型。Event category.
  /// - [intValue]：整型数值载荷（进度/缓冲/时长毫秒）。Integer payload (position/buffered/duration ms).
  /// - [boolValue]：布尔数值载荷（播放/缓冲标记）。Boolean payload (playing/buffering).
  /// - [message]：错误或提示文本。Optional error or status message.
  /// - [width]：视频宽度（像素）。Video width in pixels.
  /// - [height]：视频高度（像素）。Video height in pixels.
  /// - [rotationDegrees]：视频旋转角度（度）。Video rotation in degrees.
  /// - [castState]：无线投屏状态。Wireless cast state.
  /// - [castDeviceName]：投屏设备名称。Cast receiver device name.
  PlayerEventData({
    required this.kind,
    this.intValue,
    this.boolValue,
    this.message,
    this.width,
    this.height,
    this.rotationDegrees,
    this.castState,
    this.castDeviceName,
  });

  /// 事件类型标识。
  ///
  /// Event kind discriminator.
  NativePlayerEventType kind;

  /// 整型载荷（位置/缓冲/时长，单位毫秒）。
  ///
  /// Integer value payload (position/buffered/duration in ms).
  int? intValue;

  /// 布尔载荷（播放中/缓冲中）。
  ///
  /// Boolean value payload (playing/buffering).
  bool? boolValue;

  /// 文本消息（错误原因等）。
  ///
  /// Optional error or diagnostic message.
  String? message;

  /// 视频固有宽度（像素）。
  ///
  /// Intrinsic video width in pixels.
  double? width;

  /// 视频固有高度（像素）。
  ///
  /// Intrinsic video height in pixels.
  double? height;

  /// 视频旋转角度（`0`/`90`/`180`/`270`）。
  ///
  /// Video rotation angle in degrees (`0`/`90`/`180`/`270`).
  int? rotationDegrees;

  /// 当前无线投屏状态。
  ///
  /// Current wireless cast state.
  NativeCastState? castState;

  /// 已连接的无线投屏设备名称。
  ///
  /// Name of the connected cast receiver device.
  String? castDeviceName;
}

/// Flutter 调用原生宿主播放与缓存能力的 Pigeon 主机接口。
///
/// Pigeon Host API exposed by native platforms to Flutter for playback,
/// probing, window/brightness control, and disk cache governance.
@HostApi()
abstract class PlayerHostApi {
  /// 创建原生播放器实例并返回纹理 ID（PlatformView 平台返回 `0`）。
  ///
  /// Creates the native player instance and returns a texture ID (`0` for PlatformView).
  @async
  int create();

  /// 打开指定媒体播放源请求 [request]。
  ///
  /// Opens the media source described by [request].
  @async
  void open(OpenMediaRequest request);

  /// 开始或恢复播放。
  ///
  /// Starts or resumes playback.
  void play();

  /// 暂停播放。
  ///
  /// Pauses playback.
  void pause();

  /// 跳转至指定时间位置 [positionMs]（毫秒）。
  ///
  /// Seeks to [positionMs] in milliseconds.
  void seek(int positionMs);

  /// 设置播放音量 [volume]（`0.0..1.0`）。
  ///
  /// Sets audio output [volume] (`0.0..1.0`).
  void setVolume(double volume);

  /// 设置播放倍速 [speed]。
  ///
  /// Sets playback rate [speed].
  void setSpeed(double speed);

  /// 设置视频画面宽高比适应模式 [mode]。
  ///
  /// Sets video scaling [mode].
  void setAspectRatioMode(NativeAspectRatioMode mode);

  /// 上报 Flutter 视频视图尺寸与像素比（供桌面纹理渲染适配）。
  ///
  /// Reports Flutter view [width], [height], and [devicePixelRatio] to native hosts.
  void setVideoViewSize(double width, double height, double devicePixelRatio);

  /// 唤起系统原生无线投屏选择器。
  ///
  /// Presents the native wireless cast route picker.
  void showCastPicker();

  /// 停止无线投屏并恢复本地播放。
  ///
  /// Disconnects wireless casting and returns playback locally.
  void stopCasting();

  /// 释放底层原生播放器资源。
  ///
  /// Disposes the native player and frees its resources.
  void dispose();

  /// 读取当前屏幕亮度（`0.0..1.0`）。
  ///
  /// Reads current screen brightness (`0.0..1.0`).
  double getBrightness();

  /// 设置当前屏幕亮度 [value]（`0.0..1.0`）。
  ///
  /// Sets current screen brightness to [value] (`0.0..1.0`).
  void setBrightness(double value);

  /// 切换原生桌面窗口全屏状态 [value]。
  ///
  /// Toggles native desktop window fullscreen state to [value].
  void setWindowFullscreen(bool value);

  /// 截取当前视频画面帧，返回 [SnapshotData]（失败返回 `null`）。
  ///
  /// Captures the current video frame as [SnapshotData], or `null` if unavailable.
  @async
  SnapshotData? takeSnapshot();

  /// 不起播探测媒体总时长（毫秒），失败或超时返回 `null`。
  ///
  /// Probes total media duration in milliseconds for [request], or `null` on failure/timeout.
  @async
  int? getDuration(DurationProbeRequest request);

  /// 不起播抽取非黑候选封面帧列表。
  ///
  /// Extracts non-black candidate cover frames for [request].
  @async
  List<CoverFrameData> extractCovers(CoverExtractRequest request);

  /// 同步全局缓存配置 [request] 至原生缓存引擎。
  ///
  /// Synchronizes global cache configuration [request] to the native cache engine.
  @async
  void configureCache(CacheConfigRequest request);

  /// 启动后台预缓存任务 [request]。
  ///
  /// Starts a background precache task for [request].
  @async
  void precache(PrecacheRequest request);

  /// 取消指定 [cacheKey] 对应的进行中预缓存任务。
  ///
  /// Cancels an active precache task matching [cacheKey].
  void cancelPrecache(String cacheKey);

  /// 取消全部活跃与排队中的后台预缓存任务。
  ///
  /// Cancels all active and queued background precache tasks.
  void cancelAllPrecaches();

  /// 查询 [request] 对应的媒体是否已完成 100% 本地缓存。
  ///
  /// Returns `true` if the entry in [request] is 100% cached on disk.
  @async
  bool isCached(CacheEntryRequest request);

  /// 查询 [request] 对应的媒体缓存详细状态与分片进度快照。
  ///
  /// Returns a detailed [CacheStatusData] snapshot for the entry in [request].
  @async
  CacheStatusData getCacheStatus(CacheEntryRequest request);

  /// 获取指定缓存目录 [cacheDir] 当前占用的总字节数。
  ///
  /// Returns total disk bytes used under [cacheDir] (or the active default directory).
  @async
  int getCacheSize(String? cacheDir);

  /// 删除 [request] 对应的单条磁盘缓存记录。
  ///
  /// Removes the single cached entry identified by [request].
  @async
  void removeCache(CacheEntryRequest request);

  /// 清空指定缓存目录 [cacheDir] 下的所有非活跃缓存。
  ///
  /// Clears all non-pinned cached entries under [cacheDir].
  @async
  void clearCache(String? cacheDir);

  /// 清理所有超过 TTL（`maxCacheAge`）且未被固定的过期缓存，返回释放的字节总数。
  ///
  /// Purges all non-pinned cached entries older than `maxCacheAge` and returns total freed bytes.
  @async
  int clearExpiredCache(String? cacheDir);

  /// 引用计数加一，固定 [cacheKey] 防止活跃播放期间被 LRU 淘汰。
  ///
  /// Increments the pin reference count for [cacheKey] to protect it from LRU eviction.
  void pinCacheKey(String cacheKey);

  /// 引用计数减一，归零后解除 [cacheKey] 的 LRU 淘汰保护。
  ///
  /// Decrements the pin reference count for [cacheKey], releasing protection at zero.
  void unpinCacheKey(String cacheKey);
}

/// 原生宿主向 Flutter 主动推送事件与预缓存进度的 Pigeon 回调接口。
///
/// Pigeon Flutter API invoked by native hosts to push player events, window
/// fullscreen notifications, and background precache progress updates.
@FlutterApi()
abstract class PlayerFlutterApi {
  /// 推送播放器生命周期与状态事件 [event]。
  ///
  /// Dispatches a native player lifecycle or state [event] to Flutter.
  @async
  void onPlayerEvent(PlayerEventData event);

  /// 推送原生桌面窗口全屏状态变更 [isFullscreen]。
  ///
  /// Dispatches a native desktop window fullscreen change [isFullscreen] to Flutter.
  @async
  void onWindowFullscreen(bool isFullscreen);

  /// 推送后台预加载实时进度更新 [progress]。
  ///
  /// Dispatches a real-time background precache [progress] update to Flutter.
  @async
  void onCacheProgress(CacheProgressData progress);
}
