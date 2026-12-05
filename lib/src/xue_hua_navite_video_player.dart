import 'package:material_ui/material_ui.dart';

import 'cache/video_cache_manager.dart';
import 'core/live_photo_source.dart';
import 'core/video_source.dart';
import 'data/models/live_photo_bundle.dart';
import 'data/models/video_cache_config.dart';
import 'data/models/video_cache_progress.dart';
import 'data/models/video_cache_status.dart';
import 'data/models/video_cover_frame.dart';
import 'player/media_probe.dart';
import 'utils/live_photo_extractor.dart';

/// 插件全局工具单例入口：提供封面抽取、时长探测、动态照片（Live Photo / Motion Photo）
/// 探测与提取、网络媒体多线程分片磁盘缓存配置/预热/状态观测/清理，以及可选的幂等 [initialize] 初始化。
///
/// 底层探测能力由 [MediaProbe] 与 [LivePhotoExtractor] 实现，磁盘缓存治理由
/// [VideoCacheManager] 负责；本类作为向后兼容的统一单例门面供应用层调用。
///
/// Global plugin utility singleton providing cover-frame extraction, duration
/// probing, Live Photo / Motion Photo detection and extraction, multi-threaded
/// segmented disk-cache governance (configure, precache, status, progress, cleanup),
/// and idempotent [initialize].
class XueHuaNaviteVideoPlayer {
  XueHuaNaviteVideoPlayer._();

  static final XueHuaNaviteVideoPlayer _instance = XueHuaNaviteVideoPlayer._();

  /// 获取 [XueHuaNaviteVideoPlayer] 全局唯一单例实例。
  ///
  /// Returns the global singleton instance of [XueHuaNaviteVideoPlayer].
  static XueHuaNaviteVideoPlayer get instance => _instance;

  /// 返回全局唯一单例实例（等价于 [instance]）。
  ///
  /// Factory constructor returning the singleton [instance].
  factory XueHuaNaviteVideoPlayer() => _instance;

  final MediaProbe _probe = MediaProbe();

  Future<void>? _initFuture;

  bool _initialized = false;

  /// 插件是否已完成 [initialize] 初始化。
  ///
  /// Whether [initialize] has completed.
  bool get isInitialized => _initialized;

  /// 当前全局网络视频缓存配置。
  ///
  /// Current global network video cache configuration.
  VideoCacheConfig get cacheConfig => VideoCacheManager.instance.config;

  /// 后台预加载实时进度广播流（跨六端推送 [VideoCacheProgress]）。
  ///
  /// Broadcast stream emitting real-time throttled [VideoCacheProgress] events across all platforms.
  Stream<VideoCacheProgress> get precacheProgressStream =>
      VideoCacheManager.instance.precacheProgressStream;

  /// 幂等初始化：确保 Flutter binding 已就绪，并可选同步初始 [cacheConfig]。
  ///
  /// Idempotently ensures Flutter bindings are initialized and optionally
  /// applies an initial [cacheConfig].
  ///
  /// - [cacheConfig]：可选的初始全局磁盘缓存配置。Optional initial global disk cache config.
  Future<void> initialize({VideoCacheConfig? cacheConfig}) async {
    if (!_initialized) {
      await (_initFuture ??= _doInitialize());
    }
    if (cacheConfig != null) {
      await VideoCacheManager.instance.configure(cacheConfig);
    }
  }

  Future<void> _doInitialize() async {
    WidgetsFlutterBinding.ensureInitialized();
    _initialized = true;
  }

  /// 动态更新全局网络视频磁盘缓存与多线程分片策略。
  ///
  /// Updates the global on-disk media cache and segmented download configuration at runtime.
  ///
  /// - [config]：新的全局 [VideoCacheConfig] 策略对象。Updated global cache configuration.
  Future<void> configureCache(VideoCacheConfig config) {
    return VideoCacheManager.instance.configure(config);
  }

  /// 预热指定网络视频或实况照片至本地缓存，并可选通过 [onProgress] 接收实时下载进度。
  ///
  /// Preloads up to [preloadBytes] (or the full file when `null`) for [source]
  /// into the local disk cache, optionally reporting real-time progress via [onProgress].
  ///
  /// - [source]：待预热的媒体源（仅对网络源生效）。Target media source to precache.
  /// - [preloadBytes]：可选预加载字节数上限；为 `null` 时下载完整文件。Optional byte cap (`null` for full file).
  /// - [onProgress]：可选的实时分片下载进度回调（任务结束后自动退订）。
  ///   Optional real-time progress callback automatically unsubscribed on completion.
  Future<void> precache(
    VideoSource source, {
    int? preloadBytes,
    void Function(VideoCacheProgress progress)? onProgress,
  }) {
    return VideoCacheManager.instance.precache(
      source,
      preloadBytes: preloadBytes,
      onProgress: onProgress,
    );
  }

  /// 取消正在针对 [source] 进行的后台预加载任务。
  ///
  /// Cancels an active or queued background [precache] task for [source], if any.
  ///
  /// - [source]：要取消预热的媒体源。Target media source.
  Future<void> cancelPrecache(VideoSource source) {
    return VideoCacheManager.instance.cancelPrecache(source);
  }

  /// 取消全部活跃与排队中的后台预加载任务。
  ///
  /// Cancels all active and queued background precache tasks.
  Future<void> cancelAllPrecaches() {
    return VideoCacheManager.instance.cancelAllPrecaches();
  }

  /// 判断 [source] 是否已在本地完成 100% 缓存落盘（可直接零网络离线播放）。
  ///
  /// Returns `true` if [source] is completely cached locally.
  ///
  /// - [source]：待查询的媒体源。Target media source.
  ///
  /// 返回值 / Returns：已完成完整缓存时返回 `true`，否则返回 `false`。`true` if completely cached.
  Future<bool> isCached(VideoSource source) {
    return VideoCacheManager.instance.isCached(source);
  }

  /// 查询 [source] 的详细本地缓存状态与分片进度快照。
  ///
  /// Queries a detailed [VideoCacheStatus] snapshot for [source] (local files,
  /// assets, and in-memory Live Photos return [VideoCacheState.complete]).
  ///
  /// - [source]：待查询的媒体源。Target media source.
  ///
  /// 返回值 / Returns：包含缓存状态、已缓存字节与分片进度的 [VideoCacheStatus]。
  /// Detailed [VideoCacheStatus] snapshot.
  Future<VideoCacheStatus> getCacheStatus(VideoSource source) {
    return VideoCacheManager.instance.getCacheStatus(source);
  }

  /// 获取当前所有网络视频及网络实况照片缓存占用的磁盘总字节数。
  ///
  /// Returns the total disk space in bytes currently used by the media cache.
  ///
  /// 返回值 / Returns：缓存目录当前占用的总字节数。Total cached bytes on disk.
  Future<int> getCacheSize() {
    return VideoCacheManager.instance.getCacheSize();
  }

  /// 移除指定 [source] 对应的本地缓存文件。
  ///
  /// Deletes any cached data associated with [source].
  ///
  /// - [source]：待清理的媒体源。Target media source.
  Future<void> removeCache(VideoSource source) {
    return VideoCacheManager.instance.removeCache(source);
  }

  /// 清空所有非活跃（未被当前播放器固定）的网络媒体磁盘缓存。
  ///
  /// Clears all non-pinned cached media files from disk.
  Future<void> clearCache() {
    return VideoCacheManager.instance.clearCache();
  }

  /// 清理所有超过 `cacheConfig.maxCacheAge` 且未被固定的过期缓存，返回释放的字节总数。
  ///
  /// Purges all non-pinned cached entries older than `cacheConfig.maxCacheAge`
  /// and returns total freed bytes (`0` when `maxCacheAge == null`).
  ///
  /// 返回值 / Returns：本次清理释放的磁盘字节总数。Total freed disk bytes.
  Future<int> clearExpiredCache() {
    return VideoCacheManager.instance.clearExpiredCache();
  }

  /// 从任意来源的视频中抽取若干非黑屏的封面候选帧。
  ///
  /// Extracts up to [count] non-black candidate cover frames from [source]
  /// (filtering frames darker than [minBrightness]), optionally saving them to
  /// [outputDir]. Delegates to [MediaProbe.extractCovers].
  ///
  /// - [source]：目标视频源（支持网络、本地文件与 Flutter Asset）。Target video source.
  /// - [count]：期望抽取的候选帧数量，默认 `5`。Desired number of candidate frames.
  /// - [minBrightness]：过滤纯黑/过暗帧的最小亮度阈值（`0.0` ~ `1.0`），默认 `0.08`。Minimum brightness threshold.
  /// - [outputDir]：可选的封面图片输出目录路径。Optional output directory path.
  ///
  /// 返回值 / Returns：按平均亮度降序排列的 [VideoCoverFrame] 候选列表。Sorted [VideoCoverFrame] list.
  Future<List<VideoCoverFrame>> extractCoverCandidates(
    VideoSource source, {
    int count = 5,
    double minBrightness = 0.08,
    String? outputDir,
  }) {
    return _probe.extractCovers(
      source,
      count: count,
      minBrightness: minBrightness,
      outputDir: outputDir,
    );
  }

  /// 在不创建播放器实例的前提下，精确获取任意 [VideoSource] 的总时长。
  ///
  /// Probes the total duration of [source] without creating a player session,
  /// timing out after [timeout]. Delegates to [MediaProbe.probeDuration].
  ///
  /// - [source]：目标媒体源。Target media source.
  /// - [timeout]：探测超时时长，默认 15 秒。Probe timeout duration.
  ///
  /// 返回值 / Returns：探测成功时返回媒体总 [Duration]，失败或超时返回 `null`。
  /// Media [Duration], or `null` on failure/timeout.
  Future<Duration?> getDuration(
    VideoSource source, {
    Duration timeout = const Duration(seconds: 15),
  }) {
    return _probe.probeDuration(source, timeout: timeout);
  }

  /// 将任意 [LivePhotoSource] 解析为包含静态封面图、可播放视频源及元数据的 [LivePhotoBundle]。
  ///
  /// Resolves a [LivePhotoSource] into a [LivePhotoBundle] without starting a playback session.
  ///
  /// - [source]：待解析的实况照片源。Target Live Photo source.
  ///
  /// 返回值 / Returns：解析完成后的 [LivePhotoBundle]。Resolved [LivePhotoBundle].
  Future<LivePhotoBundle> resolveLivePhoto(LivePhotoSource source) {
    return LivePhotoExtractor.resolve(source);
  }

  /// 在不创建播放器会话的前提下，尝试从 [source]（如单文件 Motion Photo `.jpg`/`.heic`、
  /// 本地同名配对图片/视频或 `.pvt` 包）中提取 [LivePhotoBundle]。
  ///
  /// Probes and extracts a [LivePhotoBundle] from [source], optionally overriding
  /// the cover [presentationTimestamp], or returns `null` if [source] is not a
  /// Motion Photo or paired Live Photo.
  ///
  /// - [source]：候选媒体源。Candidate media source.
  /// - [presentationTimestamp]：可选的显式封面帧展示时间戳覆盖值。Optional cover timestamp override.
  ///
  /// 返回值 / Returns：有效实况照片返回 [LivePhotoBundle]，否则返回 `null`。
  /// Extracted [LivePhotoBundle], or `null`.
  Future<LivePhotoBundle?> extractLivePhoto(VideoSource source, {Duration? presentationTimestamp}) {
    return LivePhotoExtractor.tryExtractFromVideoSource(
      source,
      presentationTimestampOverride: presentationTimestamp,
    );
  }

  /// 检测 [source] 是否为动态照片（单文件 Motion Photo 或本地配对 Live Photo）。
  ///
  /// Returns `true` if [source] is a valid Motion Photo or paired Live Photo.
  ///
  /// - [source]：待检测的媒体源。Target media source.
  ///
  /// 返回值 / Returns：为有效动态照片时返回 `true`，否则返回 `false`。`true` if Live Photo.
  Future<bool> isLivePhoto(VideoSource source) {
    return LivePhotoExtractor.isLivePhoto(source);
  }

  /// 重置插件初始化标记状态。
  ///
  /// Resets the plugin initialization state.
  Future<void> dispose() async {
    _initialized = false;
    _initFuture = null;
  }
}
