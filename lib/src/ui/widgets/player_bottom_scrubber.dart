import 'package:material_ui/material_ui.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../../player/video_player_controller.dart';
import '../style/player_icon_catalog.dart';
import '../style/video_player_theme.dart';
import '../video_player_slot_context.dart';
import 'player_glass_surface.dart';
import 'player_icon_button.dart';
import 'player_menu_button.dart';
import 'player_scrubber_slider.dart';

/// 默认底部进度条与控制栏组件，自动适配 Material 与 Cupertino 设计风格。
///
/// 采用叶子级局部响应式隔离：外层布局、`PlayerGlassSurface` 高斯模糊与倍速菜单锚点保持静态，
/// 10Hz 播放进度更新仅局部重建进度与时间簇组件。
///
/// Default bottom scrubber bar of `VideoPlayer`, adapting to Material and Cupertino
/// styles with surgical leaf-level reactive isolation so 10Hz position ticks never
/// rebuild `PlayerGlassSurface` or popup menu anchors.
class PlayerBottomScrubber extends StatefulWidget {
  /// 创建底部进度条与控制栏组件。
  ///
  /// Creates a [PlayerBottomScrubber].
  const PlayerBottomScrubber({
    super.key,
    required this.slot,
    required this.onInteractStart,
    required this.onInteractEnd,
    required this.onInteract,
    required this.enableFullscreen,
  });

  /// 当前播放器槽位上下文（控制器、主题与显隐控制回调）。
  ///
  /// Slot context providing controller, theme, and visibility callbacks.
  final VideoPlayerSlotContext slot;

  /// 用户开始拖动进度条时的回调（用于暂停自动隐藏计时器）。
  ///
  /// Invoked when scrubbing starts to pause the auto-hide timer.
  final VoidCallback onInteractStart;

  /// 用户结束拖动进度条时的回调（用于恢复自动隐藏计时器）。
  ///
  /// Invoked when scrubbing ends to resume the auto-hide timer.
  final VoidCallback onInteractEnd;

  /// 用户点击静音、倍速或全屏按钮时的交互通知回调。
  ///
  /// Invoked on button interactions to refresh chrome visibility.
  final VoidCallback onInteract;

  /// 是否显示底栏右侧的全屏切换按钮。
  ///
  /// Whether to render the fullscreen toggle button.
  final bool enableFullscreen;

  @override
  State<PlayerBottomScrubber> createState() => _PlayerBottomScrubberState();
}

class _PlayerBottomScrubberState extends State<PlayerBottomScrubber> {
  final FlutterSignal<double?> _dragValue = signal<double?>(null);
  VoidCallback? _durationResetDisposer;

  static const List<double> _speeds = <double>[0.5, 1.0, 1.25, 1.5, 2.0];

  @override
  void initState() {
    super.initState();
    _bindDurationListener();
  }

  void _cancelActiveDrag({bool notifyInteractEnd = true}) {
    if (!_dragValue.disposed && _dragValue.peek() != null) {
      _dragValue.value = null;
      if (notifyInteractEnd) {
        widget.onInteractEnd();
      }
    }
  }

  void _bindDurationListener() {
    _durationResetDisposer?.call();
    _durationResetDisposer = effect(() {
      final hasDuration = widget.slot.controller.duration.value.inMilliseconds > 0;
      if (!hasDuration && _dragValue.peek() != null) {
        _cancelActiveDrag();
      }
    });
  }

  @override
  void didUpdateWidget(covariant PlayerBottomScrubber oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.slot.controller, widget.slot.controller)) {
      _cancelActiveDrag();
      _bindDurationListener();
    }
  }

  @override
  void dispose() {
    _durationResetDisposer?.call();
    _durationResetDisposer = null;
    _dragValue.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = widget.slot.theme;
    final controller = widget.slot.controller;
    final isCupertino = style.isCupertinoFor(context);

    final row = Row(
      spacing: 8,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        SignalBuilder(
          builder: (BuildContext context) {
            final bool muted = controller.muted.value || controller.volume.value == 0;
            return PlayerIconButton(
              compact: true,
              onPressed: () {
                controller.toggleMuted();
                widget.onInteract();
              },
              color: style.foregroundColor,
              icon: Icon(
                PlayerIconCatalog.volume(isCupertino: isCupertino, muted: muted),
                size: style.chromeIconSize,
              ),
            );
          },
        ),
        Expanded(
          child: _BottomScrubberTimelineCluster(
            controller: controller,
            style: style,
            dragValue: _dragValue,
            onInteractStart: widget.onInteractStart,
            onInteractEnd: widget.onInteractEnd,
          ),
        ),
        PlayerMenuButton(
          compact: isCupertino,
          icon: PlayerIconCatalog.speed(isCupertino: isCupertino),
          color: style.foregroundColor,
          tooltip: '倍速',
          menuBuilder: (BuildContext context, VoidCallback hideMenu) {
            return SignalBuilder(
              builder: (BuildContext context) {
                final double speed = controller.speed.value;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    for (var i = 0; i < _speeds.length; i++)
                      PlayerMenuOptionTile(
                        label: '${_speeds[i]}x',
                        selected: (_speeds[i] - speed).abs() < 0.01,
                        showDivider: i < _speeds.length - 1,
                        onTap: () {
                          controller.setSpeed(_speeds[i]);
                          hideMenu();
                          widget.onInteract();
                        },
                      ),
                  ],
                );
              },
            );
          },
        ),
        if (widget.enableFullscreen)
          SignalBuilder(
            builder: (BuildContext context) {
              final bool fullscreen = controller.isFullscreen.value;
              return PlayerIconButton(
                compact: true,
                onPressed: () {
                  controller.toggleFullscreen();
                  widget.onInteract();
                },
                color: style.foregroundColor,
                icon: Icon(
                  PlayerIconCatalog.fullscreen(isCupertino: isCupertino, isFullscreen: fullscreen),
                  size: style.chromeIconSize,
                ),
              );
            },
          ),
      ],
    );

    final Widget bar = isCupertino
        ? PlayerGlassSurface(
            backgroundColor: style.barBackgroundColor,
            borderRadius: style.barBorderRadius,
            blurSigma: style.backdropBlurSigma,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: row,
          )
        : row;

    return Padding(padding: style.bottomBarPadding, child: bar);
  }
}

/// 独立叶子级响应式进度与时间簇（正计时 + 双层缓冲滑块 + 倒计时），隔离 10Hz 播放进度刷新。
///
/// Isolated leaf-level reactive timeline cluster (elapsed time + dual-layer buffered
/// scrubber + remaining time) shielding sibling chrome from 10Hz position ticks.
class _BottomScrubberTimelineCluster extends SignalWidget {
  const _BottomScrubberTimelineCluster({
    required this.controller,
    required this.style,
    required this.dragValue,
    required this.onInteractStart,
    required this.onInteractEnd,
  });

  final VideoPlayerController controller;
  final VideoPlayerTheme style;
  final FlutterSignal<double?> dragValue;
  final VoidCallback onInteractStart;
  final VoidCallback onInteractEnd;

  static String _formatDuration(Duration duration, {bool negative = false}) {
    if (duration.isNegative) duration = Duration.zero;
    final totalSeconds = duration.inSeconds;
    final hours = totalSeconds ~/ 3600;
    final minutes = (totalSeconds % 3600) ~/ 60;
    final seconds = totalSeconds % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    final body = hours > 0
        ? '${two(hours)}:${two(minutes)}:${two(seconds)}'
        : '${two(minutes)}:${two(seconds)}';
    return negative ? '-$body' : body;
  }

  @override
  Widget build(BuildContext context) {
    final Duration duration = controller.duration.value;
    final Duration position = controller.position.value;
    final double progress = controller.progressPercent.value;
    final double buffered = controller.bufferedPercent.value;
    final double? dragging = dragValue.value;

    final bool hasDuration = duration.inMilliseconds > 0;
    final double effectiveValue = hasDuration ? (dragging ?? progress).clamp(0.0, 1.0) : 0.0;
    final Duration previewDuration = hasDuration
        ? (dragging != null
              ? Duration(milliseconds: (duration.inMilliseconds * effectiveValue).round())
              : position)
        : Duration.zero;

    final int totalSeconds = hasDuration ? duration.inSeconds : 0;
    final int elapsedSeconds = hasDuration ? previewDuration.inSeconds.clamp(0, totalSeconds) : 0;
    final int remainingSeconds = hasDuration
        ? (totalSeconds - elapsedSeconds).clamp(0, totalSeconds)
        : 0;

    return Row(
      spacing: 8,
      crossAxisAlignment: CrossAxisAlignment.center,
      children: <Widget>[
        Text(_formatDuration(Duration(seconds: elapsedSeconds)), style: style.timeTextStyle),
        Expanded(
          child: PlayerScrubberSlider(
            key: const ValueKey<String>('video_player_scrubber'),
            value: effectiveValue,
            bufferedValue: hasDuration ? buffered : 0.0,
            activeColor: style.scrubberActiveColor,
            bufferedColor: style.scrubberBufferedColor,
            inactiveColor: style.scrubberInactiveColor,
            thumbColor: style.scrubberThumbColor,
            thumbShadowColor: style.scrubberThumbShadowColor,
            trackHeight: style.scrubberTrackHeight,
            activeTrackHeight: style.scrubberActiveTrackHeight,
            thumbRadius: style.scrubberThumbRadius,
            activeThumbRadius: style.scrubberActiveThumbRadius,
            onChangeStart: hasDuration
                ? (double v) {
                    dragValue.value = v;
                    onInteractStart();
                  }
                : null,
            onChanged: hasDuration
                ? (double v) {
                    dragValue.value = v;
                  }
                : null,
            onChangeEnd: hasDuration
                ? (double v) {
                    final Duration target = Duration(
                      milliseconds: (duration.inMilliseconds * v).round(),
                    );
                    controller.seek(target);
                    dragValue.value = null;
                    onInteractEnd();
                  }
                : null,
          ),
        ),
        Text(
          _formatDuration(Duration(seconds: remainingSeconds), negative: true),
          style: style.timeTextStyle,
        ),
      ],
    );
  }
}
