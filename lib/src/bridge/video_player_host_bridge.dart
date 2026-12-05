import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../pigeon/player_api.g.dart';
import 'bridge_env.dart';

/// 跨平台统一宿主桥接抽象接口。
///
/// 底层封装 Pigeon Native Interop（Android JNI、iOS/macOS FFI）、Pigeon 通道宿主
/// （Windows C++、Linux GObject）以及 Web 平台的纯 Dart 宿主实现。
///
/// Unified host bridge interface over Pigeon Native Interop (Android JNI, Apple FFI),
/// Pigeon channel hosts (Windows C++, Linux GObject), and the direct Dart Web host.
abstract interface class VideoPlayerHostBridge {
  /// 进程级当前活跃的宿主桥接实例。
  ///
  /// Web 平台会在 `XueHuaNaviteVideoPlayerWeb.registerWith` 中注册纯 Dart 实现；
  /// IO 平台默认使用 [PigeonVideoPlayerHostBridge]。
  ///
  /// Active process-wide host bridge instance. Web registers its direct Dart
  /// implementation on startup; IO platforms default to [PigeonVideoPlayerHostBridge].
  static VideoPlayerHostBridge instance = PigeonVideoPlayerHostBridge();

  /// 播放器生命周期、播放状态、媒体元数据、视频尺寸与投屏事件流。
  ///
  /// Broadcast stream of playback lifecycle, progress, metadata, video size, and cast events.
  Stream<PlayerEventData> get events;

  /// 由原生操作系统窗口触发的全屏状态变化事件流（桌面端）。
  ///
  /// Stream of window fullscreen state changes originating from native OS controls.
  Stream<bool> get fullscreenEvents;

  /// 由原生缓存引擎推送的后台预加载实时进度事件流。
  ///
  /// Broadcast stream of real-time background precache progress updates from native engines.
  Stream<CacheProgressData> get cacheProgressEvents;

  /// 创建原生播放器实例并返回纹理 ID（PlatformView 平台通常返回 `0`）。
  ///
  /// Creates the native player instance and returns a texture ID (`0` on PlatformView hosts).
  ///
  /// 返回值 / Returns：原生纹理 ID（PlatformView 平台返回 `0`）。Native texture ID (`0` for PlatformView).
  Future<int> create();

  /// 打开指定媒体资源请求（[request]）。
  ///
  /// Opens the media source described by [request].
  ///
  /// - [request]：打开媒体请求载荷。Media open request payload.
  Future<void> open(OpenMediaRequest request);

  /// 开始或恢复媒体播放。
  ///
  /// Starts or resumes playback.
  Future<void> play();

  /// 暂停媒体播放。
  ///
  /// Pauses playback.
  Future<void> pause();

  /// 跳转至指定播放时间点（[positionMs]，单位毫秒）。
  ///
  /// Seeks to [positionMs] in milliseconds.
  ///
  /// - [positionMs]：目标位置（毫秒）。Target seek position in milliseconds.
  Future<void> seek(int positionMs);

  /// 设置播放音量（[volume]，范围 `0.0..1.0`）。
  ///
  /// Sets output audio [volume] (`0.0..1.0`).
  ///
  /// - [volume]：目标音量值（`0.0..1.0`）。Target audio volume (`0.0..1.0`).
  Future<void> setVolume(double volume);

  /// 设置播放倍速（[speed]，例如 `1.0`、`1.5`、`2.0`）。
  ///
  /// Sets playback rate [speed] (e.g. `1.0`, `1.5`, `2.0`).
  ///
  /// - [speed]：目标播放倍速。Target playback rate multiplier.
  Future<void> setSpeed(double speed);

  /// 设置画面适应模式（[mode]）。
  ///
  /// Sets native video scaling [mode].
  ///
  /// - [mode]：目标画面填充模式。Target video aspect-ratio scaling mode.
  Future<void> setAspectRatioMode(NativeAspectRatioMode mode);

  /// 上报 Flutter 视频视图尺寸与设备像素比（供 libmpv 桌面渲染纹理适配）。
  ///
  /// Reports Flutter view [width], [height], and [devicePixelRatio] to the native host.
  ///
  /// - [width]：逻辑宽度。Logical viewport width.
  /// - [height]：逻辑高度。Logical viewport height.
  /// - [devicePixelRatio]：设备像素比。Device pixel ratio.
  Future<void> setVideoViewSize(double width, double height, double devicePixelRatio);

  /// 唤起系统原生的无线投屏设备选择器。
  ///
  /// Presents the operating system's native wireless cast route picker.
  Future<void> showCastPicker();

  /// 断开当前无线投屏会话并恢复本地播放。
  ///
  /// Disconnects the active wireless cast session and returns playback locally.
  Future<void> stopCasting();

  /// 释放底层原生播放器资源与状态。
  ///
  /// Disposes the native player and frees its resources.
  Future<void> dispose();

  /// 读取当前屏幕亮度（范围 `0.0..1.0`）。
  ///
  /// Reads the current screen brightness (`0.0..1.0`).
  ///
  /// 返回值 / Returns：当前屏幕亮度浮点值（`0.0..1.0`）。Current screen brightness (`0.0..1.0`).
  Future<double> getBrightness();

  /// 设置屏幕亮度（[value]，范围 `0.0..1.0`）。
  ///
  /// Sets the screen brightness to [value] (`0.0..1.0`).
  ///
  /// - [value]：目标屏幕亮度值（`0.0..1.0`）。Target brightness (`0.0..1.0`).
  Future<void> setBrightness(double value);

  /// 切换桌面窗口全屏状态（[value] 为 `true` 进入全屏，`false` 退出全屏）。
  ///
  /// Toggles native desktop window fullscreen state (`true` to enter, `false` to exit).
  ///
  /// - [value]：是否进入全屏。Whether to enter fullscreen.
  Future<void> setWindowFullscreen(bool value);

  /// 截取当前播放画面帧，返回 [SnapshotData]（失败或无帧时返回 `null`）。
  ///
  /// Captures the current playback frame as [SnapshotData], or `null` if unavailable.
  ///
  /// 返回值 / Returns：截图载荷 [SnapshotData]，失败时返回 `null`。Snapshot payload or `null`.
  Future<SnapshotData?> takeSnapshot();

  /// 不起播探测媒体总时长（单位毫秒），失败或超时返回 `null`。
  ///
  /// Probes media duration in milliseconds for [request] without starting playback.
  ///
  /// - [request]：时长探测请求参数。Duration probe request.
  ///
  /// 返回值 / Returns：媒体总时长（毫秒），失败返回 `null`。Total duration in ms, or `null`.
  Future<int?> getDuration(DurationProbeRequest request);

  /// 不起播从媒体中抽取非黑候选封面帧列表。
  ///
  /// Extracts candidate cover frames for [request] without starting playback.
  ///
  /// - [request]：封面抽帧请求参数。Cover extraction request.
  ///
  /// 返回值 / Returns：抽取的 [CoverFrameData] 候选列表。List of candidate [CoverFrameData].
  Future<List<CoverFrameData>> extractCovers(CoverExtractRequest request);

  /// 同步磁盘缓存配置（[request]）至原生缓存引擎。
  ///
  /// Applies disk cache configuration [request] to the native cache engine.
  ///
  /// - [request]：完整缓存配置请求。Cache configuration request.
  Future<void> configureCache(CacheConfigRequest request);

  /// 预缓存指定网络媒体资源（[request]）。
  ///
  /// Precaches the network media specified by [request].
  ///
  /// - [request]：预缓存请求参数。Precache request payload.
  Future<void> precache(PrecacheRequest request);

  /// 取消指定 [cacheKey] 对应的进行中预缓存任务。
  ///
  /// Cancels an active precache task identified by [cacheKey].
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  Future<void> cancelPrecache(String cacheKey);

  /// 取消全部活跃与排队中的原生预缓存任务。
  ///
  /// Cancels all active and queued native precache tasks.
  Future<void> cancelAllPrecaches();

  /// 检查 [request] 对应的媒体是否已完整命中磁盘缓存。
  ///
  /// Returns whether the entry described by [request] is completely cached on disk.
  ///
  /// - [request]：单条缓存定位请求。Cache entry request.
  ///
  /// 返回值 / Returns：已完成完整缓存返回 `true`，否则返回 `false`。`true` if completely cached.
  Future<bool> isCached(CacheEntryRequest request);

  /// 查询 [request] 对应的单条媒体缓存详细状态与分片进度快照。
  ///
  /// Queries detailed on-disk cache status and segment counts for [request].
  ///
  /// - [request]：单条缓存定位请求。Cache entry request.
  ///
  /// 返回值 / Returns：缓存状态快照 [CacheStatusData]。Detailed [CacheStatusData] snapshot.
  Future<CacheStatusData> getCacheStatus(CacheEntryRequest request);

  /// 查询指定缓存目录（[cacheDir]）当前已占用的总字节数。
  ///
  /// Returns the total disk usage in bytes under [cacheDir] (or the default directory).
  ///
  /// - [cacheDir]：可选缓存根目录路径。Optional cache root directory path.
  ///
  /// 返回值 / Returns：当前已用总字节数。Total cached bytes on disk.
  Future<int> getCacheSize(String? cacheDir);

  /// 删除 [request] 对应的单条磁盘缓存记录。
  ///
  /// Removes the single cached entry identified by [request].
  ///
  /// - [request]：单条缓存定位请求。Cache entry request.
  Future<void> removeCache(CacheEntryRequest request);

  /// 清空指定缓存目录（[cacheDir]）下的全部非活跃缓存。
  ///
  /// Clears all unpinned cache entries under [cacheDir] (or the default directory).
  ///
  /// - [cacheDir]：可选缓存根目录路径。Optional cache root directory path.
  Future<void> clearCache(String? cacheDir);

  /// 清理指定缓存目录（[cacheDir]）下超过 TTL 且未固定的过期缓存，返回释放的总字节数。
  ///
  /// Purges non-pinned expired entries under [cacheDir] and returns total freed bytes.
  ///
  /// - [cacheDir]：可选缓存根目录路径。Optional cache root directory path.
  ///
  /// 返回值 / Returns：释放的磁盘总字节数。Total freed bytes.
  Future<int> clearExpiredCache(String? cacheDir);

  /// 锁定指定 [cacheKey]（引用计数加一），防止正在播放的缓存被 LRU 淘汰。
  ///
  /// Increments the pin reference count for [cacheKey] to protect it from LRU eviction.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  Future<void> pinCacheKey(String cacheKey);

  /// 解除 [cacheKey] 的一次防淘汰锁定（引用计数减一，归零后允许淘汰）。
  ///
  /// Decrements the pin reference count for [cacheKey], unpinning when zero.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  Future<void> unpinCacheKey(String cacheKey);
}

/// 基于 Pigeon [PlayerHostApi] 与 [PlayerFlutterApi] 的默认宿主桥接实现。
///
/// Native Interop（`PlayerHostApi.createWithNativeInteropApi()`）采用懒初始化，
/// 确保在 Flutter 引擎完全启动前不会过早触发 JNI/FFI 调用。
///
/// Default [VideoPlayerHostBridge] backed by Pigeon [PlayerHostApi] and
/// [PlayerFlutterApi]. Initializes Native Interop lazily to avoid invoking
/// JNI/FFI before engine startup.
class PigeonVideoPlayerHostBridge implements VideoPlayerHostBridge, PlayerFlutterApi {
  /// 创建基于 Pigeon 的宿主桥接实例。
  ///
  /// Creates a [PigeonVideoPlayerHostBridge] with optional test-only [hostApi]
  /// and [binaryMessenger] overrides.
  ///
  /// - [hostApi]：测试用可选 [PlayerHostApi] 覆盖实现。Optional test [PlayerHostApi] override.
  /// - [binaryMessenger]：测试用可选 [BinaryMessenger]。Optional test [BinaryMessenger].
  PigeonVideoPlayerHostBridge({
    @visibleForTesting PlayerHostApi? hostApi,
    @visibleForTesting this._binaryMessenger,
  }) : _hostApiOverride = hostApi;

  final PlayerHostApi? _hostApiOverride;
  final BinaryMessenger? _binaryMessenger;
  PlayerHostApi? _hostApi;
  bool _flutterApiSetUp = false;

  late final StreamController<PlayerEventData> _eventController =
      StreamController<PlayerEventData>.broadcast(onListen: _ensureFlutterApiSetUp);
  late final StreamController<bool> _fullscreenController = StreamController<bool>.broadcast(
    onListen: _ensureFlutterApiSetUp,
  );
  late final StreamController<CacheProgressData> _cacheProgressController =
      StreamController<CacheProgressData>.broadcast(onListen: _ensureFlutterApiSetUp);

  bool get _usesNativeInterop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  PlayerHostApi _resolveHostApi() {
    final override = _hostApiOverride;
    if (override != null) {
      return override;
    }
    return _hostApi ??= _usesNativeInterop
        ? PlayerHostApi.createWithNativeInteropApi(binaryMessenger: _binaryMessenger)
        : PlayerHostApi(binaryMessenger: _binaryMessenger);
  }

  void _ensureFlutterApiSetUp() {
    if (kIsWeb || _flutterApiSetUp) {
      return;
    }
    _flutterApiSetUp = true;
    try {
      PlayerFlutterApi.setUp(this, binaryMessenger: _binaryMessenger);
    } catch (_) {
      if (!isFlutterTestEnvironment) {
        _flutterApiSetUp = false;
        rethrow;
      }
    }
  }

  @override
  Stream<PlayerEventData> get events => _eventController.stream;

  @override
  Stream<bool> get fullscreenEvents => _fullscreenController.stream;

  @override
  Stream<CacheProgressData> get cacheProgressEvents => _cacheProgressController.stream;

  @override
  Future<void> onPlayerEvent(PlayerEventData event) async {
    if (!_eventController.isClosed) {
      _eventController.add(event);
    }
  }

  @override
  Future<void> onWindowFullscreen(bool isFullscreen) async {
    if (!_fullscreenController.isClosed) {
      _fullscreenController.add(isFullscreen);
    }
  }

  @override
  Future<void> onCacheProgress(CacheProgressData progress) async {
    if (!_cacheProgressController.isClosed) {
      _cacheProgressController.add(progress);
    }
  }

  @override
  Future<int> create() {
    _ensureFlutterApiSetUp();
    return _resolveHostApi().create();
  }

  @override
  Future<void> open(OpenMediaRequest request) {
    _ensureFlutterApiSetUp();
    return _resolveHostApi().open(request);
  }

  @override
  Future<void> play() => _resolveHostApi().play();

  @override
  Future<void> pause() => _resolveHostApi().pause();

  @override
  Future<void> seek(int positionMs) => _resolveHostApi().seek(positionMs);

  @override
  Future<void> setVolume(double volume) => _resolveHostApi().setVolume(volume);

  @override
  Future<void> setSpeed(double speed) => _resolveHostApi().setSpeed(speed);

  @override
  Future<void> setAspectRatioMode(NativeAspectRatioMode mode) =>
      _resolveHostApi().setAspectRatioMode(mode);

  @override
  Future<void> setVideoViewSize(double width, double height, double devicePixelRatio) =>
      _resolveHostApi().setVideoViewSize(width, height, devicePixelRatio);

  @override
  Future<void> showCastPicker() => _resolveHostApi().showCastPicker();

  @override
  Future<void> stopCasting() => _resolveHostApi().stopCasting();

  @override
  Future<void> dispose() => _resolveHostApi().dispose();

  @override
  Future<double> getBrightness() => _resolveHostApi().getBrightness();

  @override
  Future<void> setBrightness(double value) => _resolveHostApi().setBrightness(value);

  @override
  Future<void> setWindowFullscreen(bool value) => _resolveHostApi().setWindowFullscreen(value);

  @override
  Future<SnapshotData?> takeSnapshot() => _resolveHostApi().takeSnapshot();

  @override
  Future<int?> getDuration(DurationProbeRequest request) => _resolveHostApi().getDuration(request);

  @override
  Future<List<CoverFrameData>> extractCovers(CoverExtractRequest request) =>
      _resolveHostApi().extractCovers(request);

  @override
  Future<void> configureCache(CacheConfigRequest request) {
    _ensureFlutterApiSetUp();
    return _resolveHostApi().configureCache(request);
  }

  @override
  Future<void> precache(PrecacheRequest request) {
    _ensureFlutterApiSetUp();
    return _resolveHostApi().precache(request);
  }

  @override
  Future<void> cancelPrecache(String cacheKey) => _resolveHostApi().cancelPrecache(cacheKey);

  @override
  Future<void> cancelAllPrecaches() => _resolveHostApi().cancelAllPrecaches();

  @override
  Future<bool> isCached(CacheEntryRequest request) => _resolveHostApi().isCached(request);

  @override
  Future<CacheStatusData> getCacheStatus(CacheEntryRequest request) =>
      _resolveHostApi().getCacheStatus(request);

  @override
  Future<int> getCacheSize(String? cacheDir) => _resolveHostApi().getCacheSize(cacheDir);

  @override
  Future<void> removeCache(CacheEntryRequest request) => _resolveHostApi().removeCache(request);

  @override
  Future<void> clearCache(String? cacheDir) => _resolveHostApi().clearCache(cacheDir);

  @override
  Future<int> clearExpiredCache(String? cacheDir) => _resolveHostApi().clearExpiredCache(cacheDir);

  @override
  Future<void> pinCacheKey(String cacheKey) => _resolveHostApi().pinCacheKey(cacheKey);

  @override
  Future<void> unpinCacheKey(String cacheKey) => _resolveHostApi().unpinCacheKey(cacheKey);
}
