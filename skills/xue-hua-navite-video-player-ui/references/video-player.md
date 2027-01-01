# VideoPlayer and VideoPlayerSlotContext

Full chrome player. Hosts visual fullscreen via `OverlayPortal` and reparents the in-tree `CorePlayer` with a `GlobalKey` in the same frame so Android PlatformViews are not disposed on enter.

## `VideoPlayerSlotContext`

Passed to every slot builder.

```dart
class VideoPlayerSlotContext {
  const VideoPlayerSlotContext({
    required this.controller,
    required this.theme,
    required this.showControls,
    required this.hideControls,
  });

  final VideoPlayerController controller;
  final VideoPlayerTheme theme;
  final VoidCallback showControls;
  final VoidCallback hideControls;
}
```

| Field | Meaning |
|-------|---------|
| `controller` | Same instance passed to `VideoPlayer`. |
| `theme` | `VideoPlayerTheme.of(context)` at build time. |
| `showControls` | Show chrome; schedules auto-hide when playing and not buffering. |
| `hideControls` | Hide chrome immediately. |

## `VideoPlayer`

```dart
class VideoPlayer extends StatefulWidget {
  const VideoPlayer({
    super.key,
    required this.controller,
    this.aspectRatio,
    this.fill = false,
    this.autoHideDelay = const Duration(seconds: 3),
    this.fadeDuration = const Duration(milliseconds: 250),
    this.initiallyVisible = true,
    this.onClose,
    this.leading,
    this.title,
    this.actions = const <Widget>[],
    this.topBarActions = const <Widget>[],
    this.showCastButton = true,
    this.showAspectRatioMenu = true,
    this.enableFullscreen = true,
    this.enableFullscreenVerticalGestures = true,
    this.verticalGestureMapping = FullscreenGestureSideMapping.leftBrightnessRightVolume,
    this.verticalGestureLeftWidthRatio = 0.3,
    this.verticalGestureRightWidthRatio = 0.3,
    this.verticalGestureHeightRatio = 0.7,
    this.showLockButton = true,
    this.lockButtonPosition = PlayerLockButtonPosition.left,
    this.theme,
    this.errorBuilder,
    this.loadingBuilder,
    this.topBarBuilder,
    this.centerControlsBuilder,
    this.bottomScrubberBuilder,
    this.castingOverlayBuilder,
    this.extraOverlayBuilder,
    this.gestureHudBuilder,
    this.lockButtonBuilder,
    this.skipSecondType = SkipSecondType.second10,
  });
}
```

### Fields

| Field | Type | Default | Behavior |
|-------|------|---------|----------|
| `controller` | `VideoPlayerController` | required | Must already be constructed; call `initialize()` before or while mounting. |
| `aspectRatio` | `double?` | `null` | When `fill` is false and not fullscreen: layout ratio. If null, uses `videoAspectRatio` but not less than `16/9`. Fullscreen / `fill: true` ignore this and expand. Also forwarded to inner `CorePlayer` (watch flag only). |
| `fill` | `bool` | `false` | Expand to parent. Overlay fullscreen body always uses fill. |
| `autoHideDelay` | `Duration` | 3 seconds | Auto-hide while playing, not buffering, and not casting. `Duration.zero` disables. |
| `fadeDuration` | `Duration` | 250 ms | Chrome `AnimatedSwitcher` duration. |
| `initiallyVisible` | `bool` | `true` | Initial chrome visibility. |
| `onClose` | `VoidCallback?` | `null` | Called by the default leading control when **not** fullscreen. If null, `Navigator.maybePop`. When fullscreen, close calls `exitFullscreen()` instead. |
| `leading` | `Widget?` | `null` | Top-bar leading; default is a close button. |
| `title` | `Widget?` | `null` | Centered top-bar title. |
| `actions` | `List<Widget>` | `[]` | Trailing widgets. Cast button, then aspect-ratio menu, are appended when enabled. |
| `topBarActions` | `List<Widget>` | `[]` | Legacy extra trailing widgets, merged **after** `actions` and **before** the cast button. |
| `showCastButton` | `bool` | `true` | Default top bar only. Icon when `controller.isCastSupported`. A custom `topBarBuilder` must draw its own button. Overlay behavior: [cast reference](../../xue-hua-navite-video-player-cast/references/cast.md). |
| `showAspectRatioMenu` | `bool` | `true` | Adds fit/fill/stretch menu (labels 适应 / 铺满 / 拉伸). |
| `enableFullscreen` | `bool` | `true` | Shows the fullscreen icon on the default bottom bar. Overlay still reacts if `isFullscreen` becomes true. |
| `enableFullscreenVerticalGestures` | `bool` | `true` | Enables fullscreen landscape vertical swipe controls for brightness and volume. |
| `verticalGestureMapping` | `FullscreenGestureSideMapping` | `leftBrightnessRightVolume` | Controls which side adjusts brightness vs. volume (`leftBrightnessRightVolume` / `leftVolumeRightBrightness`). |
| `verticalGestureLeftWidthRatio` | `double` | `0.3` | Left edge width fraction (`0.0..1.0`) for vertical swipe zone (`left + right <= 1.0`). |
| `verticalGestureRightWidthRatio` | `double` | `0.3` | Right edge width fraction (`0.0..1.0`) for vertical swipe zone (`left + right <= 1.0`). |
| `verticalGestureHeightRatio` | `double` | `0.7` | Vertically centered height fraction (`0.0..1.0`) for vertical swipe zones. |
| `showLockButton` | `bool` | `true` | Shows the screen lock/unlock button in fullscreen mode. |
| `lockButtonPosition` | `PlayerLockButtonPosition` | `left` | Places the fullscreen lock button vertically centered on the `left` or `right` edge. |
| `theme` | `VideoPlayerTheme?` | `null` | Per-instance theme override; falls back to `VideoPlayerTheme.of(context)`. |
| `errorBuilder` | `Widget Function(BuildContext, String?)?` | `null` | Forwarded to `CorePlayer`. |
| `loadingBuilder` | `Widget Function(BuildContext)?` | `null` | Forwarded to `CorePlayer`. |
| `topBarBuilder` | `Widget Function(BuildContext, VideoPlayerSlotContext)?` | `null` | Replaces default top bar. |
| `centerControlsBuilder` | same | `null` | Replaces center skip / play / skip. |
| `bottomScrubberBuilder` | same | `null` | Replaces mute, times, scrubber, speed menu, fullscreen. |
| `castingOverlayBuilder` | same | `null` | Replaces the default overlay shown while `isCasting`. |
| `extraOverlayBuilder` | same | `null` | Extra `Positioned.fill` above the cast overlay (hidden while locked). |
| `gestureHudBuilder` | `Widget Function(BuildContext, PlayerGestureHudContext)?` | `null` | Replaces default `PlayerGestureHud` center indicator during brightness/volume/seek gestures. |
| `lockButtonBuilder` | `Widget Function(BuildContext, VideoPlayerSlotContext, bool isLocked)?` | `null` | Replaces default `PlayerLockButton` in fullscreen. |
| `skipSecondType` | `SkipSecondType` | `second10` | Written to `controller.setSkipSecondType` on init and when this field changes. |

### Runtime behavior

- Copies `skipSecondType` onto the controller in `initState` / `didUpdateWidget`.
- While playing, not buffering, and not casting, schedules auto-hide. Buffering, `completed`, or `isCasting` shows chrome and does not auto-hide.
- Fullscreen: show OverlayPortal first, then suppress the inline body so the `GlobalKey` surface moves in one frame. Exit un-suppresses before hide.
- If there is no `Overlay` ancestor, OverlayPortal cannot show; platform fullscreen may still apply.
- Desktop/Web: wraps in `Focus` (`autofocus` when fullscreen). Keyboard: Space, arrows, Escape (unlocks if locked, otherwise exits fullscreen).
- Gestures: `PlayerGestureLayer` when `isFullscreen`. Horizontal drag seeks; in fullscreen landscape (`width > height`) and unlocked, vertical drag inside the `verticalGestureLeftWidthRatio` / `verticalGestureRightWidthRatio` (`0.0..1.0`, sum `<= 1.0`) × `verticalGestureHeightRatio` (`0.0..1.0`) side zones adjusts brightness/volume and shows `PlayerGestureHud` (Material/Cupertino adaptive) or `gestureHudBuilder`.
- Screen lock: while `controller.isLocked.value` is true, top/center/bottom controls and drag gestures are disabled; tapping toggles only the lock/unlock button.
- Default bottom scrubber commits `controller.seek` in `onChangeEnd` from the slider value × duration, isolates 10Hz timeline updates from glass chrome and popup menus, and ensures `elapsedSeconds + remainingSeconds == totalSeconds`. Speed menu: `0.5, 1.0, 1.25, 1.5, 2.0`.
- Every custom slot builder (`topBarBuilder`, `centerControlsBuilder`, `bottomScrubberBuilder`, `castingOverlayBuilder`, `extraOverlayBuilder`, `lockButtonBuilder`) is wrapped in its own `SignalBuilder` inside `PlayerBody`, so reading `slot.controller.position.value` or `slot.controller.progressPercent.value` directly inside the closure rebuilds only that slot automatically.

### Example — slot replacement

```dart
VideoPlayer(
  controller: controller,
  bottomScrubberBuilder: (context, slot) {
    final d = slot.controller.duration.value.inMilliseconds;
    return PlayerScrubberSlider(
      value: slot.controller.progressPercent.value,
      bufferedValue: slot.controller.bufferedPercent.value,
      onChangeEnd: d > 0
          ? (value) {
              slot.controller.seek(Duration(milliseconds: (d * value).round()));
              slot.showControls();
            }
          : null,
    );
  },
);
```
