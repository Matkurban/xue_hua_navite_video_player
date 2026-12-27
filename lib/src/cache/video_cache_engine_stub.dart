import '../bridge/video_player_host_bridge.dart';
import '../core/video_source.dart';
import '../data/enums/video_cache_state.dart';
import '../data/models/video_cache_config.dart';
import '../data/models/video_cache_progress.dart';
import '../data/models/video_cache_status.dart';
import 'video_cache_types.dart';

/// 平台缓存引擎的兜底桩实现（用于既非 `dart:io` 也非 Web `dart:js_interop` 的目标环境）。
///
/// Fallback stub implementation of [PlatformVideoCacheEngine] used on platforms
/// without `dart:io` or Web `dart:js_interop` support.
class PlatformVideoCacheEngine {
  /// 创建一个兜底缓存引擎实例。
  ///
  /// Creates a stub [PlatformVideoCacheEngine] instance.
  ///
  /// - [bridge]：可选宿主桥接实例（桩实现未使用）。Optional host bridge (unused).
  PlatformVideoCacheEngine({VideoPlayerHostBridge? bridge});

  VideoCacheConfig _config = VideoCacheConfig();

  /// 当前保存的缓存配置。
  ///
  /// Current [VideoCacheConfig].
  VideoCacheConfig get config => _config;

  /// 后台预加载进度流（桩实现返回空流）。
  ///
  /// Empty [VideoCacheProgress] stream in stub implementation.
  Stream<VideoCacheProgress> get precacheProgressStream => const Stream<VideoCacheProgress>.empty();

  /// 更新内存中的缓存配置 [config]。
  ///
  /// Stores the updated [config].
  ///
  /// - [config]：新的缓存配置。Updated [VideoCacheConfig].
  Future<void> configure(VideoCacheConfig config) async {
    _config = config;
  }

  /// 直接返回原始远程播放地址且不启用缓存。
  ///
  /// Returns the original [source] URL with caching disabled.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：原始 URL 的 [ResolvedVideoCacheTarget]。Unmodified [ResolvedVideoCacheTarget].
  Future<ResolvedVideoCacheTarget> resolveForPlayback(NetworkVideoSource source) async {
    return ResolvedVideoCacheTarget(
      playUrl: source.url,
      castUrl: source.url,
      headers: source.headers,
      enableCache: false,
    );
  }

  /// 为媒体探测解析目标（委托至 [resolveForPlayback]）。
  ///
  /// Resolves a probe target by delegating to [resolveForPlayback].
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：解析后的 [ResolvedVideoCacheTarget]。Resolved probe target.
  Future<ResolvedVideoCacheTarget> resolveForProbe(NetworkVideoSource source) async {
    return resolveForPlayback(source);
  }

  /// 固定缓存键 [cacheKey]（桩实现为空操作）。
  ///
  /// No-op pin in stub implementation.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void pin(String cacheKey) {}

  /// 解除缓存键 [cacheKey] 固定（桩实现为空操作）。
  ///
  /// No-op unpin in stub implementation.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  void unpin(String cacheKey) {}

  /// 查询缓存键 [cacheKey] 当前是否处于固定保护状态（桩实现始终返回 `false`）。
  ///
  /// Always returns `false` in stub implementation.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  bool isPinned(String cacheKey) => false;

  /// 预热网络源 [source]（桩实现为空操作）。
  ///
  /// No-op precache in stub implementation.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  /// - [preloadBytes]：可选预加载字节数上限。Optional byte cap.
  Future<void> precache(NetworkVideoSource source, {int? preloadBytes}) async {}

  /// 取消预热网络源 [source]（桩实现为空操作）。
  ///
  /// No-op cancelPrecache in stub implementation.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  Future<void> cancelPrecache(NetworkVideoSource source) async {}

  /// 取消全部预热任务（桩实现为空操作）。
  ///
  /// No-op cancelAllPrecaches in stub implementation.
  Future<void> cancelAllPrecaches() async {}

  /// 查询 [source] 是否已缓存（桩实现始终返回 `false`）。
  ///
  /// Always returns `false` in stub implementation.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：始终返回 `false`。Always `false`.
  Future<bool> isCached(NetworkVideoSource source) async => false;

  /// 查询 [source] 的缓存状态快照（桩实现返回未缓存状态）。
  ///
  /// Always returns a `notCached` [VideoCacheStatus] in stub implementation.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  ///
  /// 返回值 / Returns：未缓存状态的 [VideoCacheStatus]。`notCached` [VideoCacheStatus].
  Future<VideoCacheStatus> getCacheStatus(NetworkVideoSource source) async {
    final key = VideoCacheKeyUtils.computeSha1Key(
      VideoCacheKeyUtils.resolveRawIdentity(source, _config),
    );
    return VideoCacheStatus(
      cacheKey: key,
      state: VideoCacheState.notCached,
      cachedBytes: 0,
      completedSegments: 0,
      progress: 0.0,
    );
  }

  /// 获取当前缓存总字节数（桩实现始终返回 `0`）。
  ///
  /// Always returns `0` in stub implementation.
  ///
  /// 返回值 / Returns：始终返回 `0`。Always `0`.
  Future<int> getCacheSize() async => 0;

  /// 移除 [source] 的缓存（桩实现为空操作）。
  ///
  /// No-op removeCache in stub implementation.
  ///
  /// - [source]：目标网络视频源。Target network video source.
  Future<void> removeCache(NetworkVideoSource source) async {}

  /// 清空全部缓存（桩实现为空操作）。
  ///
  /// No-op clearCache in stub implementation.
  Future<void> clearCache() async {}

  /// 清理过期缓存（桩实现始终返回 `0`）。
  ///
  /// Always returns `0` in stub implementation.
  ///
  /// 返回值 / Returns：始终返回 `0`。Always `0`.
  Future<int> clearExpiredCache() async => 0;

  /// 释放缓存引擎资源（桩实现为空操作）。
  ///
  /// No-op dispose in stub implementation.
  Future<void> dispose() async {}
}
