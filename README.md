# xue_hua_navite_video_player

[中文文档](README_ZH.md)

A cross-platform Flutter audio/video player plugin. Dart exposes a unified controller and optional UI; each platform decodes and renders with a native engine (ExoPlayer / AVPlayer / libmpv / HTML5).

|            |                                                                                                             |
| ---------- | ----------------------------------------------------------------------------------------------------------- |
| Repository | [GitHub](https://github.com/Matkurban/xue_hua_navite_video_player)                                          |
| Homepage   | [jsontodart.cn](https://jsontodart.cn)                                                                      |
| Web demo   | [matkurban.github.io/xue_hua_navite_video_player](https://matkurban.github.io/xue_hua_navite_video_player/) |
| License    | Apache 2.0                                                                                                  |

---

## Table of contents

- [xue_hua_navite_video_player](#xue_hua_navite_video_player)
  - [Table of contents](#table-of-contents)
  - [Features](#features)
  - [Platform engines \& rendering](#platform-engines--rendering)
  - [Architecture](#architecture)
  - [Installation](#installation)
  - [Package skills](#package-skills)
  - [Platform setup](#platform-setup)
    - [Android](#android)
    - [iOS](#ios)
    - [macOS](#macos)
    - [Linux](#linux)
    - [Windows](#windows)
    - [Web](#web)
  - [Quick start](#quick-start)
  - [Important: single active session](#important-single-active-session)
  - [VideoSource](#videosource)
  - [Media caching (multi-threaded segmented caching \& instant offline replay)](#media-caching-multi-threaded-segmented-caching--instant-offline-replay)
  - [VideoPlayerController](#videoplayercontroller)
    - [Lifecycle](#lifecycle)
    - [Open \& play](#open--play)
    - [Volume, mute, speed, brightness](#volume-mute-speed-brightness)
    - [Skip step \& aspect mode](#skip-step--aspect-mode)
    - [Fullscreen](#fullscreen)
    - [Snapshot](#snapshot)
    - [Reactive signals](#reactive-signals)
  - [Casting](#casting)
  - [PlayState](#playstate)
  - [Widgets](#widgets)
    - [`CorePlayer` — surface only](#coreplayer--surface-only)
    - [`VideoPlayer` — full chrome](#videoplayer--full-chrome)
  - [VideoPlayerTheme](#videoplayertheme)
  - [Fullscreen contract](#fullscreen-contract)
  - [Gestures \& keyboard](#gestures--keyboard)
    - [Fullscreen gestures (all platforms except Web)](#fullscreen-gestures-all-platforms-except-web)
    - [Desktop / Web (focused — fullscreen or inline)](#desktop--web-focused--fullscreen-or-inline)
  - [Snapshots \& media probe](#snapshots--media-probe)
    - [Current-frame snapshot](#current-frame-snapshot)
    - [Cover candidates (no playback session)](#cover-candidates-no-playback-session)
    - [Duration probe (no playback session)](#duration-probe-no-playback-session)
  - [Custom UI with Signals](#custom-ui-with-signals)
  - [Example](#example)
  - [FAQ](#faq)
  - [License](#license)

---

## Features

- **6 platforms** — Android, iOS, macOS, Linux, Windows, Web
- **Native rendering** — PlatformView on Android / iOS / macOS; Texture (libmpv) on Linux / Windows; HTML5 `<video>` on Web
- **Sources** — network URL, local file, Flutter asset (native platforms extract assets to a temp file; Web / WASM uses the Flutter-hosted `assets/` URL)
- **Multi-threaded segmented media caching (Schema v2)** — enabled by default across all 6 platforms (Android `ChunkedMediaDataSource` + Media3 `SimpleCache` for HLS/DASH, iOS/macOS streaming `AVAssetResourceLoaderDelegate`, Windows/Linux loopback `206` Range proxy, Web segmented `Blob` LRU) with 3-thread concurrent chunk downloads, seek preemption, intra-chunk resume, `ETag`/`Last-Modified` validation, TTL expiration, reference-counted pinning, and throttled `precacheProgressStream`
- **Controls** — play / pause / seek / volume / mute / speed / brightness / aspect mode / snapshot / dual-layer buffered scrubber (`bufferedPercent`)
- **Casting** — platform route picker from `VideoPlayer` or `showCastPicker()` / `stopCasting()`. Android is Google Cast; iOS, macOS, and Safari are AirPlay
- **Built-in UI** — drop-in `VideoPlayer` and bare `CorePlayer`
- **Theming** — `VideoPlayerTheme` via `ThemeData.extensions`
- **Fullscreen** — mobile orientation / immersive UI, desktop window fullscreen, and the browser Fullscreen API; visual Overlay chrome requires a mounted `VideoPlayer`
- **Utilities** — duration probing and cover-frame extraction without starting playback
- **Reactive state** — playback state exposed with [`signals_flutter`](https://pub.dev/packages/signals_flutter)

---

## Platform engines & rendering

| Platform | Native engine      | Surface                                    |
| -------- | ------------------ | ------------------------------------------ |
| Android  | ExoPlayer (Media3) | `AndroidView` PlatformView (`TextureView`) |
| iOS      | AVPlayer           | `UiKitView` PlatformView                   |
| macOS    | AVPlayer           | `AppKitView` PlatformView                  |
| Linux    | libmpv (software)  | Flutter `Texture`                          |
| Windows  | libmpv (software)  | Flutter `Texture`                          |
| Web      | HTML5 `<video>`    | `HtmlElementView`                          |

`AspectRatioMode` (`fit` / `fill` / `stretch`) maps to each platform’s native fit property (videoGravity, resizeMode, object-fit, mpv keepaspect/panscan, etc.).

---

## Architecture

```text
┌─────────────────────────────────────────────────────────┐
│  App UI                                                  │
│  VideoPlayer / CorePlayer / custom widgets               │
└───────────────────────────┬─────────────────────────────┘
                            │
┌───────────────────────────▼─────────────────────────────┐
│  VideoPlayerController (public facade)                   │
│  └── PlaybackSession (state machine + Signals)           │
│       └── PlayerBackend / ChannelPlayerBackend           │
└───────────────────────────┬─────────────────────────────┘
                            │ Pigeon (FFI / JNI / Channel)
┌───────────────────────────▼─────────────────────────────┐
│  Native: ExoPlayer / AVPlayer / libmpv / HTML5           │
└─────────────────────────────────────────────────────────┘

XueHuaNaviteVideoPlayer.instance
  └── MediaProbe (duration / covers; does not own the play session)
```

| Term                      | Meaning                                                                            |
| ------------------------- | ---------------------------------------------------------------------------------- |
| **VideoSource**           | Sealed source model (network / file / asset) resolved to a native URL              |
| **PlayState**             | High-level playback state owned by `PlaybackSession`                               |
| **PlayerBackend**         | Session transport: create / open / play / pause / seek / volume / speed / snapshot |
| **PlaybackSession**       | Owns open → ready → playing / paused / stopped / completed / error                 |
| **VideoPlayerController** | Stable public API for apps and UI                                                  |
| **MediaProbe**            | Probe APIs that do not create a live play session                                  |

See [CONTEXT.md](CONTEXT.md) for domain notes.

---

## Installation

```yaml
dependencies:
  xue_hua_navite_video_player: ^3.2.0
```

```bash
flutter pub get
```

```dart
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';
```

Public exports include: `VideoSource`, `VideoCacheConfig`, `VideoCacheState`, `VideoCacheStatus`, `VideoCacheProgress`, `VideoPlayerController`, `PlayerOrientationController`, `VideoPlayer`, `CorePlayer`, `LivePhotoPlayer`, `LivePhotoSource`, `VideoPlayerTheme`, `PlayState`, `CastState`, `AspectRatioMode`, `SkipSecondType`, `FullscreenGestureSideMapping`, `PlayerLockButtonPosition`, `PlayerHudKind`, `PlayerGestureHudContext`, `PlayerGestureHud`, `PlayerLockButton`, `VideoCoverFrame`, `NaviteFile`, `XueHuaNaviteVideoPlayer`, `PlayerScrubberSlider`, `VideoPlayerSlotContext`, and core `signals_flutter` 7.1.0 primitives (`FlutterReadonlySignal`, `FlutterSignal`, `FlutterComputed`, `SignalBuilder`, `SignalWidget`, `SignalStatefulWidget`, `signal`, `computed`, `effect`, `batch`, `untracked`, etc.) re-exported via `show` without polluting global primitive extensions.

---

## Package skills

This package ships [Agent Skills](https://dart.dev/tools/pub/package-skills) that teach AI coding assistants the real public APIs (signatures, defaults, and pitfalls). After adding the dependency, install them in your app:

```bash
dart run skills@ get
# or install everything without prompts
dart run skills@ get --all
```

Skills:

- `xue-hua-navite-video-player-setup` — install, platforms, initialize, single session
- `xue-hua-navite-video-player-playback` — `VideoSource`, `VideoPlayerController`, probe APIs
- `xue-hua-navite-video-player-ui` — `VideoPlayer`, `CorePlayer`, theme, scrubber
- `xue-hua-navite-video-player-cast` — `showCastPicker`, `stopCasting`, `CastState`, cast button and overlay

---

## Platform setup

Minimum OS versions: Android API 24, iOS 13, macOS 10.15, Windows 10. Linux and Web have no extra OS floor.

### Android

Ensure network permission for remote media:

```xml
<uses-permission android:name="android.permission.INTERNET"/>
```

Google Cast needs Play services. Keep `MainActivity` as `FlutterActivity`. The plugin manifest already merges the Cast options provider and `MediaTransferReceiver`. See [Casting](#casting).

### iOS

HTTPS playback usually needs no extra setup. For cleartext HTTP, configure App Transport Security in `Info.plist` as needed (avoid wide-open ATS in production). Local files must be readable inside the sandbox.

### macOS

Add to `macos/Runner/DebugProfile.entitlements` and `Release.entitlements`:

```xml
<key>com.apple.security.network.client</key>
<true/>
```

File access outside the sandbox may require additional entitlements.

### Linux

Install libmpv development packages:

```bash
# Debian / Ubuntu
sudo apt install libmpv-dev

# Fedora
sudo dnf install mpv-libs-devel

# Arch
sudo pacman -S mpv
```

### Windows

Playback uses libmpv software rendering. The first Windows build downloads a prebuilt libmpv SDK from [shinchiro/mpv-winbuild-cmake](https://github.com/shinchiro/mpv-winbuild-cmake/releases) (`mpv-dev-x86_64` or `mpv-dev-aarch64`, matching `FLUTTER_TARGET_PLATFORM`) into `windows/mpv-dev-<arch>/`.

If that download fails, get the matching `mpv-dev-*.7z` manually, extract it, and point CMake at the folder that contains `include/mpv/`: set the `MPV_DIR` environment variable or pass `-DMPV_DIR=<path>`. You can also override the archive with `-DMPV_DOWNLOAD_URL=` and `-DMPV_DOWNLOAD_SHA256=`. If playback fails after a successful build, check missing mpv native dependencies first.

### Web

Uses HTML5 `<video>`:

- Cross-origin media needs correct CORS headers (playback and/or snapshots may fail otherwise)
- Browsers may block unmuted autoplay until a user gesture

---

## Quick start

```dart
import 'package:flutter/material.dart';
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await XueHuaNaviteVideoPlayer.instance.initialize();
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  late final VideoPlayerController _controller = VideoPlayerController();

  @override
  void initState() {
    super.initState();
    _boot();
  }

  Future<void> _boot() async {
    await _controller.initialize();
    await _controller.playNetwork('https://example.com/video.mp4');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      theme: ThemeData(
        extensions: const [
          VideoPlayerTheme(
            foregroundColor: Colors.white,
            backgroundColor: Colors.black,
          ),
        ],
      ),
      home: Scaffold(
        backgroundColor: Colors.black,
        body: VideoPlayer(
          controller: _controller,
          fill: true,
          onClose: () {},
        ),
      ),
    );
  }
}
```

`XueHuaNaviteVideoPlayer.instance.initialize()` is an idempotent binding helper (`isInitialized` becomes true). It does **not** create the native player. The native session is created by `VideoPlayerController.initialize()`. `XueHuaNaviteVideoPlayer.dispose()` only clears that binding flag; always `dispose()` the controller to release the player.

---

## Important: single active session

The plugin hosts **one** native player behind a process-wide native bridge.

- Do not treat multiple `VideoPlayerController` instances as independent parallel players
- A later `open` / `play*` takes over the same native session
- Dispose the controller when leaving a page, then create + `initialize()` on the next page

Multi-instance concurrent players (e.g. PiP + list preview) are **not** supported.

---

## VideoSource

Sealed source types:

| Type                 | Factory                                                       | Notes                                                                    |
| -------------------- | ------------------------------------------------------------- | ------------------------------------------------------------------------ |
| `NetworkVideoSource` | `VideoSource.network(url, {cacheKey, headers, enableCache})`  | HTTP(S); cached on disk by default; supports custom `cacheKey` & headers |
| `FileVideoSource`    | `VideoSource.file(path)`                                      | Absolute path or `file://` URI                                           |
| `AssetVideoSource`   | `VideoSource.asset(path, {bundle})`                           | Flutter asset; native extracts to temp; Web uses `assets/` URL           |

```dart
final network = VideoSource.network(
  'https://cdn.example.com/a.mp4?token=123',
  cacheKey: 'video-a', // reuse cached file even when signed query tokens rotate
  headers: const {'Authorization': 'Bearer xxx'},
);
final file = VideoSource.file('/absolute/path/to/movie.mp4');
final asset = VideoSource.asset('assets/videos/intro.mp4');

final nativeUrl = await network.resolveToNativeUrl();
```

Declare assets in your app `pubspec.yaml`:

```yaml
flutter:
  assets:
    - assets/videos/intro.mp4
```

---

## Media caching (multi-threaded segmented caching & instant offline replay)

On-disk multi-threaded segmented media caching is **enabled by default** (`maxCacheBytes = 512 MiB`, `maxSingleFileBytes = 256 MiB`, `concurrentDownloadThreads = 3`, `segmentSizeBytes = 2 MiB`, `minSegmentedFileSizeBytes = 4 MiB`, `prefetchAheadSegments = 3`). Existing `playNetwork(url)` calls automatically download segments concurrently with playback-cursor priority, seek preemption, intra-chunk breakpoint resume, and atomic promotion for zero-network instant replay.

| Platform | Caching engine (Schema v2) |
| -------- | -------------------------- |
| Android | Multi-threaded `ChunkedMediaDataSource` + `SegmentedDownloadScheduler` (`file://` fast path when complete; Media3 `SimpleCache` fallback for HLS/DASH) |
| iOS / macOS | `file://` fast path when complete; streaming `URLSessionDataDelegate` multi-threaded `AVAssetResourceLoaderDelegate` segmented engine |
| Windows / Linux | `file://` fast path when complete; `127.0.0.1` HTTP `206` Range proxy + multi-threaded `SegmentedDownloadScheduler` |
| Web | Bounded-memory Range/segmented `Blob` LRU (`URL.createObjectURL`) when CORS allows, seamlessly falling back to `<video>` otherwise |

- **Integrity & TTL**: Optional `ETag` / `Last-Modified` / `Content-Length` integrity checks on resume (`validateContentIntegrity: true`) and TTL expiration (`maxCacheAge`, `clearExpiredCache()`).
- **Reference-counted pinning**: Active playback and `MediaProbe` calls use reference-counted `pin` / `unpin` so active entries are never evicted prematurely.
- **Wireless Cast isolation**: Chromecast, AirPlay, and Windows Cast always receive the original remote `https://` URL even when local playback reads from `file://` or `127.0.0.1`.
- **Live Photo reuse**: `LivePhotoSource.network` single-file Motion Photos and paired video tracks share the same cache governance (`cacheKey`, `headers`, `enableCache`).

```dart
// 1. Optional global configuration at startup or runtime
await XueHuaNaviteVideoPlayer.instance.initialize(
  cacheConfig: VideoCacheConfig(
    enabled: true,
    maxCacheBytes: 1024 * 1024 * 1024, // 1 GiB
    maxSingleFileBytes: 512 * 1024 * 1024, // 512 MiB
    enableSegmentedDownload: true,
    concurrentDownloadThreads: 3,
    segmentSizeBytes: 2 * 1024 * 1024, // 2 MiB
    prefetchAheadSegments: 3,
    maxCacheAge: const Duration(days: 7),
    cacheKeyBuilder: (uri) => uri.replace(query: '').toString(),
  ),
);

// 2. Feed preloading with real-time progress stream / per-call callback
final nextSource = VideoSource.network('https://example.com/feed_2.mp4');
final sub = XueHuaNaviteVideoPlayer.instance.precacheProgressStream.listen((p) {
  debugPrint('${p.cacheKey}: ${p.state} ${p.progress} (${p.bytesPerSecond} B/s)');
});
await XueHuaNaviteVideoPlayer.instance.precache(
  nextSource,
  preloadBytes: 4 * 1024 * 1024,
  onProgress: (p) => debugPrint('Active threads: ${p.activeThreads}'),
);
await XueHuaNaviteVideoPlayer.instance.cancelPrecache(nextSource);
await XueHuaNaviteVideoPlayer.instance.cancelAllPrecaches();
await sub.cancel();

// 3. Query status & manage cache
final VideoCacheStatus status = await XueHuaNaviteVideoPlayer.instance.getCacheStatus(nextSource);
final bool hit = await XueHuaNaviteVideoPlayer.instance.isCached(nextSource);
final int totalBytes = await XueHuaNaviteVideoPlayer.instance.getCacheSize();
final int freedBytes = await XueHuaNaviteVideoPlayer.instance.clearExpiredCache();
await XueHuaNaviteVideoPlayer.instance.removeCache(nextSource);
await XueHuaNaviteVideoPlayer.instance.clearCache();
```

---

## VideoPlayerController

### Lifecycle

```dart
final controller = VideoPlayerController();
await controller.initialize(); // create native session + subscribe events
// ... control playback ...
await controller.dispose();    // release native resources; instance unusable after
controller.reset();            // reset Dart-side state without disposing the session
```

Optional constructor deps (mainly for tests; `PlayerBackend` / `FullscreenCoordinator` / `BrightnessController` are **not** barrel-exported — leave them null in apps):

```dart
VideoPlayerController({
  PlayerBackend? backend,
  FullscreenCoordinator? fullscreen,
  BrightnessController? brightness,
});
```

### Open & play

| API                                                   | Behavior                                                                                       |
| ----------------------------------------------------- | ---------------------------------------------------------------------------------------------- |
| `playNetwork(url, {cacheKey, headers, enableCache})`  | Open network source and start (cached by default)                                              |
| `openNetwork(url, {cacheKey, headers, enableCache})`  | Open only; call `play()` later                                                                 |
| `playFile` / `openFile`                               | Local file                                                                                     |
| `playAsset` / `openAsset`        | Flutter asset                                                                                  |
| `playSource` / `openSource`      | Generic entry                                                                                  |
| `play` / `pause` / `playOrPause` | Transport                                                                                      |
| `stop`                           | Explicit stop (vs natural completion)                                                          |
| `seek`                           | Absolute seek                                                                                  |
| `seekForward` / `seekBackward`   | Step by `skipSecondType`                                                                       |
| `setVideoViewSize`               | Report Flutter view size to libmpv (Linux / Windows). `CorePlayer` Texture already calls this. |

```dart
await controller.openNetwork('https://example.com/video.mp4');
await controller.play();

await controller.playSource(VideoSource.file('/tmp/a.mp4'));
```

### Volume, mute, speed, brightness

```dart
await controller.setVolume(0.8);      // 0.0 – 1.0
await controller.setMuted(true);
await controller.toggleMuted();
await controller.setSpeed(1.5);       // built-in menu: 0.5 / 1.0 / 1.25 / 1.5 / 2.0
await controller.setBrightness(0.6);  // 0.0 – 1.0 (screen brightness)
```

### Skip step & aspect mode

```dart
controller.setSkipSecondType(SkipSecondType.second15);
// second5 / second10 / second15 / second30 / second45 / second60

await controller.setAspectRatioMode(AspectRatioMode.fill);
// fit | fill | stretch
```

### Fullscreen & screen lock

```dart
await controller.enterFullscreen();
await controller.exitFullscreen();
await controller.toggleFullscreen();

// Lock current orientation & controls in fullscreen, or unlock to restore
// gravity-driven bidirectional landscape rotation (via Flutter SystemChrome).
await controller.lock();
await controller.unlock();
await controller.toggleLocked();
```

See [Fullscreen contract](#fullscreen-contract).

### Snapshot

```dart
final NaviteFile png = await controller.takeSnapshot();
final NaviteFile saved = await controller.takeSnapshot(savePath: '/tmp/frame.png');
```

### Reactive signals (`FlutterReadonlySignal<T>`)

All public reactive getters on `VideoPlayerController` and `PlayerOrientationController` return read-only `FlutterReadonlySignal<T>` instances (100ms / 10Hz native progress clock across all 6 platforms) to enforce strict unidirectional data flow, and are automatically disposed in `controller.dispose()`.

| Readonly signal         | Value type        | Meaning                                                    |
| ----------------------- | ----------------- | ---------------------------------------------------------- |
| `playState`             | `PlayState`       | Playback state                                             |
| `position` / `duration` | `Duration`        | 10Hz playhead / total duration                             |
| `bufferedPosition`      | `Duration`        | Buffered media position (equals `duration` on hit)         |
| `volume` / `speed`      | `double`          | Volume / rate                                              |
| `isBuffering`           | `bool`            | Buffering                                                  |
| `errorMessage`          | `String?`         | Error text                                                 |
| `currentUrl`            | `String?`         | Source identity (`url` / `file://…` / `asset://…`)         |
| `mimeType`              | `String?`         | MIME type                                                  |
| `videoSize`             | `Size`            | Video size                                                 |
| `rotationDegrees`       | `int`             | Rotation                                                   |
| `videoAspectRatio`      | `double`          | Ratio after rotation                                       |
| `isVideo` / `isAudio`   | `bool`            | From mime                                                  |
| `isPlaying`             | `bool`            | Playing                                                    |
| `progressPercent`       | `double`          | Clamped `0.0 – 1.0` played ratio (`0.0` when duration `0`) |
| `bufferedPercent`       | `double`          | Clamped `0.0 – 1.0` buffered ratio                         |
| `muted` / `isLooping`   | `bool`            | Muted / loop playback                                      |
| `skipSecondType`        | `SkipSecondType`  | Skip step                                                  |
| `aspectRatioMode`       | `AspectRatioMode` | Fit mode                                                   |
| `isFullscreen`          | `bool`            | Fullscreen                                                 |
| `isLocked`              | `bool`            | Fullscreen controls & orientation locked                   |
| `brightness`            | `double`          | Screen brightness                                          |
| `textureId`             | `int?`            | Texture id (desktop)                                       |
| `livePhotoBundle`       | `LivePhotoBundle?`| Active Live Photo bundle (`isLivePhoto`, `livePhotoStillImage`, `livePhotoMetadata`) |
| `castState`             | `CastState`       | Cast session. Starts at `unavailable`                      |
| `castDeviceName`        | `String?`         | Remote device name while connecting or connected           |
| `isCastSupported`       | `bool`            | `castState != unavailable`                                 |
| `isCasting`             | `bool`            | `connecting` or `connected`                                |

```dart
SignalBuilder(
  builder: (context) {
    final state = controller.playState.value;
    final pos = controller.position.value;
    return Text('${state.name}  ${pos.inSeconds}s');
  },
);
```

---

## Casting

`VideoPlayer` shows a cast button on the default top bar when `isCastSupported` is true. `showCastButton` defaults to true. A custom `topBarBuilder` replaces that bar and must call `showCastPicker()` itself. A tap on the default button calls `showCastPicker()`. While `isCasting` is true, chrome stays up, the picture is covered, and the default overlay offers **切换设备** and **退出投屏**. Replace that overlay with `castingOverlayBuilder`. `CorePlayer` has no cast chrome.

```dart
await controller.showCastPicker();
await controller.stopCasting();

VideoPlayer(
  controller: controller,
  showCastButton: true,
);
```

`play` / `pause` / `seek` / `setVolume` / `setSpeed` keep the same API while a session is up. `reset()` keeps `castState` so the next open can stay on the same receiver. `dispose()` sets `unavailable` and stops the local HTTP server. `showCastPicker()` completes without throwing when a picker cannot be shown.

| Platform | What opens | What can receive |
| -------- | ---------- | ---------------- |
| Android | Google Cast dialog. Play services required. Host stays `FlutterActivity`. | Chromecast and other Cast devices on the same LAN. AirPlay-only TVs are not listed. |
| iOS, macOS | System AirPlay picker | AirPlay. Playback is the `AVPlayer` item. |
| Windows | Windows Casting device picker | Video-capable casting devices. |
| Linux | `gnome-network-displays` when that program is installed; otherwise a notice dialog | Does not send the open item to a DLNA renderer. |
| Web | Remote Playback `prompt()`, or Safari's AirPlay picker | Whatever that browser can discover. No local HTTP cast server. |

A file or asset open starts an in-process HTTP range server. Android and Windows give that LAN URL to the receiver. Network URLs are cast as-is and the server is stopped. If the server cannot start, local playback still continues. iOS and macOS do not switch AirPlay over to that URL.

Devices without Play services, and browsers with neither Remote Playback nor the WebKit picker, stay on `CastState.unavailable`. The button stays hidden (`isCastSupported` is false).

---

## PlayState

```dart
enum PlayState { idle, loading, playing, paused, stopped, completed, error }
```

| State       | Meaning                                    |
| ----------- | ------------------------------------------ |
| `idle`      | Initial / after reset                      |
| `loading`   | Opening / preparing                        |
| `playing`   | Playing                                    |
| `paused`    | Paused                                     |
| `stopped`   | Explicit `stop()`                          |
| `completed` | Natural end-of-stream (UI may show replay) |
| `error`     | Failure; see `errorMessage`                |

`isBuffering` can overlap other states (e.g. playing + buffering).

---

## Widgets

### `CorePlayer` — surface only

Renders the native frame plus loading / buffering / error. Use for fully custom chrome. The widget **fills its parent**; `aspectRatio` is not a layout constraint (when null, the surface rebuilds on size/rotation). Wrap it yourself (`AspectRatio`, `Expanded`, …).

```dart
CorePlayer(
  controller: controller,
  backgroundColor: Colors.black,
  loadingBuilder: (context) => const CircularProgressIndicator(),
  errorBuilder: (context, message) => Text(message ?? 'Error'),
);
```

> With `CorePlayer` only, `enterFullscreen()` still changes orientation / window / browser fullscreen, but **does not** host a visual edge-to-edge Overlay.

### `VideoPlayer` — full chrome

Top bar, center transport, bottom scrubber. Tap toggles chrome; auto-hides after ~3s while playing.

```dart
VideoPlayer(
  controller: controller,
  fill: true,
  aspectRatio: null,
  autoHideDelay: const Duration(seconds: 3),
  fadeDuration: const Duration(milliseconds: 250),
  initiallyVisible: true,
  onClose: () => Navigator.pop(context),
  leading: null,
  title: const Text('Title'),
  actions: const [],
  topBarActions: const [], // merged after actions (legacy)
  showCastButton: true,
  showAspectRatioMenu: true,
  enableFullscreen: true,
  enableFullscreenVerticalGestures: true,
  verticalGestureMapping: FullscreenGestureSideMapping.leftBrightnessRightVolume,
  verticalGestureLeftWidthRatio: 0.3,
  verticalGestureRightWidthRatio: 0.3,
  verticalGestureHeightRatio: 0.7,
  showLockButton: true,
  lockButtonPosition: PlayerLockButtonPosition.left,
  skipSecondType: SkipSecondType.second10,
  // Custom builders:
  // topBarBuilder / centerControlsBuilder / bottomScrubberBuilder /
  // castingOverlayBuilder / extraOverlayBuilder / gestureHudBuilder /
  // lockButtonBuilder / errorBuilder / loadingBuilder
);
```

Slot builders receive `VideoPlayerSlotContext` and are automatically wrapped in isolated leaf `SignalBuilder` scopes by `VideoPlayer`, so reading `slot.controller.position.value` or `slot.controller.progressPercent.value` directly inside `topBarBuilder`, `centerControlsBuilder`, `bottomScrubberBuilder`, `castingOverlayBuilder`, `extraOverlayBuilder`, or `lockButtonBuilder` rebuilds only that slot automatically:

```dart
class VideoPlayerSlotContext {
  final VideoPlayerController controller;
  final VideoPlayerTheme theme;
  final VoidCallback showControls;
  final VoidCallback hideControls;
}
```

**Visual fullscreen:** `VideoPlayer` reparents the surface into a root `Overlay` via `OverlayPortal`. Prefer `controller.toggleFullscreen()` while this widget is mounted under an `Overlay` ancestor (`MaterialApp` provides one).

---

## VideoPlayerTheme

Register on `ThemeData.extensions`. Defaults apply when omitted.

```dart
MaterialApp(
  theme: ThemeData(
    extensions: const [
      VideoPlayerTheme(
        foregroundColor: Colors.white,
        backgroundColor: Colors.black,
        chromeIconSize: 22,
        scrubberActiveColor: Colors.white,
        menuBackgroundColor: Color(0xF01A1A1A),
      ),
    ],
  ),
);
```

| Group       | Examples                                                                        |
| ----------- | ------------------------------------------------------------------------------- |
| Base        | `foregroundColor`, `backgroundColor`                                            |
| Center      | `centerControlsSpacing`, `centerPlayButtonIconSize`, `centerSkipButtonIconSize` |
| Bars        | `chromeIconSize`, `topBarPadding`, `bottomBarPadding`, `timeTextStyle`          |
| Scrubber    | active / buffered / inactive / thumb colors and sizes                           |
| Menu        | `menuBackgroundColor`, `menuBorderRadius`, `menuItemTextStyle`                  |
| Gesture HUD | `hudBackgroundColor`, `hudPadding`, `hudTextStyle`                              |

```dart
final theme = VideoPlayerTheme.of(context);
```

---

## Fullscreen contract

```dart
await controller.enterFullscreen(); // isFullscreen + platform fullscreen host
await controller.exitFullscreen();
```

| Call site                                | Effect                                                  |
| ---------------------------------------- | ------------------------------------------------------- |
| Mounted `VideoPlayer` under an `Overlay` | Platform fullscreen **and** edge-to-edge Overlay chrome |
| Controller / `CorePlayer` only           | Platform fullscreen only — no visual Overlay host       |

Platform host:

- **Mobile** — preferred orientation from `videoAspectRatio`, plus immersive system UI
- **Desktop** — OS window fullscreen (Windows borderless, macOS native fullscreen, Linux `gtk_window_fullscreen`)
- **Web** — browser Fullscreen API on the Flutter document (not the `<video>` element)

Gestures and the fullscreen lock button are active while fullscreen **and** a `VideoPlayer` is mounted. Keyboard shortcuts (desktop / web) work in fullscreen or inline when the player is focused. `Esc` unlocks when locked, or exits fullscreen.

---

## Gestures, screen lock & keyboard

### Fullscreen gestures & real-time HUD

Active while fullscreen, unlocked, **and** a `VideoPlayer` is mounted (brightness swipe is skipped on Web where OS screen brightness is unavailable).

| Gesture         | Zone (default)                                           | Action                                                            |
| --------------- | -------------------------------------------------------- | ----------------------------------------------------------------- |
| Horizontal drag | Anywhere (past 48px)                                     | Seek (scaled by `skipSecondType`)                                 |
| Vertical drag   | Landscape only: left 30% width × centered 70% height     | Brightness by default (swap via `verticalGestureMapping`)         |
| Vertical drag   | Landscape only: right 30% width × centered 70% height    | Volume by default (swap via `verticalGestureMapping`)             |
| Tap             | Anywhere                                                 | Toggle chrome (when locked, toggles only the unlock button)       |

- **Configurable side mapping & hot-zone**: set `verticalGestureMapping` (`FullscreenGestureSideMapping.leftBrightnessRightVolume` or `leftVolumeRightBrightness`), `verticalGestureLeftWidthRatio` (`0.0..1.0`, default `0.3`), `verticalGestureRightWidthRatio` (`0.0..1.0`, default `0.3`, with `left + right <= 1.0`), and `verticalGestureHeightRatio` (`0.0..1.0`, default `0.7`).
- **Theme-adaptive & custom HUD**: the default `PlayerGestureHud` shows a real-time progress bar and percentage styled for both Material (`LinearProgressIndicator`) and Cupertino (frosted glass capsule). Provide `gestureHudBuilder: (context, hud) => ...` to completely replace it.
- **Screen lock & bidirectional landscape**: tapping the lock button (left or right edge via `lockButtonPosition`, customizable via `lockButtonBuilder`) locks controls and fixes the current orientation with `SystemChrome.setPreferredOrientations`; unlocking restores gravity-driven bidirectional landscape (`landscapeLeft` / `landscapeRight`).

### Desktop / Web (focused — fullscreen or inline)

| Key       | Action                          |
| --------- | ------------------------------- |
| `Space`   | Play / pause                    |
| `←` / `→` | Seek backward / forward         |
| `↑` / `↓` | Volume ±0.05                    |
| `Esc`     | Unlock (if locked) / Exit fullscreen |

---

## Snapshots & media probe

### Current-frame snapshot

```dart
final NaviteFile png = await controller.takeSnapshot();
```

- **iOS / macOS:** `AVAssetImageGenerator` at the current time (PlatformView display; no Texture frame buffer required)
- **Other platforms:** native snapshot paths
- Returns a PNG `NaviteFile` (built-in cross-platform file representation; no `cross_file` dependency required)
- Cross-platform id is `uri` (`file://` on native, a `data:` or `blob:` URL on web). The local file path is `path`. Also exposes `name`, `mimeType`, `readAsBytes()`, `length()`, and `saveTo(targetPath)`.

### Cover candidates (no playback session)

```dart
final frames = await XueHuaNaviteVideoPlayer.instance.extractCoverCandidates(
  VideoSource.network('https://example.com/video.mp4'),
  count: 5,
  minBrightness: 0.08,
);

for (final frame in frames) {
  // frame.image, frame.position, frame.brightness
}
```

`uri` is the cross-platform id (`file://` on native, a `data:` or `blob:` URL on web). The local file path is `frame.image.path`.

### Duration probe (no playback session)

```dart
final duration = await XueHuaNaviteVideoPlayer.instance.getDuration(
  VideoSource.network('https://example.com/video.mp4'),
  timeout: const Duration(seconds: 15),
);
// null on failure, timeout, or non-finite duration (e.g. live)
```

---

## Custom UI with Signals

```dart
class MyPlayer extends StatelessWidget {
  const MyPlayer({super.key, required this.controller});

  final VideoPlayerController controller;

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Expanded(child: CorePlayer(controller: controller)),
        SignalBuilder(
          builder: (context) {
            final playing = controller.isPlaying.value;
            return IconButton(
              icon: Icon(playing ? Icons.pause : Icons.play_arrow),
              onPressed: controller.playOrPause,
            );
          },
        ),
      ],
    );
  }
}
```

Exported scrubber (`required value`, **no** `controller` parameter). Commit seek in `onChangeEnd`. Press without drag does not seek.

```dart
SignalBuilder(
  builder: (context) {
    final duration = controller.duration.value;
    final position = controller.position.value;
    final progress = duration.inMilliseconds == 0
        ? 0.0
        : (position.inMilliseconds / duration.inMilliseconds).clamp(0.0, 1.0);
    return PlayerScrubberSlider(
      value: progress,
      onChangeEnd: (v) {
        controller.seek(
          Duration(milliseconds: (duration.inMilliseconds * v).round()),
        );
      },
    );
  },
);
```

---

## Live Photo & Motion Photo

Play and extract **Apple Paired Live Photos** (`.HEIC`/`.JPG` + `.MOV`/`.MP4`, or macOS `.pvt` bundles) and **Single-File Motion Photos** (Google Camera `GCamera:MicroVideoOffset`, Android Motion Photo 1.0 `Container:Directory`, Samsung `MotionPhoto_Data`, and generic embedded MP4 trailers) across all 6 platforms:

```dart
// 1. Dedicated LivePhotoPlayer widget (supports longPress, tap, autoPlayOnce, loop)
LivePhotoPlayer(
  source: LivePhotoSource.file(imagePath: '/path/to/MVIMG_2026.jpg'),
  playMode: LivePhotoPlayMode.longPress,
  badgePosition: LivePhotoBadgePosition.topLeft,
  badgeLabel: 'LIVE',
  aspectRatio: 4 / 3,
  borderRadius: BorderRadius.circular(12),
);

// 2. Play or loop a Live Photo via VideoPlayerController
await controller.playLivePhoto(
  LivePhotoSource.paired(
    image: VideoSource.network('https://example.com/photo.jpg'),
    video: VideoSource.network('https://example.com/photo.mov'),
  ),
  loop: true,
);

// 3. Probe and extract a single-file Motion Photo without starting playback
final LivePhotoBundle? bundle = await XueHuaNaviteVideoPlayer.instance.extractLivePhoto(
  VideoSource.file('/path/to/MVIMG_2026.jpg'),
);
```

---

## Example

See [`example/`](example/) for a full demo: playlist, themed `VideoPlayer`, fullscreen, snapshots, cover extraction, and state chips.

Online demo: <https://matkurban.github.io/xue_hua_navite_video_player/>

```bash
cd example
flutter run
```

---

## FAQ

**Why does a second controller interrupt the first?**  
Process-wide single native session. Reuse serially and `dispose()` on leave.

**Fullscreen does not go edge-to-edge?**  
Use mounted `VideoPlayer` under an `Overlay`, then `toggleFullscreen()` / `enterFullscreen()`. On desktop / web this also makes the window or browser document fullscreen.

**Asset playback fails?**  
Declare the asset in `pubspec.yaml` with a matching path. Native platforms extract to temp storage on first play; Web uses the hosted `assets/` URL.

**Linux build cannot find mpv?**  
Install `libmpv-dev` (or distro equivalent).

**Web snapshot / black frame?**  
Check CORS and whether the browser allows reading cross-origin media pixels.

**The cast button never appears.**  
`castState` is `unavailable`: Android without Play services, or a browser with neither Remote Playback nor Safari AirPlay. `isCastSupported` is then false.

**Android cast and iOS AirPlay do not list the same TVs.**  
Android opens a Google Cast dialog (same LAN, Play services). AirPlay-only receivers show up on iOS, macOS, and Safari. The Android host activity stays `FlutterActivity`.

**How many `initialize()` calls?**

- Plugin `initialize()`: optional, idempotent, once in `main`. Does not create the native player. `dispose()` on the plugin only clears `isInitialized`.
- Controller `initialize()`: once per controller lifetime; do not reuse after `dispose()`

---

## License

Licensed under the [Apache License 2.0](LICENSE).
