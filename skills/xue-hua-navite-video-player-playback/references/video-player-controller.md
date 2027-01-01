# VideoPlayerController

Public facade over the (unexported) `PlaybackSession`. Import from the barrel only.

Constructor injection types `PlayerBackend`, `FullscreenCoordinator`, and `BrightnessController` are **not exported**. In apps, use the default constructor.

```dart
VideoPlayerController({
  PlayerBackend? backend,           // not exported — tests only
  FullscreenCoordinator? fullscreen, // not exported — tests only
  BrightnessController? brightness,  // not exported — tests only
  LocalCastHttpServer? localCastServer, // not exported — tests only
});
```

Call `initialize()` once before transport methods. After `dispose()`, create a new instance.

All public reactive state and computed getters return read-only `FlutterReadonlySignal<T>` (re-exported from the main barrel via `signals_flutter` 7.1.0). Never write `.value = ...` directly on controller signals; use controller methods to mutate state, and read `.value` inside `SignalBuilder`, `SignalWidget`, `SignalStatefulWidget`, or `effect`.

## Reactive signals (`FlutterReadonlySignal<T>`)

Defaults after construction (before open):

| Getter            | Type                                     | Default                   | Meaning                                                                                                         |
| ----------------- | ---------------------------------------- | ------------------------- | --------------------------------------------------------------------------------------------------------------- |
| `playState`       | `FlutterReadonlySignal<PlayState>`       | `PlayState.idle`          | High-level state.                                                                                               |
| `position`        | `FlutterReadonlySignal<Duration>`        | `Duration.zero`           | 10Hz playhead across all 6 platforms. Ignored until the session is ready.                                       |
| `duration`        | `FlutterReadonlySignal<Duration>`        | `Duration.zero`           | Media duration. Zero for live / unknown.                                                                        |
| `bufferedPosition`| `FlutterReadonlySignal<Duration>`        | `Duration.zero`           | Buffered media position (`duration` on local/complete-cache hits).                                              |
| `volume`          | `FlutterReadonlySignal<double>`          | `1.0`                     | 0.0–1.0 after `setVolume`.                                                                                      |
| `speed`           | `FlutterReadonlySignal<double>`          | `1.0`                     | Playback rate. Not clamped by the API.                                                                          |
| `isBuffering`     | `FlutterReadonlySignal<bool>`            | `false`                   | Buffering flag; can overlap other states.                                                                       |
| `errorMessage`    | `FlutterReadonlySignal<String?>`         | `null`                    | Set on `PlayState.error`.                                                                                       |
| `currentUrl`      | `FlutterReadonlySignal<String?>`         | `null`                    | **Source identity** (`url` / `file://…` / `asset://…`), not the extracted native path.                          |
| `mimeType`        | `FlutterReadonlySignal<String?>`         | `null`                    | Inferred from identity extension; unknown → `application/octet-stream`.                                         |
| `videoSize`       | `FlutterReadonlySignal<Size>`            | `Size.zero`               | Decoded video size.                                                                                             |
| `rotationDegrees` | `FlutterReadonlySignal<int>`             | `0`                       | Rotation reported by native.                                                                                    |
| `muted`           | `FlutterReadonlySignal<bool>`            | `false`                   | Mute flag.                                                                                                      |
| `isLooping`       | `FlutterReadonlySignal<bool>`            | `false`                   | Loop playback flag (`setLooping`).                                                                              |
| `skipSecondType`  | `FlutterReadonlySignal<SkipSecondType>`  | `SkipSecondType.second10` | Step used by `seekForward` / `seekBackward`.                                                                    |
| `aspectRatioMode` | `FlutterReadonlySignal<AspectRatioMode>` | `AspectRatioMode.fit`     | Native fit mode.                                                                                                |
| `isFullscreen`    | `FlutterReadonlySignal<bool>`            | `false`                   | Fullscreen flag (set before the platform host runs).                                                            |
| `isLocked`        | `FlutterReadonlySignal<bool>`            | `false`                   | Fullscreen lock flag (controls & orientation locked). Cleared on fullscreen exit/dispose.                       |
| `brightness`      | `FlutterReadonlySignal<double>`          | `1.0`                     | Screen brightness 0.0–1.0. Refreshed from native in `initialize()` when possible.                               |
| `livePhotoBundle` | `FlutterReadonlySignal<LivePhotoBundle?>`| `null`                    | Active Live Photo / Motion Photo bundle when opened via `openLivePhoto` / `playLivePhoto`.                      |
| `castState`       | `FlutterReadonlySignal<CastState>`       | `CastState.unavailable`   | Cast session state.                                                                                             |
| `castDeviceName`  | `FlutterReadonlySignal<String?>`         | `null`                    | Active cast receiver name.                                                                                      |
| `textureId`       | `FlutterReadonlySignal<int?>`            | `null` until create       | Flutter `Texture` id on Linux/Windows. PlatformView platforms return `0` from native create (not a Texture id). |

## Computed readonly signals

| Getter               | Type                                       | Formula                                                                                                                    |
| -------------------- | ------------------------------------------ | -------------------------------------------------------------------------------------------------------------------------- |
| `videoAspectRatio`   | `FlutterReadonlySignal<double>`            | If width or height `<= 0`, `16 / 9`. If `rotationDegrees % 360` is `90` or `270`, `height / width`; else `width / height`. |
| `isVideo`            | `FlutterReadonlySignal<bool>`              | `mimeType?.startsWith('video/') ?? false`.                                                                                 |
| `isAudio`            | `FlutterReadonlySignal<bool>`              | `mimeType?.startsWith('audio/') ?? false`.                                                                                 |
| `isPlaying`          | `FlutterReadonlySignal<bool>`              | `playState == PlayState.playing`.                                                                                          |
| `progressPercent`    | `FlutterReadonlySignal<double>`            | `0.0` when duration ms `<= 0`; else `(position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0)`.                 |
| `bufferedPercent`    | `FlutterReadonlySignal<double>`            | `0.0` when duration ms `<= 0`; else `(bufferedPosition.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0)`.         |
| `isLivePhoto`        | `FlutterReadonlySignal<bool>`              | `livePhotoBundle != null`.                                                                                                 |
| `livePhotoMetadata`  | `FlutterReadonlySignal<LivePhotoMetadata?>`| `livePhotoBundle?.metadata`.                                                                                               |
| `livePhotoStillImage`| `FlutterReadonlySignal<NaviteFile?>`       | `livePhotoBundle?.stillImage`.                                                                                             |
| `isCastSupported`    | `FlutterReadonlySignal<bool>`              | `castState != CastState.unavailable`.                                                                                      |
| `isCasting`          | `FlutterReadonlySignal<bool>`              | `connecting` or `connected`.                                                                                               |

## Lifecycle

### `Future<void> initialize()`

Creates the native session and listens to events **before** `create()` so events during create are not lost.

- Throws `StateError('PlaybackSession has been disposed.')` if already disposed.
- For the default channel backend: throws `StateError` if another native `PlaybackSession` is already active. Dispose that controller first.
- On `create()` failure: cancels the event subscription, releases the native-session slot, rethrows.
- After success: sends current `aspectRatioMode` to native; reads current brightness (errors ignored).

### `Future<void> dispose()`

Idempotent. Releases the process-wide native session slot synchronously at the start, exits fullscreen if active, cancels timers/subscriptions, disposes fullscreen coordinator and native backend, resets terminal signals, and disposes all `PlaybackSessionState` and `PlayerOrientationController` signals/computeds. The instance cannot be initialized again.

### `void reset()`

Cancels the ready-fallback timer, clears `_activeEventEpoch` and any pending seek-settle window (`_pendingSeekTarget` / `_pendingSeekStartedAt`), and increments `_seekGeneration`. In one `batch()`:

- `playState = idle`
- `position` / `bufferedPosition` / `duration` = zero
- `isBuffering = false`
- `errorMessage` / `currentUrl` / `mimeType` / `livePhotoBundle` = null
- `videoSize = Size.zero`
- `rotationDegrees = 0`

Does **not** change volume, speed, muted, skipSecondType, aspectRatioMode, isFullscreen, brightness, `castState`, or `castDeviceName`. Does **not** dispose the native session. `openSource` calls `reset()` at the start of each open, so a cast session survives a source change. Cast method details: [cast reference](../../xue-hua-navite-video-player-cast/references/cast.md).

## Open and play

All of these no-op if already disposed (except `initialize` / `takeSnapshot`, which throw).

| Method        | Signature                                                         | Behavior                                                  |
| ------------- | ----------------------------------------------------------------- | --------------------------------------------------------- |
| `playNetwork` | `Future<void> playNetwork(String url, {String? cacheKey, Map<String, String>? headers, bool? enableCache})` | `openSource(VideoSource.network(url, ...), autoPlay: true)` |
| `openNetwork` | `Future<void> openNetwork(String url, {String? cacheKey, Map<String, String>? headers, bool? enableCache})` | Same, `autoPlay: false`                                   |
| `playFile`    | `Future<void> playFile(String path)`                              | `openSource(VideoSource.file(path), autoPlay: true)`      |
| `openFile`    | `Future<void> openFile(String path)`                              | `autoPlay: false`                                         |
| `playAsset`   | `Future<void> playAsset(String assetPath, {AssetBundle? bundle})` | `VideoSource.asset(assetPath, bundle: bundle)`, auto-play |
| `openAsset`   | `Future<void> openAsset(String assetPath, {AssetBundle? bundle})` | Same, no auto-play                                        |
| `playSource`  | `Future<void> playSource(VideoSource source)`                     | `openSource(source, autoPlay: true)`                      |
| `openSource`  | `Future<void> openSource(VideoSource source)`                     | `autoPlay: false`                                         |

Internal open sequence (`openSource`):

1. Increment open epoch; `reset()`.
2. `currentUrl = source.identity`; `mimeType` from identity extension; `playState = loading` (batched).
3. `mediaUrl = await source.resolveToNativeUrl()`.
4. File or asset: try the internal LAN HTTP server and pass `castUrl`. Failure sets `castUrl` to null and does not fail the open. Network: stop that server. Platform use of `castUrl` is in the [cast reference](../../xue-hua-navite-video-player-cast/references/cast.md).
5. Set `_activeEventEpoch = epoch` **before** `await _backend.open(...)` so synchronous/fast `duration`, `videoSize`, and `position` events during local/cached opens mark the session ready immediately without waiting for the 3s fallback.
6. Re-apply `setVolume(muted ? 0 : volume)`, `setSpeed(speed)`, `setAspectRatioMode`.
7. If `autoPlay`, `_backend.play()`.
8. On throw: roll back `_activeEventEpoch = 0`, `errorMessage = e.toString()`, `playState = error`.
9. Stale epochs (superseded open) are ignored.

A 3-second ready fallback leaves `loading` if native never reports duration/metadata (live / audio-only).

## Transport

| Method        | Signature                              | Behavior                                                                          |
| ------------- | -------------------------------------- | --------------------------------------------------------------------------------- |
| `play`        | `Future<void> play()`                  | If `playState == completed`, seek 0 and set `position` to zero, then native play. |
| `pause`       | `Future<void> pause()`                 | Native pause.                                                                     |
| `playOrPause` | `Future<void> playOrPause()`           | If `isPlaying`, pause; else `play()`.                                             |
| `stop`        | `Future<void> stop()`                  | Native pause, then `playState = stopped` (not `completed`).                       |
| `seek`        | `Future<void> seek(Duration position)` | Native seek with `position.inMilliseconds`.                                       |

## Volume, mute, skip, speed, brightness

| Method              | Signature                                     | Behavior                                                                                                                                          |
| ------------------- | --------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| `setVolume`         | `Future<void> setVolume(double value)`        | Clamp `0.0–1.0`, send to native, write `volume`. If clamped `> 0` and muted, unmute. If clamped `== 0`, set muted.                                |
| `setMuted`          | `Future<void> setMuted(bool value)`           | Mute: remember previous volume (`> 0` ? current : `1.0`), set muted, native volume 0, `volume = 0`. Unmute: restore remembered volume (or `1.0`). |
| `toggleMuted`       | `Future<void> toggleMuted()`                  | `setMuted(!muted.value)`.                                                                                                                         |
| `setSkipSecondType` | `void setSkipSecondType(SkipSecondType type)` | Dart-only; writes the signal.                                                                                                                     |
| `seekForward`       | `Future<void> seekForward()`                  | Seek `position + skipSecondType.duration`, clamped to `[0, duration]` when duration `> 0`.                                                        |
| `seekBackward`      | `Future<void> seekBackward()`                 | Same with negative delta.                                                                                                                         |
| `setSpeed`          | `Future<void> setSpeed(double value)`         | Native + signal. **Not clamped.**                                                                                                                 |
| `setBrightness`     | `Future<void> setBrightness(double value)`    | Clamp `0.0–1.0`, native screen brightness, write signal. Web no-op.                                                                               |

## Aspect and view size

| Method               | Signature                                                                                                          | Behavior                                                                                                                                                                                 |
| -------------------- | ------------------------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `setAspectRatioMode` | `Future<void> setAspectRatioMode(AspectRatioMode mode)`                                                            | Write signal, send native `mode.wireName` (`fit` / `fill` / `stretch`).                                                                                                                  |
| `setVideoViewSize`   | `Future<void> setVideoViewSize({required double width, required double height, required double devicePixelRatio})` | Returns immediately if width or height `<= 0`. Needed for libmpv panscan vs Flutter view. No-op on PlatformView platforms that size themselves. `CorePlayer` Texture already calls this. |

## Fullscreen & Screen Lock

| Method             | Signature                                                                       | Behavior                                                                                                                                                                     |
| ------------------ | ------------------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `enterFullscreen`  | `Future<void> enterFullscreen()`                                                | No-op if disposed or already fullscreen. Clears `isLocked`, sets `isFullscreen = true` first (so Overlay can reparent), refreshes brightness, then enters platform host.    |
| `exitFullscreen`   | `Future<void> exitFullscreen()`                                                 | No-op if disposed or not fullscreen. Clears `isLocked` and `isFullscreen`, restores host.                                                                                    |
| `toggleFullscreen` | `Future<void> toggleFullscreen()`                                               | Exit if fullscreen, else enter.                                                                                                                                              |
| `setLocked`        | `Future<void> setLocked(bool locked, {DeviceOrientation? lockedOrientation})`   | No-op if not fullscreen. Locks to a single `DeviceOrientation` via `SystemChrome`, or unlocks to restore gravity-driven bidirectional landscape/portrait rotation.           |
| `lock`             | `Future<void> lock({DeviceOrientation? lockedOrientation})`                     | Shorthand for `setLocked(true, lockedOrientation: lockedOrientation)`.                                                                                                       |
| `unlock`           | `Future<void> unlock()`                                                         | Shorthand for `setLocked(false)`.                                                                                                                                            |
| `toggleLocked`     | `Future<void> toggleLocked({DeviceOrientation? lockedOrientation})`             | Toggles `isLocked` while in fullscreen.                                                                                                                                      |

Platform host: mobile orientation + immersive UI; desktop window fullscreen; web browser Fullscreen API on the Flutter document (not the `<video>` element). OS/browser leaving fullscreen syncs `isFullscreen` without a second `exit()`.

Visual edge-to-edge Overlay chrome requires a mounted `VideoPlayer` under an `Overlay` ancestor.

## Snapshot

```dart
Future<NaviteFile> takeSnapshot({String? savePath});
```

- Throws `StateError('PlaybackSession has been disposed.')` if disposed.
- Throws `StateError('No media is currently loaded.')` if `currentUrl` is null.
- Returns a PNG `NaviteFile` (barrel exports `NaviteFile`). `savePath` is optional and used on native only.
- `uri` is the cross-platform id. Local file path: `NaviteFile.path`. Also exposes `name`, `mimeType`, `readAsBytes()`, `length()`, and `saveTo(targetPath)`.
- iOS/macOS: `AVAssetImageGenerator` at current time. Other platforms: native snapshot paths.

## Watch state

```dart
SignalBuilder(
  builder: (context) {
    final state = controller.playState.value;
    final pos = controller.position.value;
    return Text('${state.name} ${pos.inSeconds}s');
  },
);
```
