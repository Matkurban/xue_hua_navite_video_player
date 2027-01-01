import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../core/live_photo_source.dart';
import '../core/video_source.dart';
import '../data/enums/aspect_ratio_mode.dart';
import '../data/enums/live_photo_badge_position.dart';
import '../data/enums/live_photo_format.dart';
import '../data/enums/live_photo_play_mode.dart';
import '../data/enums/play_state.dart';
import '../data/models/live_photo_bundle.dart';
import '../data/models/live_photo_metadata.dart';
import '../data/models/navite_file.dart';
import '../player/video_player_controller.dart';
import '../utils/live_photo_extractor.dart';
import '../xue_hua_navite_video_player.dart';
import 'core_player.dart';
import 'style/video_player_theme.dart';
import 'widgets/live_photo_badge.dart';
import 'widgets/live_photo_still_view.dart';

/// 专用于展示与交互式播放动态照片（Live Photo / Motion Photo）的跨平台组件（移动端 + 桌面端 + Web）。
///
/// 特性：
/// - **全端原生解码与渲染**：
///   - iOS / macOS：基于 `AVPlayer` PlatformView
///   - Android：基于 Media3 `ExoPlayer` PlatformView
///   - Windows / Linux：基于 `libmpv` 软件渲染 `Texture`（并在桌面端对不支持直接解码的 `.heic` 静态图提供视频首帧自动回退）
///   - Web：基于 HTML5 `<video>`
/// - **双格式全兼容**：同时支持双文件配对实况照片（[LivePhotoSource.paired] / `.network` / `.file` / `.asset`）
///   与单文件内嵌动态照片（Google/Android/Xiaomi/OPPO/Samsung Motion Photo 及 macOS `.pvt` 包）。
/// - **五种交互模式与桌面端原生体验**：
///   - [LivePhotoPlayMode.longPress]：长按画面播放，松手恢复静态图（且在桌面端默认支持鼠标悬停左上角 `LIVE` 徽标即刻播放，对齐 macOS 系统相册体验）
///   - [LivePhotoPlayMode.hover]：鼠标移入画面即播放，移出恢复静态图（桌面端/Web 推荐）
///   - [LivePhotoPlayMode.tap]：点击画面或 `LIVE` 徽标完整播放一次
///   - [LivePhotoPlayMode.autoPlayOnce]：组件加载完成后自动播放一次
///   - [LivePhotoPlayMode.loop]：持续无缝循环播放
/// - **单会话自动协调**：当未传入外部 [controller] 时，组件仅在触发动态播放时按需申请原生播放器会话，
///   并在多个 [LivePhotoPlayer] 之间自动移交原生单会话。
/// - **合成安全**：原生 PlatformView / Web `HtmlElementView` 不会被包在 `Opacity` /
///   `Transform` / `ClipRRect` 祖先下（否则全端易黑屏）；微缩放与交叉淡入仅作用在静态封面上。
class LivePhotoPlayer extends SignalStatefulWidget {
  /// 创建跨平台动态照片播放组件。
  ///
  /// Creates a cross-platform [LivePhotoPlayer] for [source].
  const LivePhotoPlayer({
    super.key,
    required this.source,
    this.controller,
    this.playMode = LivePhotoPlayMode.longPress,
    this.enableBadgeHoverOnDesktop = true,
    this.badgePosition = LivePhotoBadgePosition.topLeft,
    this.badgePadding = const EdgeInsets.all(10),
    this.showBadge = true,
    this.badgeLabel = 'LIVE',
    this.showMuteButton = true,
    this.initiallyMuted = false,
    this.enableScaleEffect = true,
    this.activeScale = 1.035,
    this.enableHapticFeedback = true,
    this.fit = BoxFit.cover,
    this.aspectRatio,
    this.borderRadius,
    this.backgroundColor,
    this.crossfadeDuration = const Duration(milliseconds: 220),
    this.theme,
    this.onPlaybackStart,
    this.onPlaybackComplete,
    this.badgeBuilder,
    this.placeholderBuilder,
    this.errorBuilder,
  });

  /// 动态照片来源（支持配对图+视频、单文件 Motion Photo、内存字节或自动配对本地文件）。
  ///
  /// Live Photo / Motion Photo source descriptor.
  final LivePhotoSource source;

  /// 可选的外部 [VideoPlayerController]；为 `null` 时按需自动创建并协调单会话控制器。
  ///
  /// Optional external [VideoPlayerController]; auto-managed when `null`.
  final VideoPlayerController? controller;

  /// 动态照片触发与循环模式，默认 [LivePhotoPlayMode.longPress]。
  ///
  /// Interaction and playback trigger mode (defaults to [LivePhotoPlayMode.longPress]).
  final LivePhotoPlayMode playMode;

  /// 在桌面端/Web 是否允许鼠标悬停 `LIVE` 徽标直接触发播放，默认 `true`。
  ///
  /// Enables desktop/Web hover playback over the `LIVE` badge (defaults to `true`).
  final bool enableBadgeHoverOnDesktop;

  /// `LIVE` 徽标在画面四角的位置，默认 [LivePhotoBadgePosition.topLeft]。
  ///
  /// Corner placement of the `LIVE` badge (defaults to [LivePhotoBadgePosition.topLeft]).
  final LivePhotoBadgePosition badgePosition;

  /// `LIVE` 徽标距离边缘的内边距。
  ///
  /// Padding inset for the `LIVE` badge.
  final EdgeInsets badgePadding;

  /// 是否显示 `LIVE` 徽标，默认 `true`。
  ///
  /// Whether to show the `LIVE` badge overlay (defaults to `true`).
  final bool showBadge;

  /// 徽标文字，默认 `'LIVE'`（可设为 `'实况'` 等）。
  ///
  /// Text label shown on the badge (defaults to `'LIVE'`).
  final String badgeLabel;

  /// 是否在徽标旁展示静音切换按钮，默认 `true`。
  ///
  /// Whether to display the inline mute button beside the badge (defaults to `true`).
  final bool showMuteButton;

  /// 初始是否静音，默认 `false`。
  ///
  /// Initial mute state (defaults to `false`).
  final bool initiallyMuted;

  /// 播放动态效果时是否启用相册风格的微缩放动效，默认 `true`。
  ///
  /// Enables subtle Photos-style zoom animation during motion playback (defaults to `true`).
  final bool enableScaleEffect;

  /// 启用缩放动效时的目标缩放比例，默认 `1.035`。
  ///
  /// Target scale factor when [enableScaleEffect] is enabled (defaults to `1.035`).
  final double activeScale;

  /// 触发播放时是否产生轻触觉反馈（HapticFeedback），默认 `true`。
  ///
  /// Enables light haptic feedback on mobile playback triggers (defaults to `true`).
  final bool enableHapticFeedback;

  /// 画面填充方式，默认 [BoxFit.cover]。
  ///
  /// How the still cover and motion video fit inside the bounds (defaults to [BoxFit.cover]).
  final BoxFit fit;

  /// 可选宽高比约束；若为 `null` 则填满父容器。
  ///
  /// Optional aspect ratio constraint; fills parent when `null`.
  final double? aspectRatio;

  /// 可选圆角裁剪（视频激活时自动使用安全角遮罩以避免 PlatformView 黑屏）。
  ///
  /// Optional corner radius (uses a safe corner mask while video is mounted).
  final BorderRadius? borderRadius;

  /// 背景底色，默认读取 [VideoPlayerTheme.backgroundColor]。
  ///
  /// Background color behind the still and video surface.
  final Color? backgroundColor;

  /// 静态图与动态视频之间的交叉淡入淡出时长，默认 `220ms`。
  ///
  /// Crossfade duration between the still cover and motion video.
  final Duration crossfadeDuration;

  /// 可选的局部主题覆盖。
  ///
  /// Optional per-widget [VideoPlayerTheme] override.
  final VideoPlayerTheme? theme;

  /// 动态视频开始播放时的回调。
  ///
  /// Callback invoked when motion playback begins.
  final VoidCallback? onPlaybackStart;

  /// 动态视频自然播放结束或停止时的回调。
  ///
  /// Callback invoked when motion playback completes or stops.
  final VoidCallback? onPlaybackComplete;

  /// 自定义角标构建器。
  ///
  /// Custom builder replacing the default `LIVE` badge.
  final Widget Function(BuildContext context, bool isPlaying, bool isMuted)? badgeBuilder;

  /// 静态封面加载前的占位构建器。
  ///
  /// Optional placeholder builder shown before the still cover is ready.
  final Widget Function(BuildContext context)? placeholderBuilder;

  /// 解析或播放出错时的错误构建器。
  ///
  /// Optional error overlay builder shown when resolution or playback fails.
  final Widget Function(BuildContext context, String? errorMessage)? errorBuilder;

  @override
  State<LivePhotoPlayer> createState() => _LivePhotoPlayerState();
}

class _LivePhotoPlayerState extends State<LivePhotoPlayer> {
  /// 全局跟踪当前持有自动创建原生会话的 [_LivePhotoPlayerState]，确保列表中切换实况照片时安全移交。
  static _LivePhotoPlayerState? _activeAutoSessionOwner;

  final FlutterSignal<LivePhotoBundle?> _bundle = signal<LivePhotoBundle?>(null);
  final FlutterSignal<String?> _resolveError = signal<String?>(null);
  final FlutterSignal<bool> _resolving = signal<bool>(true);
  final FlutterSignal<bool> _wantsPlayback = signal<bool>(false);
  final FlutterSignal<bool> _showingVideo = signal<bool>(false);
  late final FlutterSignal<bool> _isMuted = signal<bool>(widget.initiallyMuted);
  final FlutterSignal<VideoPlayerController?> _internalController = signal<VideoPlayerController?>(
    null,
  );

  VoidCallback? _stateEffectDisposer;
  int _loadGeneration = 0;
  Timer? _stillMotionTimer;

  VideoPlayerController? get _activeControllerPeek =>
      widget.controller ?? _internalController.peek();

  /// Still-only Live Photo containers (Apple `MiPr` / vivo trailer HEIC, or unknown)
  /// have no playable motion URL. Opening the HEIC itself as a native "video" paints
  /// a black PlatformView once the still fades — keep the Flutter still opaque and
  /// skip the native surface. Real paired / embedded motion uses CorePlayer instead.
  static bool _isStillContainerBundle(LivePhotoBundle? bundle) {
    if (bundle == null) return false;
    final format = bundle.metadata.format;
    if (format == LivePhotoFormat.appleLivePhoto || format == LivePhotoFormat.unknown) {
      return true;
    }
    // Defensive: if video URL still points at an image container, do not mount video.
    final url = bundle.nativeVideoUrl.toLowerCase();
    return url.endsWith('.heic') ||
        url.endsWith('.heif') ||
        url.endsWith('.jpg') ||
        url.endsWith('.jpeg') ||
        url.endsWith('.png');
  }

  static bool get _isDesktopOrWeb {
    if (kIsWeb) return true;
    return defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;
  }

  VideoSource? get _initialImageSource => switch (widget.source) {
    PairedLivePhotoSource(:final image) => image,
    SingleFileLivePhotoSource(:final source) => source,
    BytesLivePhotoSource() => null,
  };

  @override
  void initState() {
    super.initState();
    if (widget.controller != null) {
      _bindController(widget.controller!);
    }
    _resolveSource();
  }

  @override
  void didUpdateWidget(covariant LivePhotoPlayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.controller, widget.controller)) {
      _unbindControllerEffects();
      if (oldWidget.controller == null) {
        _releaseInternalController();
      }
      if (widget.controller != null) {
        _bindController(widget.controller!);
      }
    }
    if (oldWidget.source != widget.source) {
      _stopPlayback(resetToStill: true);
      _resolveSource();
    } else if (oldWidget.playMode != widget.playMode) {
      _activeControllerPeek?.setLooping(widget.playMode == LivePhotoPlayMode.loop);
      if (widget.playMode == LivePhotoPlayMode.loop ||
          widget.playMode == LivePhotoPlayMode.autoPlayOnce) {
        _startPlayback();
      }
    }
  }

  @override
  void dispose() {
    _loadGeneration++;
    _stillMotionTimer?.cancel();
    _stillMotionTimer = null;
    _unbindControllerEffects();
    _releaseInternalController();
    _bundle.dispose();
    _resolveError.dispose();
    _resolving.dispose();
    _wantsPlayback.dispose();
    _showingVideo.dispose();
    _isMuted.dispose();
    _internalController.dispose();
    super.dispose();
  }

  Future<void> _resolveSource() async {
    final gen = ++_loadGeneration;
    batch(() {
      _resolving.value = true;
      _resolveError.value = null;
    });

    try {
      var bundle = await LivePhotoExtractor.resolve(widget.source);
      if (!mounted || gen != _loadGeneration) return;

      // On non-Apple platforms (Android / Windows / Linux / Web), Flutter's
      // built-in Skia/Impeller image codec does not decode .heic / .avif still
      // covers directly. Extract a PNG cover frame from the motion video stream
      // so the still cover displays on all 6 platforms!
      final isApplePlatform =
          !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.iOS ||
              defaultTargetPlatform == TargetPlatform.macOS);
      if (!isApplePlatform && _isUnsupportedNonAppleImageMime(bundle.imageFile?.mimeType)) {
        final covers = await XueHuaNaviteVideoPlayer.instance.extractCoverCandidates(
          bundle.videoSource,
          count: 1,
          minBrightness: 0.0,
        );
        if (!mounted || gen != _loadGeneration) return;
        if (covers.isNotEmpty) {
          bundle = LivePhotoBundle(
            imageFile: covers.first.image,
            imageSource: kIsWeb
                ? VideoSource.network(covers.first.image.uri)
                : VideoSource.file(covers.first.image.path),
            videoSource: bundle.videoSource,
            nativeVideoUrl: bundle.nativeVideoUrl,
            metadata: bundle.metadata,
          );
        }
      }

      batch(() {
        _bundle.value = bundle;
        _resolving.value = false;
      });

      if (widget.playMode == LivePhotoPlayMode.autoPlayOnce ||
          widget.playMode == LivePhotoPlayMode.loop) {
        await _startPlayback();
      }
    } catch (e) {
      if (!mounted || gen != _loadGeneration) return;

      // Last-resort still container so bare HEIC assets never surface a
      // FormatException banner — enter the same play flow as a successful resolve.
      LivePhotoBundle? stillOnly;
      final img = _initialImageSource;
      if (img != null) {
        String nativeUrl = img.identity;
        try {
          nativeUrl = await img.resolveToNativeUrl();
        } catch (_) {}
        NaviteFile? coverFile;
        try {
          final covers = await XueHuaNaviteVideoPlayer.instance.extractCoverCandidates(
            img,
            count: 1,
            minBrightness: 0.0,
          );
          if (!mounted || gen != _loadGeneration) return;
          if (covers.isNotEmpty) {
            coverFile = covers.first.image;
          }
        } catch (_) {}
        stillOnly = LivePhotoBundle(
          imageFile: coverFile,
          imageSource: img,
          videoSource: img,
          nativeVideoUrl: nativeUrl,
          metadata: const LivePhotoMetadata(format: LivePhotoFormat.unknown),
        );
      }

      if (!mounted || gen != _loadGeneration) return;
      batch(() {
        // Prefer a quiet still-container over a sticky FormatException overlay.
        _resolveError.value = stillOnly == null ? e.toString() : null;
        _bundle.value = stillOnly;
        _resolving.value = false;
      });
    }
  }

  static bool _isUnsupportedNonAppleImageMime(String? mime) {
    if (mime == null) return false;
    final lower = mime.toLowerCase();
    return lower.contains('heic') || lower.contains('heif') || lower.contains('avif');
  }

  void _invokeUserCallbackSafely(VoidCallback? callback) {
    if (callback == null) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) callback();
      });
    } else {
      callback();
    }
  }

  void _bindController(VideoPlayerController controller) {
    _unbindControllerEffects();
    _stateEffectDisposer = effect(() {
      final state = controller.playState.value;
      final muted = controller.muted.value;
      final errMsg = controller.errorMessage.value;
      if (!mounted ||
          _isMuted.disposed ||
          _wantsPlayback.disposed ||
          _showingVideo.disposed ||
          _resolveError.disposed) {
        return;
      }

      if (_isMuted.peek() != muted) {
        _isMuted.value = muted;
      }

      if (state == PlayState.playing && _wantsPlayback.peek()) {
        if (!_showingVideo.peek()) {
          _showingVideo.value = true;
          _invokeUserCallbackSafely(widget.onPlaybackStart);
        }
      } else if (state == PlayState.completed && widget.playMode != LivePhotoPlayMode.loop) {
        if (_showingVideo.peek() || _wantsPlayback.peek()) {
          batch(() {
            _wantsPlayback.value = false;
            _showingVideo.value = false;
          });
          _invokeUserCallbackSafely(widget.onPlaybackComplete);
        }
      } else if (state == PlayState.error) {
        batch(() {
          _wantsPlayback.value = false;
          _showingVideo.value = false;
          _resolveError.value = errMsg;
        });
      }
    });
  }

  void _unbindControllerEffects() {
    _stateEffectDisposer?.call();
    _stateEffectDisposer = null;
  }

  bool _canContinuePlaybackWith(VideoPlayerController ctrl) {
    if (!mounted ||
        _wantsPlayback.disposed ||
        _showingVideo.disposed ||
        _isMuted.disposed ||
        _internalController.disposed) {
      return false;
    }
    if (!_wantsPlayback.peek()) {
      return false;
    }
    if (widget.controller != null) {
      return identical(widget.controller, ctrl);
    }
    return identical(_internalController.peek(), ctrl);
  }

  Future<VideoPlayerController> _ensureControllerReady() async {
    final externalCtrl = widget.controller;
    if (externalCtrl != null) {
      return externalCtrl;
    }

    final existingInternal = _internalController.peek();
    if (existingInternal != null) {
      return existingInternal;
    }

    // Release any other LivePhotoPlayer holding the process-wide native session.
    if (_activeAutoSessionOwner != null && !identical(_activeAutoSessionOwner, this)) {
      _activeAutoSessionOwner!._preemptAutoSession();
    }

    final ctrl = VideoPlayerController();
    _internalController.value = ctrl;
    _activeAutoSessionOwner = this;
    await ctrl.initialize();
    if (!mounted ||
        _internalController.disposed ||
        _isMuted.disposed ||
        !identical(_internalController.peek(), ctrl)) {
      return ctrl;
    }
    if (_isMuted.peek()) {
      await ctrl.setMuted(true);
      if (!mounted ||
          _internalController.disposed ||
          _isMuted.disposed ||
          !identical(_internalController.peek(), ctrl)) {
        return ctrl;
      }
    }
    _bindController(ctrl);
    return ctrl;
  }

  void _preemptAutoSession() {
    _unbindControllerEffects();
    final ctrl = _internalController.peek();
    if (identical(_activeAutoSessionOwner, this)) {
      _activeAutoSessionOwner = null;
    }
    if (!_internalController.disposed) {
      batch(() {
        _wantsPlayback.value = false;
        _showingVideo.value = false;
        _internalController.value = null;
      });
    }
    if (ctrl != null) {
      unawaited(ctrl.dispose());
    }
  }

  void _releaseInternalController() {
    final ctrl = _internalController.peek();
    if (!_internalController.disposed) {
      _internalController.value = null;
    }
    if (identical(_activeAutoSessionOwner, this)) {
      _activeAutoSessionOwner = null;
    }
    if (ctrl != null) {
      unawaited(ctrl.dispose());
    }
  }

  Future<void> _startPlayback() async {
    if (!mounted ||
        _bundle.disposed ||
        _wantsPlayback.disposed ||
        _showingVideo.disposed ||
        _resolveError.disposed) {
      return;
    }
    final bundle = _bundle.peek();
    if (bundle == null) return;
    // Failed resolve with empty motion URL — keep still, do not open native video.
    if (bundle.nativeVideoUrl.isEmpty) {
      return;
    }

    if (widget.enableHapticFeedback &&
        !_isDesktopOrWeb &&
        (widget.playMode == LivePhotoPlayMode.longPress ||
            widget.playMode == LivePhotoPlayMode.tap)) {
      HapticFeedback.lightImpact();
    }

    // Still-container HEIC: animate the Flutter cover only. Never mount CorePlayer
    // / fade the still (that is what produced the fullscreen black stage).
    if (_isStillContainerBundle(bundle)) {
      _stillMotionTimer?.cancel();
      batch(() {
        _wantsPlayback.value = true;
        _showingVideo.value = false;
        _resolveError.value = null;
      });
      widget.onPlaybackStart?.call();
      if (widget.playMode == LivePhotoPlayMode.loop) {
        return;
      }
      if (widget.playMode == LivePhotoPlayMode.longPress) {
        // Released via gesture onLongPressEnd / onLongPressCancel.
        return;
      }
      _stillMotionTimer = Timer(const Duration(milliseconds: 2800), () {
        if (!mounted || _wantsPlayback.disposed || !_wantsPlayback.peek()) return;
        _stopPlayback(resetToStill: true);
      });
      return;
    }

    batch(() {
      _wantsPlayback.value = true;
      _resolveError.value = null;
    });

    try {
      final ctrl = await _ensureControllerReady();
      if (!_canContinuePlaybackWith(ctrl)) return;

      await ctrl.setAspectRatioMode(_mapBoxFitToAspectRatioMode(widget.fit));
      if (!_canContinuePlaybackWith(ctrl)) return;
      await ctrl.setMuted(_isMuted.peek());
      if (!_canContinuePlaybackWith(ctrl)) return;
      ctrl.setLooping(widget.playMode == LivePhotoPlayMode.loop);

      if (ctrl.currentUrl.value == widget.source.identity &&
          ctrl.playState.value != PlayState.idle &&
          ctrl.playState.value != PlayState.error) {
        await ctrl.seek(Duration.zero);
        if (!_canContinuePlaybackWith(ctrl)) return;
        await ctrl.play();
      } else {
        await ctrl.playLivePhoto(widget.source, loop: widget.playMode == LivePhotoPlayMode.loop);
      }
    } catch (_) {
      if (!mounted || _wantsPlayback.disposed || _showingVideo.disposed) return;
      // Soft-fail back to the still — do not sticky a FormatException banner over
      // valid HEIC Live Photo assets when native open fails.
      batch(() {
        _wantsPlayback.value = false;
        _showingVideo.value = false;
      });
      widget.onPlaybackComplete?.call();
    }
  }

  Future<void> _stopPlayback({bool resetToStill = true}) async {
    _stillMotionTimer?.cancel();
    _stillMotionTimer = null;
    if (_showingVideo.disposed || _wantsPlayback.disposed) return;
    final wasShowing = _showingVideo.peek() || _wantsPlayback.peek();
    if (resetToStill && mounted) {
      batch(() {
        _wantsPlayback.value = false;
        _showingVideo.value = false;
      });
    } else {
      batch(() {
        _wantsPlayback.value = false;
        _showingVideo.value = false;
      });
    }
    final ctrl = _activeControllerPeek;
    if (ctrl != null) {
      try {
        await ctrl.pause();
      } catch (_) {}
    }
    if (wasShowing && mounted) {
      widget.onPlaybackComplete?.call();
    }
  }

  Future<void> _toggleMute() async {
    final next = !_isMuted.peek();
    _isMuted.value = next;
    final ctrl = _activeControllerPeek;
    if (ctrl != null) {
      await ctrl.setMuted(next);
    }
  }

  void _handleBadgeOrTapTrigger() {
    if (_wantsPlayback.peek() || _showingVideo.peek()) {
      if (widget.playMode != LivePhotoPlayMode.loop) {
        _stopPlayback(resetToStill: true);
        return;
      }
    }
    _startPlayback();
  }

  static AspectRatioMode _mapBoxFitToAspectRatioMode(BoxFit fit) {
    return switch (fit) {
      BoxFit.cover => AspectRatioMode.fill,
      BoxFit.fill => AspectRatioMode.stretch,
      _ => AspectRatioMode.fit,
    };
  }

  @override
  Widget build(BuildContext context) {
    final effectiveTheme = widget.theme ?? VideoPlayerTheme.of(context);
    final bg = widget.backgroundColor ?? effectiveTheme.backgroundColor;

    final bundle = _bundle.value;
    final resolveError = _resolveError.value;
    final resolving = _resolving.value;
    final wantsPlayback = _wantsPlayback.value;
    final showingVideo = _showingVideo.value;
    final isMuted = _isMuted.value;
    final ctrl = widget.controller ?? _internalController.value;
    final isStillContainer = _isStillContainerBundle(bundle);

    final scale = (widget.enableScaleEffect && (showingVideo || wantsPlayback))
        ? widget.activeScale
        : 1.0;
    final enableBadgeHover =
        widget.enableBadgeHoverOnDesktop &&
        _isDesktopOrWeb &&
        widget.playMode != LivePhotoPlayMode.loop;

    // Platform views / HtmlElementView / (on some hosts) Texture go black when an
    // ancestor applies Opacity, Transform/Scale, or ClipRRect. Keep [CorePlayer]
    // free of those effects; animate/clip only the Flutter still cover on top.
    Widget stillCover = LivePhotoStillView(
      bundle: bundle,
      fallbackImageSource: _initialImageSource,
      fit: widget.fit,
      placeholderBuilder: widget.placeholderBuilder,
    );
    if (widget.borderRadius != null) {
      stillCover = ClipRRect(borderRadius: widget.borderRadius!, child: stillCover);
    }

    Widget content;
    final errorBanner = resolveError == null
        ? null
        : (widget.errorBuilder != null
              ? widget.errorBuilder!(context, resolveError)
              : ColoredBox(
                  color: Colors.black54,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text(
                      resolveError,
                      style: TextStyle(color: effectiveTheme.foregroundColor, fontSize: 12),
                      textAlign: TextAlign.center,
                    ),
                  ),
                ));

    if (resolveError != null && bundle == null && ctrl == null) {
      // Keep the still fallback (Apple HEIC) under the error — never an empty black stage.
      content = ColoredBox(
        color: bg,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            Positioned.fill(child: stillCover),
            if (errorBanner != null) Center(child: errorBanner),
          ],
        ),
      );
      if (widget.borderRadius != null) {
        content = ClipRRect(borderRadius: widget.borderRadius!, child: content);
      }
    } else {
      content = ColoredBox(
        color: bg,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            // 1. Native / web video surface — no Opacity / Scale / ClipRRect ancestors.
            // Mount only while playback is requested/visible so an idle/failed
            // controller cannot paint a black platform/texture stage under the still.
            if (ctrl != null &&
                (wantsPlayback || showingVideo) &&
                resolveError == null &&
                !isStillContainer)
              Positioned.fill(
                key: const ValueKey<String>('live_photo_video_surface'),
                child: IgnorePointer(
                  child: CorePlayer(
                    controller: ctrl,
                    backgroundColor: Colors.transparent,
                    loadingBuilder: (_) => const SizedBox.shrink(),
                  ),
                ),
              ),

            // 2. Still cover fades/scales out over the opaque video surface.
            Positioned.fill(
              child: IgnorePointer(
                child: AnimatedOpacity(
                  key: const ValueKey<String>('live_photo_still_opacity'),
                  opacity: (showingVideo && !isStillContainer) ? 0.0 : 1.0,
                  duration: widget.crossfadeDuration,
                  curve: Curves.easeInOut,
                  child: AnimatedScale(
                    scale: scale,
                    duration: widget.crossfadeDuration,
                    curve: Curves.easeOutCubic,
                    child: stillCover,
                  ),
                ),
              ),
            ),

            // 3. Interactive gesture & desktop mouse hover layer
            Positioned.fill(
              child: MouseRegion(
                key: const ValueKey<String>('live_photo_mouse_region'),
                cursor:
                    widget.playMode == LivePhotoPlayMode.tap ||
                        widget.playMode == LivePhotoPlayMode.hover
                    ? SystemMouseCursors.click
                    : MouseCursor.defer,
                onEnter: widget.playMode == LivePhotoPlayMode.hover
                    ? (_) => _startPlayback()
                    : null,
                onExit: widget.playMode == LivePhotoPlayMode.hover
                    ? (_) => _stopPlayback(resetToStill: true)
                    : null,
                child: GestureDetector(
                  key: const ValueKey<String>('live_photo_gesture_detector'),
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.playMode == LivePhotoPlayMode.tap ? _handleBadgeOrTapTrigger : null,
                  onLongPressStart: (_) {
                    if (widget.playMode == LivePhotoPlayMode.longPress ||
                        widget.playMode == LivePhotoPlayMode.autoPlayOnce) {
                      _startPlayback();
                    }
                  },
                  onLongPressEnd: (_) {
                    if (widget.playMode == LivePhotoPlayMode.longPress) {
                      _stopPlayback(resetToStill: true);
                    }
                  },
                  onLongPressCancel: () {
                    if (widget.playMode == LivePhotoPlayMode.longPress) {
                      _stopPlayback(resetToStill: true);
                    }
                  },
                  child: const SizedBox.expand(),
                ),
              ),
            ),

            // 4. Corner LIVE badge & mute button
            if (widget.showBadge)
              Positioned.fill(
                child: SafeArea(
                  minimum: widget.badgePadding,
                  child: Align(
                    alignment: widget.badgePosition.alignment,
                    child: widget.badgeBuilder != null
                        ? widget.badgeBuilder!(context, showingVideo, isMuted)
                        : LivePhotoBadge(
                            label: widget.badgeLabel,
                            isPlaying: showingVideo,
                            isLoading: resolving || (wantsPlayback && !showingVideo),
                            showMuteButton: widget.showMuteButton,
                            isMuted: isMuted,
                            onTap: _handleBadgeOrTapTrigger,
                            onHoverStart: enableBadgeHover ? _startPlayback : null,
                            onHoverEnd: enableBadgeHover
                                ? () => _stopPlayback(resetToStill: true)
                                : null,
                            onToggleMute: _toggleMute,
                          ),
                  ),
                ),
              ),

            // 5. Resolve/play error overlay (keep still visible underneath).
            if (errorBanner != null)
              Positioned.fill(
                child: IgnorePointer(
                  ignoring: false,
                  child: Align(
                    alignment: Alignment.bottomCenter,
                    child: SafeArea(
                      child: Padding(padding: const EdgeInsets.all(12), child: errorBanner),
                    ),
                  ),
                ),
              ),
          ],
        ),
      );

      // Never ClipRRect a tree that contains the video surface: PlatformView /
      // HtmlElementView go black under clip ancestors. When a controller is
      // mounted, soft-mask the corners instead. Still-only (ctrl == null) may
      // use a real ClipRRect safely.
      if (widget.borderRadius != null) {
        if (ctrl == null) {
          content = ClipRRect(borderRadius: widget.borderRadius!, child: content);
        } else {
          content = Stack(
            fit: StackFit.expand,
            children: <Widget>[
              content,
              Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _RoundedRectCornerMaskPainter(
                      borderRadius: widget.borderRadius!,
                      color: Theme.of(context).scaffoldBackgroundColor,
                    ),
                  ),
                ),
              ),
            ],
          );
        }
      }
    }

    if (widget.aspectRatio != null) {
      content = AspectRatio(aspectRatio: widget.aspectRatio!, child: content);
    }

    if (widget.theme != null) {
      final baseTheme = Theme.of(context);
      content = Theme(
        data: baseTheme.copyWith(
          extensions: [
            ...baseTheme.extensions.values.where((ext) => ext is! VideoPlayerTheme),
            effectiveTheme,
          ],
        ),
        child: content,
      );
    }

    return content;
  }
}

/// Paints the four corners outside a rounded rect so platform-view video can
/// keep an apparent border radius without a clipping ancestor.
class _RoundedRectCornerMaskPainter extends CustomPainter {
  const _RoundedRectCornerMaskPainter({required this.borderRadius, required this.color});

  final BorderRadius borderRadius;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final outer = Path()..addRect(Offset.zero & size);
    final inner = Path()..addRRect(borderRadius.toRRect(Offset.zero & size));
    final path = Path.combine(PathOperation.difference, outer, inner);
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(covariant _RoundedRectCornerMaskPainter oldDelegate) {
    return oldDelegate.borderRadius != borderRadius || oldDelegate.color != color;
  }
}
