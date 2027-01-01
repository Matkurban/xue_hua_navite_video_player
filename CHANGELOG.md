## 3.2.0

- **`signals_flutter` 7.1.0 Architecture Standardization & Strict Readonly State Contract**:
  - **Main Barrel Exports (`lib/xue_hua_navite_video_player.dart`)**: Re-exported core `signals_flutter` 7.1.0 symbols (`Computed`, `ComputedOptions`, `EffectCleanup`, `EffectOptions`, `FlutterComputed`, `FlutterReadonlySignal`, `FlutterSignal`, `ReadonlySignal`, `Signal`, `SignalAnimatedBuilder`, `SignalBuilder`, `SignalEffect`, `SignalListener`, `SignalOptions`, `SignalStatefulWidget`, `SignalWidget`, `batch`, `computed`, `effect`, `lazySignal`, `readonly`, `signal`, `untracked`) via an explicit `show` clause without polluting host apps with global primitive extensions.
  - **Strict Unidirectional Data Flow (`FlutterReadonlySignal<T>`)**: Converged all public reactive state and computed getters on `VideoPlayerController`, `PlaybackSession`, `PlayerBackend.textureId`, `ChannelPlayerBackend.textureId`, and `PlayerOrientationController` to `FlutterReadonlySignal<T>`, preventing accidental external `.value = ...` mutations from desynchronizing native playback state, and added `PlayerOrientationController.setAutoRotateEnabled(bool)`.
  - **Complete Signal & Computed Disposal Lifecycle**: Added `PlaybackSessionState.dispose()` (invoked at the end of `PlaybackSession.dispose()`) and `PlayerOrientationController.dispose()` signal cleanup while keeping `ChannelPlayerBackend.textureId` reusable across `dispose() -> create()` cycles; clamped `progressPercent` safely to `[0.0, 1.0]` (returning `0.0` when `duration <= Duration.zero`).
  - **Fine-Grained Leaf Reactive UI & Auto-Reactive Custom Slots**: Refactored `PlayerBottomScrubber`, `PlayerScrubberSlider` (`SignalStatefulWidget`), `PlayerBody`, `VideoPlayer` (`.peek()` in controller effects), `PlayerTopBar`, `PlayerCenterControls`, `PlayerCastingOverlay`, `WebOrientationViewport`, `LivePhotoPlayer` (`SignalStatefulWidget`), and `example/` to idiomatic `signals_flutter` 7.1.0 patterns, isolating 10Hz `position` updates from `BackdropFilter` glass surfaces, open speed popup menus, and `CorePlayer` host trees, enforcing `elapsedSeconds + remainingSeconds == totalSeconds`, and wrapping custom slot builders (`topBarBuilder`, `centerControlsBuilder`, `bottomScrubberBuilder`, `castingOverlayBuilder`, `extraOverlayBuilder`, `lockButtonBuilder`) in dedicated `SignalBuilder`s.
- **Fix 2–3s Progress Stall / Seek Snap-Back & Unify Six-Platform 100ms (10Hz) Native Clock**:
  - **Dart Playback Session (`PlaybackSession`)**: Activated `_activeEventEpoch` *before* `await _backend.open(...)` (rolling back on failure) so synchronous/fast native `duration`, `videoSize`, and `position` events during local/cached opens are never dropped into the 3s `readyFallbackDelay`; cleared stale `_pendingSeekTarget` across `reset()` / `openSource()` and added a `1000ms` `seekSettleMaxWait` recovery window so coarse keyframe offsets (`> 900ms`) and high-speed playback never freeze `position`; batched multi-signal transitions with `batch()`.
  - **Six-Platform 100ms Native Clock & Exact Seek Landing**: Upgraded position reporting from 200ms (5Hz) / unthrottled to a unified **100ms (10Hz)** cadence across **Android** (`ExoPlayerController.kt`, removing premature pre-settle `emitPosition` in `seek()` and reporting on `STATE_READY` + `onPositionDiscontinuity`), **iOS & macOS** (`NativeVideoPlayer.swift` `CMTime(1, 10)` + immediate landed `currentTime()` emission in `seek` completion, and `PlayerEventPump.swift` split into an unbounded high-priority playback event queue + independent bounded background cache progress queue), **Web** (`100ms` timer + `'seeked'` DOM listener), and **Linux & Windows** (`mpv_player.{h,cc}` `steady_clock` 100ms `time-pos` / 200ms `demuxer-cache-time` throttling with forced immediate emission on `MPV_EVENT_PLAYBACK_RESTART`, `pause`, and `eof`).
- **iOS & macOS FFI Code Assets ID Alignment (`hook/build.dart`)**:
  - Aligned `CodeAsset.name` in `hook/build.dart` with `'src/pigeon/player_api.g.ffi.dart'` (keeping bundled framework binary `xue_hua_navite_video_player_objc_gen.dylib`), locked `@ffi.DefaultAsset('package:xue_hua_navite_video_player/src/pigeon/player_api.g.ffi.dart')` across `player_api.g.ffi.dart`, `player_api_ffigen_config.dart`, and `tool/generate_pigeon.dart`, enabled `-Wl,-encryptable` on both iOS and macOS, and synchronized `ios`/`macos` `_objc_gen` headers to prevent runtime `No asset with id ...` FFI lookup failures.
- **Android Build Baseline Upgrade (Flutter 3.50.4 Defaults)**:
  - Upgraded Gradle Wrapper to `9.5.0`, Android Gradle Plugin (AGP) to `9.3.1`, and Kotlin Gradle Plugin to `2.4.20` across `android/` and `example/android/` while preserving `compileSdk = 37`, `minSdk = 24`, and JVM 17 compatibility.
- **Documentation, Skills & Regression Tests**:
  - Synced `pubspec.yaml`, iOS/macOS `.podspec`, `README.md`, `README_ZH.md`, and bundled `skills/` to `3.2.0`, and added unit & widget regression tests covering synchronous-open readiness, seek keyframe timeout & cross-source reset, 10Hz leaf UI rebuild isolation, auto-reactive custom slots, and `FlutterReadonlySignal` disposal lifecycles.

## 3.1.0

- **Six-Platform Segmented Cache & Precache Concurrency Fixes**:
  - **Android (`SegmentedDownloadScheduler.kt`) & iOS/macOS (`SegmentedDownloadScheduler.swift`)**: Fixed `enqueuePrecache` immediately invoking `onDone()` before any bytes were downloaded when an identical `cacheKey` was already active or queued; synchronized `enqueuePrecache` queue operations under `queueLock` / `stateLock` and attached multi-listener completion callbacks so concurrent callers wait for actual completion.
  - **All 6 Platforms (`SegmentedDownloadScheduler` across Dart IO, Android, iOS, macOS, and `PlatformVideoCacheEngine` on Web)**: Fixed silent byte truncation when a full (`preloadBytes: null`) or larger `preloadBytes` `precache` request arrived while a smaller partial `preloadBytes` job for the same `cacheKey` was active or queued. Queued jobs now upgrade `preloadBytes` in-place, in-flight partial jobs queue a key-exclusive follow-up job to download remaining chunks and promote the complete file, and Web `Blob` entries no longer downgrade an existing complete or larger partial `Blob`.
  - **Desktop Loopback Proxy (`LocalVideoCacheProxyServer`, `SegmentedDownloadScheduler`, `ChunkedDiskStore`)**: Fixed `HttpException: Connection closed while receiving data` mid-stream truncations caused by concurrent `.chk.part` -> `.chk` finalization or `.part/` -> complete-file promotion racing with active `_streamSegmentedRange` readers. Chunk writers now close handles and finalize `.chk` files before waking completion waiters, `finalizeChunk` retries transient Windows sharing violations, `_serveSegmentedPlayback` holds an active proxy-key guard until streaming completes, and `_streamSegmentedRange` seamlessly retries across atomic file transitions without dropping bytes.
  - **Network Motion Photo Cache Governance (`VideoCacheManager`, `PlatformVideoCacheEngine`, `LivePhotoExtractor`)**: Fixed `precache()` downloading and extracting network Motion Photos even when `enableCache: false` or cache quotas were zero, and enforced `VideoCacheConfig.maxCacheAge` TTL expiration across `isCached`, `getCacheStatus`, and cached network Motion Photo resolution (while respecting active pin counts and refreshing expired entries atomically).
- **Playback Lifecycle & Fullscreen State Safety (`PlaybackSession`)**:
  - Fixed stuck OS window / mobile orientation fullscreen when `exitFullscreen()` or `dispose()` ran while `enterFullscreen()` was awaiting `_brightness.current` (or `_fullscreen.enter`), guarding transitions with a monotonic `_fullscreenEpoch`.
  - Fixed native backend / texture resource leak when `dispose()` ran while `initialize()` was awaiting `_backend.create()` by immediately cancelling subscriptions, releasing the native session slot, and disposing the newly created backend.
- **Live Photo Cover MIME & Cross-Platform Fallback (`LivePhotoExtractor`)**:
  - Fixed `_pairedBundleFromFiles`, `_extractFromPvtDirectory`, and Web `LivePhotoExtractor` defaulting cover `NaviteFile.mimeType` to `'image/png'` instead of inferring `'image/heic'`, `'image/jpeg'`, `'image/avif'`, or `'image/webp'`, restoring automatic video-frame PNG cover extraction in `LivePhotoPlayer` on non-Apple platforms (Android, Windows, Linux, Web) for paired `.HEIC` + `.MOV` and `.pvt` Live Photos.
  - Normalized child file path separators in `_extractFromPvtDirectory` on Windows so `.pvt` directory scans preserve consistent path formatting.
- **MIME Detection (`MimeDetector`)**:
  - Fixed `MimeDetector.detect` slicing past the comma payload boundary on `data:` URIs without `;base64` whose payload contained `;` (e.g. `data:text/plain,hello;world`).
  - Fixed `MimeDetector.detect` and `isCandidateLivePhotoContainer` returning `'application/octet-stream'` / `false` for local filesystem paths and `file://` identities containing `#`, `?`, `[`, `]`, or unescaped `%` characters, ensuring accurate `isAudio` detection and `LocalCastHttpServer` `Content-Type` headers.
- **Desktop Native Player (`windows/player/mpv_player.cc` & `linux/player/mpv_player.cc`)**:
  - Fixed `MpvPlayer` retaining previous media dimensions across `Open()` / `MPV_EVENT_START_FILE` and emitting intermediate `newWidth × oldHeight` (or `0`-dimension) `videoSize` events before both `dwidth` and `dheight` were updated.
- **Native SDK Deprecation Cleanup & Zero-Warning Hardening**:
  - **Android (`minSdk = 24`, `compileSdk = 37`, JVM 17)**: Removed the obsolete `package` attribute from `android/src/main/AndroidManifest.xml` to eliminate AGP 9+ manifest warnings, migrated `OrientationPlugin` display rotation lookup to `ContextCompat.getDisplayOrDefault(activity).rotation` (removing the last `@Suppress("DEPRECATION")` in Android production & test Kotlin sources), and replaced `Thread.threadId()` / deprecated `Thread.getId()` in `XueHuaNaviteVideoPlayerPluginTest.kt` with direct `Thread.currentThread()` instance identity assertions compatible across JDK 17..25 and API 24..37.
  - **iOS (`13.0+`) & macOS (`10.15+`)**: Migrated `HttpRangeUtils.sha1Hex` from deprecated `CommonCrypto` `CC_SHA1` to `CryptoKit` `Insecure.SHA1`, added modern async `AVAsset.load(.duration)` and `AVAssetImageGenerator.image(at:)` / `images(for:)` code paths on iOS 16+ / macOS 13+ in `MediaProbeService` and `SnapshotService`, migrated iOS `BrightnessController` to resolve `UIWindowScene.screen` instead of deprecated `UIScreen.main` on iOS 16+, and removed redundant `#available(iOS 13.0, macOS 10.15, *)` guards and legacy `FileHandle` calls below the minimum deployment floor.
- **Tests & Tooling**:
  - Added comprehensive Dart, Flutter widget, cache proxy, and Android Kotlin JUnit regression tests covering all fixed defects, and verified zero compiler warnings across Dart, Web (JS + Wasm), Android Kotlin/Lint, and Windows MSVC `/W4 /WX`.

## 3.0.2

- Adapt `PlayerMenuButton` to `chat_context_menu` `^5.0.0` by migrating from the removed `ChatContextMenuWrapper` to `ChatContextMenu.builder` with `ChatContextMenuStyle`.
- Add widget test coverage for `PlayerMenuButton` across Material and Cupertino themes.
- Sync iOS/macOS podspec and documentation version references to `3.0.2`.

## 3.0.1

- update dependencies and optimize android video cache implementation
- update `cupertino_ui` and `material_ui` to the latest version

## 3.0.0

- **Six-Platform Multi-Threaded Segmented Video Caching Engine (Schema v2)**:
  - Unified on-disk cache layout (`<cacheKey><ext>`, `<cacheKey>.part/meta.json`, `<segmentIndex>.chk`, `<segmentIndex>.chk.part`, and atomic promotion via `<cacheKey><ext>.promoting.tmp.<id>`) across **Dart IO (Windows/Linux)**, **Android (Kotlin)**, **iOS (Swift)**, and **macOS (Swift)**, plus bounded-memory segmented/Range precaching on **Web** with zero new third-party dependencies.
  - Added multi-threaded concurrent segment downloading (default **3 threads**, **2 MiB** fixed segments, **4 MiB** activation threshold, **3** lookahead segments) with playback-cursor priority, seek preemption, intra-chunk byte-level breakpoint resume, exponential backoff retries, and optional `ETag` / `Last-Modified` / `Content-Length` integrity validation on resume.
  - Added **reference-counted `pin` / `unpin`** across all six platforms so concurrent `MediaProbe` calls never prematurely release an active playback pin.
  - Added **cache TTL expiration** (`maxCacheAge` and `clearExpiredCache()`), **detailed cache status inspection** (`getCacheStatus()` returning `VideoCacheStatus` and `VideoCacheState`), **precache concurrency queue** (`maxConcurrentPrecacheTasks`), **`cancelAllPrecaches()`**, and throttled real-time **`precacheProgressStream`** (`VideoCacheProgress`) + per-call `onProgress` callbacks.
  - Expanded `VideoCacheConfig` with 100% backward-compatible named parameters (`enableSegmentedDownload`, `concurrentDownloadThreads`, `segmentSizeBytes`, `minSegmentedFileSizeBytes`, `prefetchAheadSegments`, `connectTimeout`, `readTimeout`, `maxRetryCount`, `retryBaseDelay`, `maxConcurrentPrecacheTasks`, `defaultHeaders`, `maxCacheAge`, `validateContentIntegrity`).
  - Regenerated Pigeon (`v30.0.4`) contracts (`CacheConfigRequest`, `PrecacheRequest.forceEnable`, `NativeCacheState`, `CacheStatusData`, `CacheProgressData`, `getCacheStatus`, `cancelAllPrecaches`, `clearExpiredCache`, `onCacheProgress`) while preserving `hook/build.dart` and `@ffi.DefaultAsset(...)` for iOS TestFlight / macOS Release builds.
- **v2.9.1 Bug Audit — All 16 Fixes**:
  - **Dart & Apple**: Fixed promotion temp files (`<key><ext>.tmp.<id>`) being falsely matched as complete cached videos; switched to `.promoting.tmp.` filtering and stale temp garbage collection during eviction.
  - **iOS & macOS**: Replaced RAM-buffering `URLSession.dataTask` precache with streaming `URLSessionDataDelegate` chunked writes to eliminate OOM crashes and concurrent write corruption; fixed `AVAssetResourceLoadingDataRequest` range overshoot (`requestedOffset + requestedLength`); inferred actual MIME type before resolving UTIs instead of hardcoding `video/mp4`; added bounded retries on 0-byte early EOF to eliminate infinite retry loops; added per-key serialization locks around promotion/deletion; prevented metadata-only requests from finishing when `totalLength <= 0`; made `isCached` read-only without mutating LRU `modificationDate`; synchronized `configureCache` eviction before resuming.
  - **Dart**: Fixed `_serveColdStartDirect` `Content-Length` mismatch when upstream ignores `Range` by returning RFC-compliant `206 Partial Content`; enforced cumulative `maxSingleFileBytes` checks when `Content-Length` is unknown; verified upstream `Content-Range` start offsets; eliminated async TOCTOU segment races; cleaned up `_sources` map entries on remove/clear/dispose; honored per-source `enableCache: false` in `PlatformVideoCacheEngine.resolveForProbe`.
  - **Android**: Added runtime `maxSingleFileBytes` byte tracking during streaming/chunk writes; honored per-request `cacheDir` / `maxSingleFileBytes` / `maxCacheBytes` and `forceEnable` in `PrecacheRequest`; fixed `DynamicLruCacheEvictor.onSpanRemoved` size drift; synchronized `WorkerExecutor` lifecycle; forwarded default headers and `DEFAULT_USER_AGENT` in `MediaMetadataRetriever` probes.
  - **Web**: Skipped pinned `Blob` entries in `clearCache()`, enforced `Content-Length` and `maxSingleFileBytes` guards before buffering, and honored `preloadBytes`.
  - **Windows & Linux**: Applied custom `headers` to `libmpv` via `http-header-fields` and `user-agent` (clearing stale headers on subsequent opens) in `Open`, `GetDuration`, and `ExtractCovers`.
  - **PlaybackSession**: Fixed cache pin leaks on superseded `open()` calls and early disposal by using `try/finally` with balanced reference-counted unpinning.
- **Modular Architecture Refactor & Bilingual Documentation**:
  - Refactored monolithic cache and plugin files into modular subdirectories across **Dart** (`lib/src/cache/{store,downloader,proxy}`), **Android** (`cache/`, `player/`, `cast/`, `probe/`, `platform/`, `orientation/`), **iOS & macOS** (`Cache/`, `Player/`, `Cast/`, `Probe/`, `Platform/`, `Orientation/`), **Windows** (`player/`, `cast/`, `platform/`, `probe/`), and **Linux** (`player/`, `platform/`, `probe/`).
  - Enforced standard Chinese + English bilingual documentation comments across handwritten Dart, Kotlin, Swift, and C++ sources.
  - Updated `example/lib/widgets/cache_manager_sheet.dart` (with `signals_flutter` and `material_ui`), `README.md`, `README_ZH.md`, package `skills/`, and unit test suites.

## 2.9.1

- **Fix iOS TestFlight / Xcode Archive & macOS Release Pigeon FFI Symbol Stripping (`dlsym: symbol not found`)**:
  - **Root cause**: Xcode Archive / TestFlight (`ACTION=install`) enables `DEPLOYMENT_POSTPROCESSING = YES` with default `STRIP_STYLE = all`, stripping all C trampoline exports from `*_objc_gen/*.m` statically linked into `Runner` and causing runtime `dlsym(RTLD_DEFAULT, ...): symbol not found` failures.
  - **Fix**: Added a Dart Native Code Asset build hook (`hook/build.dart`, declaring explicit `code_assets: ^2.2.0` and `hooks: ^2.0.0` dependencies) to compile and bundle Apple `*_objc_gen/*.m` trampolines into a dedicated `DynamicLoadingBundled` framework (`xue_hua_navite_video_player_objc_gen.dylib`), bound `@ffi.DefaultAsset` in `lib/src/pigeon/player_api.g.ffi.dart` (preserved automatically by `tool/generate_pigeon.dart`), and removed duplicate ObjC compilation from iOS/macOS `Package.swift` and `.podspec` files.
  - **Zero host-app configuration required**: Works out of the box with Xcode's default `STRIP_STYLE = all` across SwiftPM and CocoaPods (static and dynamic frameworks), producing signed `.framework` and `.dSYM` artifacts.

## 2.9.0

- **Fullscreen Landscape Brightness & Volume Gestures**:
  - Enabled vertical swipe brightness and volume controls in fullscreen landscape playback (`width > height`), with default active hot-zones of **30% left width**, **30% right width**, and **70% centered height** (configurable via `enableFullscreenVerticalGestures`, `verticalGestureLeftWidthRatio`, `verticalGestureRightWidthRatio`, and `verticalGestureHeightRatio` on `VideoPlayer`, validated to `0.0..1.0` with `left + right <= 1.0`).
  - Added `FullscreenGestureSideMapping` (`leftBrightnessRightVolume` / `leftVolumeRightBrightness`) to configure which side adjusts brightness vs. volume via `VideoPlayer.verticalGestureMapping`.
  - Added `PlayerGestureHud` and `PlayerGestureHudContext` (`PlayerHudKind`, `value`, `percentage`, `label`, `isMuted`, `theme`, `controller`): default center real-time indicator adapts automatically to **Material** (`LinearProgressIndicator` + rounded Material icons) and **Cupertino** (frosted glass `PlayerGlassSurface` + capsule progress bar + Cupertino icons) themes, and can be completely replaced via `VideoPlayer.gestureHudBuilder`.
- **Screen Lock & Bidirectional Landscape Rotation (`SystemChrome`)**:
  - Added `VideoPlayerController.isLocked`, `lock()`, `unlock()`, `toggleLocked()`, and `setLocked()` backed by Flutter's official `SystemChrome.setPreferredOrientations`.
  - Locking in fullscreen fixes the active orientation, hides top/center/bottom chrome, and blocks drag gestures while keeping tap-to-toggle unlock access; unlocking restores gravity-driven bidirectional landscape (`landscapeLeft` / `landscapeRight`) auto-rotation. Exiting fullscreen automatically clears the lock state.
  - Added `PlayerLockButton` and `PlayerLockButtonPosition` (`left` / `right`) with `VideoPlayer.showLockButton`, `VideoPlayer.lockButtonPosition`, and `VideoPlayer.lockButtonBuilder` for full positioning and UI customization.
- **Architecture & Tests**:
  - Refactored `PlayerGestureLayer` and `VideoPlayer` to use `signals_flutter` without `setState`, maintaining clean widget-class decomposition.
  - Added unit and widget test coverage in `test/fullscreen_gesture_and_lock_test.dart`.

## 2.8.0

- **Pigeon Cross-Platform Native Communication (`pigeons/player_api.dart`)**:
  - Replaced legacy `MethodChannel` / `EventChannel` string calls with type-safe **Pigeon (`^30.0.2`)** `PlayerHostApi` and `PlayerFlutterApi` contracts generated via `tool/generate_pigeon.dart`.
  - **Android**: Switched to Kotlin JNI interop (`useJni: true`, `jni: ^1.1.2`), added `consumer-rules.pro` and `kotlinx-coroutines-android`, and updated `mediarouter` (`1.8.1`), `appcompat` (`1.8.0`), and `play-services-cast-framework` (`23.0.0`).
  - **iOS & macOS**: Switched to Swift FFI interop (`useFfi: true`, `ffi: ^2.2.0`, `objective_c: ^9.6.4`) with Objective-C bridge headers, SwiftPM `Package.swift`, and updated `.podspec` `source_files`.
  - **Windows & Linux**: Switched to generated Pigeon C++ (`player_api.g.cpp/.h`) and GObject (`player_api.g.c/.h`) host bindings wired into CMake.
  - **Dart & Web**: Unified platform calls behind `VideoPlayerHostBridge` (`PigeonVideoPlayerHostBridge` on IO; direct Dart registration in `XueHuaNaviteVideoPlayerWeb`).
- **Thread-Safe Initialization & Cache Offloading**:
  - **Android**: Pre-warm `SimpleCache` on `Dispatchers.IO` before player initialization, validate `openGeneration` / `engineGeneration` to drop stale `open` completions, and deliver `PlayerEventData` in strict FIFO order via a coroutine `Channel`.
  - **iOS & macOS**: Pre-resolve cached URLs and file readability off the main thread (`beginOpen` → background resolve → `finishOpen` with generation guards), avoid `DispatchQueue.main.sync` deadlocks in `getBrightness()` under merged UI/platform FFI calls, and hold macOS `fullscreenWindow` as a weak reference.
- **Dependencies & Tests**:
  - Updated dependencies (`cupertino_ui: ^1.1.6`, `material_ui: ^1.11.0`, `meta: ^1.19.0`) and FFI/JNI Pigeon codegen dev dependencies (`pigeon: ^30.0.2`, `ffigen: ^22.0.0`, `swift2objc: ^0.3.1`, `swiftgen: ^0.2.0`, `jnigen: ^1.0.1`).
  - Replaced legacy method-channel unit tests with `test/video_player_host_bridge_test.dart`, updated C++/GObject plugin tests, and added Kotlin unit tests for FIFO event ordering and stale `openGeneration` cancellation.

## 2.7.0

- Unified Dart Cache Management and Public API
- Six-Platform "Cache-While-Streaming" and Zero-Network-Latency Instant Playback Engine
- Dynamic Photo Cache Reuse for Single-File Network Assets & Dual-Layer Buffer Progress Bar

## 2.6.10

- Fix: Live Photo fullscreen black screen — do not wrap `CorePlayer` / PlatformView in `Opacity` / `AnimatedOpacity` / `AnimatedScale` / `ClipRRect`.
- Fix: share EventChannel listen / refcount across `ChannelPlayerBackend` instances (avoids "No active stream to cancel").
- Example: ship self-contained GCamera Motion Photo fixtures; live-photo page layout ~7:3 left/right; `flutter drive` coverage for the live-photo flow.
- Verified: Linux desktop drive/build, web build/run; Windows/macOS/Android/iOS previously green on 2.6.9 line.

## 2.6.9

- Feature: Live Photo player / gallery support (probe, extract, still + motion playback).
- Fix: ignore stale native position events after seek so skip forward/back honors `SkipSecondType`.
- iOS: remove deprecated `UIApplication.keyWindow` usage for warning-free Xcode builds.
- Tests / example: expand `plugin_integration_test` coverage (volume/mute/speed/brightness/loop/skip/aspect/fullscreen/snapshot/asset/VideoSource/probes/Live Photo/cast); add `example/test_driver/integration_test.dart`; iOS UI IT screenshots use system temp / `takeScreenshot`.
- Verified on iOS simulators ios17/18/26/27: `flutter analyze` clean (package + example), zero Xcode compile warnings, `plugin_integration_test` and `example_ui_test`.

## 2.6.8

- Fix: release the process-wide native `PlaybackSession` slot synchronously at the start of `dispose()` so a newly pushed player page can initialize while the previous async teardown still awaits backend cleanup (Widget.dispose cannot await). Fixes Android races when closing then opening another playlist item.
- UI: add stable `ValueKey('video_player_close_button')` on the top-bar close control so integration tests can dismiss the player under Android SafeArea (coordinate taps at Offset(28,28) miss the button).
- Tests / example: Android UI IT screenshots use `IntegrationTestWidgetsFlutterBinding.takeScreenshot` instead of creating host Mac paths inside the emulator; gitignore `android_shots/`.
- Verified on Android emulators API 30/34/35/36 (Bgdl): `flutter analyze` clean, unit tests, `plugin_integration_test`, and `example_ui_test`.

## 2.6.7

- Tests / example: track `example/assets/test.mp4` (was accidentally gitignored by a broad `test.mp4` rule) so iOS/macOS local-file integration tests can materialize a fixture without ffmpeg.

## 2.6.6

- Fix (macOS): disable App Sandbox in the example Runner entitlements so `playFile` can open developer/local absolute paths during desktop use and integration tests.
- Fix (macOS / iOS): call `startAccessingSecurityScopedResource` for `file://` URLs (and stop on cleanup), with a clearer macOS permission error when the path is unreadable under sandbox.
- Tests / example: ship `example/assets/test.mp4` and materialize it into the app temp directory for local-file IT (works on iOS where `Process.run`/`ffmpeg` is unavailable, and avoids host paths AVPlayer cannot open).
- Example: set `version: 1.0.0+1` so iOS builds no longer warn about missing `CFBundleShortVersionString` / `CFBundleVersion`.
- macOS screenshots for UI IT land under `mac_shots/` (gitignored).

## 2.6.5

- Tests / example: replace deprecated `package:flutter/material.dart` imports in integration tests with `material_ui` so `flutter analyze` is clean on Flutter 3.50+.
- Tests / example: resolve local `test.mp4` fixture and screenshot directories on Windows as well as Linux; example playlist auto-detects the Windows plugin-tree fixture for fast EOS UI coverage.
- Verified on Windows desktop: `flutter analyze` clean, unit tests, `plugin_integration_test`, and `example_ui_test` (list → open, play/pause, keyboard, scrub → completed/replay, open another).

## 2.6.4

- Example: support local file playlist entries (`playFile` vs `playNetwork`) and auto-prepend `/workspace/test.mp4` when present for Linux/CI UI EOS coverage.
- Example + plugin UI: add stable `ValueKey`s for home/player pages, demo items, play/pause, replay, and scrubber so `integration_test` can drive real UI flows under Xvfb.
- Add `example/integration_test/example_ui_test.dart` covering list → open, play/pause, keyboard shortcuts, scrub near end → completed/replay, and opening another item.
- Tests: clear `HttpOverrides` for `LocalCastHttpServer` range serving; extra `pump` for cast-button SignalBuilder rebuild in widget tests.

## 2.6.3

- Fix (Windows): define `_SILENCE_EXPERIMENTAL_COROUTINE_DEPRECATION_WARNINGS` so MSVC 14.5x / VS 18 can compile C++/WinRT casting code (STL1011 experimental coroutine hard-error).

## 2.6.2

- Fix (Windows): replace invalid `CastingConnectionState::Reconnecting` with `Connecting` so MSVC builds succeed (WinRT casting enum has no `Reconnecting` member).

## 2.6.1

- Fix (Windows): update the pinned shinchiro/mpv-winbuild-cmake libmpv SDK download from pruned tag `20260814` to `20261021` (`mpv-dev-x86_64` / `mpv-dev-aarch64`), restoring Windows builds that failed with HTTP 404 on `file(DOWNLOAD)`.

## 2.6.0

- **Remove `cross_file` Dependency & Introduce `NaviteFile`**:
  - Removed the `cross_file` package dependency to prevent version conflicts (`0.3.x` vs `0.4.x`) across ecosystem plugins.
  - Added built-in cross-platform `NaviteFile` model (`path`, `uri`, `name`, `mimeType`, `readAsBytes()`, `length()`, `saveTo()`), exported directly from the main barrel.
  - **Breaking**: `VideoPlayerController.takeSnapshot()` and `VideoCoverFrame.image` now return `NaviteFile` instead of `XFile` / `FileSystemXFile`.
- Updated `web` dependency constraint to `^1.1.2`.
- Updated `README.md`, `README_ZH.md`, example app, and package `skills/` documentation for `NaviteFile`.

## 2.5.0

- **Material & Cupertino Design Separation**:
  - Added `VideoPlayerDesignStyle` (`material`, `cupertino`, `adaptive`) and `VideoPlayerTheme` presets (`VideoPlayerTheme.material()`, `VideoPlayerTheme.cupertino()`, `VideoPlayerTheme.adaptive()`), plus optional per-instance `VideoPlayer(theme: ...)` override.
  - Material style uses Material 3 `IconButton` / `TextButton.icon` ink ripples, `CircularProgressIndicator`, compact `ListTile` popup menus, and rounded Material `Icons`.
  - Cupertino style uses `CupertinoButton` spring opacity feedback, `CupertinoActivityIndicator`, frosted glass translucent chrome bars and pills (`BackdropFilter` via `backdropBlurSigma`, `barBackgroundColor`, `barBorderRadius`), and Apple SF-style `CupertinoIcons`.
- **Architecture & Modularization**:
  - Split `video_player.dart` and UI chrome into focused, single-responsibility widget files (`PlayerBody`, `PlayerTopBar`, `PlayerCenterControls`, `PlayerBottomScrubber`, `PlayerCastingOverlay`, `PlayerGlassSurface`, `PlayerIconButton`, `PlayerLoadingIndicator`, `PlayerMenuOptionTile`, `VideoPlayerSlotContext`) and eliminated widget-returning helper methods.
  - Modularized `PlaybackSession` (`PlaybackSessionState`), `ChannelPlayerBackend` (`PlayerEventDecoder`), and Web implementation (`WebRemotePlaybackInterop`, `WebRemotePlaybackController`, `WebMediaProbeService`).
- **Bug Fixes & Stability**:
  - Fixed `VideoPlayer` controller hot-swap in `didUpdateWidget` so reactive signal effects rebind cleanly when the `controller` instance changes.
  - Fixed `AnimatedSwitcher` fade transitions in `PlayerBody` by keying visible/hidden children outside `SignalBuilder`, and ensured fullscreen gesture layers react immediately inside the fullscreen overlay.
  - Fixed `PlaybackSession.seek()` while in `PlayState.completed` so seeking away from the end transitions back to `paused`/`playing` instead of resetting to `00:00` on subsequent `play()`.
  - Cleared stale scrubber drag state when switching sources or when media duration resets to zero.
  - Made native asset extraction atomic via temp-file write + rename in `AssetExtractor` to prevent corrupted partial cache files.
  - Hardened `MediaProbe.extractCovers` error handling and normalized negative video rotation angles in `PlayerEventDecoder`.

## 2.4.0

- Add wireless casting: `showCastPicker()`, `stopCasting()`, `CastState`, and a `VideoPlayer` cast button plus status overlay (`showCastButton`, `castingOverlayBuilder`).
- Android uses Google Cast. The device dialog is shown from a normal `FlutterActivity` (AppCompat theme wrapper). Devices without Play services stay `CastState.unavailable` and the button stays hidden. Cast receivers are Chromecast and other Cast devices on the same LAN, not AirPlay.
- iOS and macOS present the system AirPlay picker and play the `AVPlayer` item. Web uses the Remote Playback API, or Safari's AirPlay picker when that is what the browser exposes.
- Windows uses the system Casting device picker. Linux launches GNOME Network Displays when that program is installed; otherwise it shows a native notice. Linux does not stream the current item to a DLNA renderer.
- File and asset sources start an in-process LAN HTTP range server. Android and Windows hand that URL to the receiver. Network URLs are cast directly. A server failure does not fail local playback.
- `reset()` keeps the cast session so a new source can load while still connected. `dispose()` sets `unavailable` and stops the local server.

## 2.3.2

- Fix: a freshly initialized `VideoPlayerController` now stays `PlayState.idle` until a source is opened; native events before the first open are ignored (all platforms).
- Fix (Linux): natural end of stream now emits `completed` (mpv `eof-reached` with `keep-open=yes`), enabling replay UI. Fires once per EOS; re-armed on open/seek.
- Fix (Windows): same mpv `eof-reached` completion fix as Linux (Windows mpv backend also used `keep-open=yes` and never emitted `completed`).
- Fix (iOS/macOS): observe `AVPlayerItemFailedToPlayToEndTime` and report mid-stream playback failures through the `error` event.
- Example: correct demo playlist titles; add a real integration test (init, playback, pause/resume, seek, local file, completion, network).

## 2.3.1

- Pin the Android toolchain to AGP `9.1.0`, Gradle `9.3.1`, and Kotlin `2.4.0` in both the plugin and the example app.
- AGP `9.1.1` is outside the Kotlin `2.4.0` support range (AGP `8.5.2`–`9.1.0`).
- Raise the plugin Gradle wrapper from `8.14.5` to `9.3.1`, and refresh the example app wrapper to the same Gradle `9.3.1`. AGP `9.1` requires Gradle `9.3.1`.

## 2.3.0

- update `com.android.tools.build:gradle` to `9.1.0` version
- this version build need `compileSdk` = `37`
- update example android project version

## 2.2.0

- Adapt snapshots and cover frames to `cross_file` 0.4.0.
- **Breaking**: re-exported `XFile` no longer exposes `path`, `mimeType`, or `saveTo`. Use `uri` as the cross-platform identifier. Native filesystem paths are `FileSystemXFile.path` (now re-exported). `name()` is asynchronous and may be null.
- Raise the macOS deployment target from 10.11 to 10.15 so it matches `cross_file`.
- Document platform minimums: Android API 24, iOS 13, macOS 10.15, Windows 10. Linux and Web have no extra OS floor.

## 2.1.0

- update `material_ui` version to ^1.4.0
- update `cupertino_ui` version to ^1.1.1
- **SDK Constraints**: Bumped minimum Flutter SDK requirement to `>=3.47.0` and Bumped minimum Dart SDK requirement to `>=3.13.0`

## 2.0.3

- Bump `chat_context_menu` to `^4.0.3`.

## 2.0.2

- Ship Dart package skills (`skills/`) so AI coding agents can install official usage guidance with `dart run skills@ get`.
- Document every barrel-exported type and method in skill `references/` (signatures, defaults, errors, and platform behavior).
- Fix README / README_ZH mismatches with the public API: install constraint `^2.0.2`, `PlayerScrubberSlider` constructor (`value` not `controller`), Web asset URLs vs native temp extract, `setVideoViewSize`, plugin `isInitialized` / `dispose()`, `VideoPlayer.topBarActions`, `currentUrl` identity, and non-Web fullscreen gestures.

## 2.0.1

- update package version
- fix android player buffering bugs

## 2.0.0

### Breaking Changes ⚠️

- **Dependency Migration**: Replaced legacy Flutter package imports with `material_ui` and `cupertino_ui` following the Flutter 3.47 package decoupling.
- **SDK Constraints**: Bumped minimum Flutter SDK requirement to `>=3.44.0`.

### Features & Improvements

- **Example App**: Updated the example application code and import paths to align with the new dependencies.
- **Linter & Analysis**: Added build directory exclusions (`build/**`) in `analysis_options.yaml` to optimize static analysis performance.

## 1.3.0

- Desktop fullscreen now enters true window fullscreen (Windows borderless, macOS native space, Linux `gtk_window_fullscreen`) instead of only Overlay + SystemChrome.
- Web fullscreen uses the browser Fullscreen API on the Flutter document. The `<video>` element ignores pointer events so Overlay chrome stays clickable.
- Escape exits fullscreen. OS / browser leaving fullscreen (Esc, swipe out of a macOS space) syncs `isFullscreen` without a second `exit()` call.

## 1.2.2

- Windows: refresh the pinned libmpv SDK download to shinchiro/mpv-winbuild-cmake 20260814, and fetch `mpv-dev-aarch64` when targeting `windows-arm64`.
- Windows: link `dxva2` into the plugin test runner so the example can finish linking.
- Document the first-build libmpv download and manual `MPV_DIR` override.

## 1.2.1

- The Gradle tool version has been downgraded to 8.13.2.

## 1.2.0

- Fix Android crash when entering fullscreen: `NullPointerException` in Flutter's `SurfaceProducer.getWidth()` during Virtual Display resize after the PlatformView was disposed.
- Reparent the player surface with a `GlobalKey` in the same frame (`OverlayPortal.show` before suppressing inline; un-suppress before hide). Set `isFullscreen` before applying orientation.
- Android uses default `AndroidView` plus Media3 `TextureView` (not expensive Hybrid Composition, which caused NativeAlloc GC about every 70ms while playing).
- Stabilize the Dart session: listen to native events before `create()`, ignore stale events after a superseded `open`, and leave `loading` for live/audio-only streams (zero duration, metadata, or a short ready fallback).
- Enforce the process-wide single native session in `PlaybackSession.initialize()`.
- `MediaProbe` now times out on the Dart side even if native ignores `timeoutMs`.
- Android: honor `getDuration` timeout, shut down worker threads on engine detach, report video rotation, return `NO_PLAYER` when the session is missing, PixelCopy snapshots, ExoPlayer audio focus, pause on Activity `onStop`, and trim cover-cache files.
- iOS/macOS: guard non-finite duration, dispose on engine detach, async-load cover duration, snapshot generation tokens, detach the player layer when the PlatformView is destroyed (without pausing). iOS configures `AVAudioSession` and pauses on interruption/background. macOS no longer silently retries a failed `open`.
- Windows: set `LC_NUMERIC=C` for libmpv, join probe workers instead of detaching them, return a 1×1 texture placeholder, and fail `create` when mpv init fails.
- Linux: run `extractCovers` / `getDuration` off the GTK thread; fail snapshot temp-file creation instead of using an unexpanded `XXXXXX` path.
- Web: set `crossOrigin` on the playback element, surface autoplay / `MediaError` details, and skip tainted cover frames instead of aborting the whole probe.

## 1.1.0

- Declare full Linux / Web / WASM support: remove `screen_brightness`, stop importing `dart:io` from the default library graph, and load `path_provider` only through `dart.library.io` conditional exports.
- Implement native screen brightness on Android, iOS, macOS, Windows, and Linux (`getBrightness` / `setBrightness`, restored on player dispose). Web remains a no-op.
- Enable fullscreen brightness / volume / seek gestures on desktop (not only mobile). Web assets resolve to Flutter-hosted `assets/` URLs instead of temp-file extraction.

## 1.0.1

- Fix Windows build failure when CMake extracts the bundled libmpv SDK through Flutter's `.plugin_symlinks` path (`Cannot extract through symlink`). Resolve the plugin `windows/` directory to a real path before download/extract.

## 1.0.0

- initialized projects
- Implement features for all platforms
