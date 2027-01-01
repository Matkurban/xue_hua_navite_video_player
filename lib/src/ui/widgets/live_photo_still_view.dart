import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../../core/video_source.dart';
import '../../data/models/live_photo_bundle.dart';
import '../../data/models/navite_file.dart';

/// 跨平台渲染动态照片静态封面图的组件（支持内存字节、本地文件、Asset 与网络 URL）。
///
/// Cross-platform widget that renders the still cover image of a [LivePhotoBundle]
/// without importing `dart:io` directly.
class LivePhotoStillView extends SignalStatefulWidget {
  /// 创建动态照片静态封面图展示组件。
  ///
  /// Creates a [LivePhotoStillView].
  const LivePhotoStillView({
    super.key,
    this.bundle,
    this.fallbackImageSource,
    this.fit = BoxFit.cover,
    this.placeholderBuilder,
  });

  /// 已解析的动态照片资源包（优先从中读取静态图文件或来源）。
  ///
  /// Resolved [LivePhotoBundle] whose still image is rendered when available.
  final LivePhotoBundle? bundle;

  /// 当 [bundle] 尚未就绪或不含图片源时使用的回退图片源。
  ///
  /// Fallback [VideoSource] used when [bundle] is not yet resolved.
  final VideoSource? fallbackImageSource;

  /// 图片在容器中的填充适配方式，默认 [BoxFit.cover]。
  ///
  /// How the still cover image fits within its bounds (defaults to [BoxFit.cover]).
  final BoxFit fit;

  /// 封面加载前或解码失败时的占位组件构建器。
  ///
  /// Optional placeholder builder shown while loading or on decode failure.
  final Widget Function(BuildContext context)? placeholderBuilder;

  @override
  State<LivePhotoStillView> createState() => _LivePhotoStillViewState();
}

class _LivePhotoStillViewState extends State<LivePhotoStillView> {
  final FlutterSignal<Uint8List?> _cachedBytes = signal<Uint8List?>(null);
  final FlutterSignal<bool> _loadingLocalBytes = signal<bool>(false);
  String? _cachedKey;

  @override
  void initState() {
    super.initState();
    _prepareImageBytes();
  }

  @override
  void didUpdateWidget(covariant LivePhotoStillView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bundle != widget.bundle ||
        oldWidget.fallbackImageSource != widget.fallbackImageSource) {
      _prepareImageBytes();
    }
  }

  @override
  void dispose() {
    _cachedKey = null;
    _cachedBytes.dispose();
    _loadingLocalBytes.dispose();
    super.dispose();
  }

  void _prepareImageBytes() {
    final naviteFile = widget.bundle?.imageFile;
    final imgSource = widget.bundle?.imageSource ?? widget.fallbackImageSource;

    if (naviteFile != null && !_isDirectUrl(naviteFile.uri)) {
      _loadFromNaviteFile(naviteFile);
      return;
    }

    if (imgSource is FileVideoSource && !kIsWeb) {
      _loadFromNaviteFile(NaviteFile.fromLocation(imgSource.path));
      return;
    }

    _cachedKey = null;
    batch(() {
      _cachedBytes.value = null;
      _loadingLocalBytes.value = false;
    });
  }

  void _loadFromNaviteFile(NaviteFile file) {
    final key = file.uri;
    if (_cachedKey == key && (_cachedBytes.peek() != null || _loadingLocalBytes.peek())) {
      return;
    }
    _cachedKey = key;
    _loadingLocalBytes.value = true;
    file
        .readAsBytes()
        .then<void>((Uint8List bytes) {
          if (mounted && _cachedKey == key && !_cachedBytes.disposed) {
            batch(() {
              _cachedBytes.value = bytes;
              _loadingLocalBytes.value = false;
            });
          }
        })
        .catchError((Object _) {
          if (mounted && _cachedKey == key && !_loadingLocalBytes.disposed) {
            _loadingLocalBytes.value = false;
          }
        });
  }

  static bool _isDirectUrl(String uri) {
    return uri.startsWith('http://') ||
        uri.startsWith('https://') ||
        uri.startsWith('blob:') ||
        (kIsWeb && uri.startsWith('assets/'));
  }

  Widget _buildPlaceholder(BuildContext context) {
    return widget.placeholderBuilder?.call(context) ??
        const ColoredBox(
          color: Color(0xFF1A1A1A),
          child: Center(child: Icon(Icons.photo_outlined, color: Color(0x66FFFFFF), size: 36)),
        );
  }

  @override
  Widget build(BuildContext context) {
    final naviteFile = widget.bundle?.imageFile;
    final imgSource = widget.bundle?.imageSource ?? widget.fallbackImageSource;
    final bytes = _cachedBytes.value;
    final loadingLocal = _loadingLocalBytes.value;

    // 1. In-memory or preloaded local file bytes
    if (bytes != null) {
      return Image.memory(
        bytes,
        key: const ValueKey<String>('live_photo_still_image'),
        fit: widget.fit,
        gaplessPlayback: true,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, _, _) => _buildPlaceholder(context),
      );
    }

    // 2. Asset source (when not yet extracted into a NaviteFile)
    if (imgSource is AssetVideoSource && !loadingLocal) {
      return Image.asset(
        imgSource.assetPath,
        key: const ValueKey<String>('live_photo_still_image'),
        bundle: imgSource.bundle,
        fit: widget.fit,
        gaplessPlayback: true,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, _, _) => _buildPlaceholder(context),
      );
    }

    // 3. Direct network / blob URL
    if (naviteFile != null && _isDirectUrl(naviteFile.uri)) {
      return Image.network(
        naviteFile.uri,
        key: const ValueKey<String>('live_photo_still_image'),
        fit: widget.fit,
        gaplessPlayback: true,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, _, _) => _buildPlaceholder(context),
      );
    }
    if (imgSource is NetworkVideoSource) {
      return Image.network(
        imgSource.url,
        key: const ValueKey<String>('live_photo_still_image'),
        fit: widget.fit,
        gaplessPlayback: true,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (context, _, _) => _buildPlaceholder(context),
      );
    }

    return _buildPlaceholder(context);
  }
}
