import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xue_hua_navite_video_player/src/bridge/video_player_host_bridge.dart';
import 'package:xue_hua_navite_video_player/src/pigeon/player_api.g.dart';
import 'package:xue_hua_navite_video_player/src/player/brightness_controller.dart';
import 'package:xue_hua_navite_video_player/src/player/channel_player_backend.dart';
import 'package:xue_hua_navite_video_player/src/player/fullscreen_coordinator.dart';
import 'package:xue_hua_navite_video_player/src/player/playback_session.dart';
import 'package:xue_hua_navite_video_player/src/player/player_backend.dart';
import 'package:xue_hua_navite_video_player/src/player/player_event.dart';
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Signals 7.1.0 barrel re-exports, readonly contract & disposal lifecycle', () {
    test('main barrel re-exports core signals_flutter symbols without extra import', () {
      final FlutterSignal<int> counter = signal<int>(1, options: const SignalOptions<int>());
      final FlutterReadonlySignal<int> roCounter = counter;
      final ReadonlySignal<int> coreRo = counter.readonly();
      final FlutterReadonlySignal<int> constantRo = readonly<int>(42);
      final FlutterComputed<int> doubled = computed<int>(
        () => roCounter.value * 2,
        options: const ComputedOptions<int>(),
      );
      final FlutterSignal<String> lazy = lazySignal<String>();
      lazy.value = 'ready';

      int observed = 0;
      final EffectCleanup cleanup = effect(() {
        observed = doubled.value;
      }, options: const EffectOptions());

      expect(roCounter, isA<ReadonlySignal<int>>());
      expect(coreRo.value, 1);
      expect(constantRo.value, 42);
      expect(counter, isA<Signal<int>>());
      expect(doubled, isA<Computed<int>>());
      expect(observed, 2);
      expect(untracked(() => lazy.value), 'ready');

      batch(() {
        counter.value = 5;
      });
      expect(observed, 10);

      cleanup();
      doubled.dispose();
      counter.dispose();
      lazy.dispose();
      expect(counter.disposed, isTrue);
      expect(doubled.disposed, isTrue);
    });

    test('VideoPlayerController and PlayerOrientationController expose FlutterReadonlySignal and dispose cleanly', () async {
      final _TestPlayerBackend backend = _TestPlayerBackend();
      final VideoPlayerController controller = VideoPlayerController(
        backend: backend,
        fullscreen: _NoopFullscreen(),
        brightness: _FixedBrightness(),
      );
      await controller.initialize();

      final List<FlutterReadonlySignal<Object?>> controllerSignals =
          <FlutterReadonlySignal<Object?>>[
            controller.playState,
            controller.position,
            controller.bufferedPosition,
            controller.duration,
            controller.volume,
            controller.speed,
            controller.isBuffering,
            controller.errorMessage,
            controller.currentUrl,
            controller.mimeType,
            controller.videoSize,
            controller.rotationDegrees,
            controller.videoAspectRatio,
            controller.isVideo,
            controller.isAudio,
            controller.isPlaying,
            controller.progressPercent,
            controller.bufferedPercent,
            controller.muted,
            controller.isLooping,
            controller.skipSecondType,
            controller.aspectRatioMode,
            controller.isFullscreen,
            controller.isLocked,
            controller.brightness,
            controller.livePhotoBundle,
            controller.isLivePhoto,
            controller.livePhotoMetadata,
            controller.livePhotoStillImage,
            controller.castState,
            controller.castDeviceName,
            controller.isCastSupported,
            controller.isCasting,
            controller.textureId,
          ];
      expect(controllerSignals, hasLength(34));

      final _FakeOrientationPlatform orientationPlatform = _FakeOrientationPlatform();
      final PlayerOrientationController orientationController = PlayerOrientationController(
        platform: orientationPlatform,
      );
      expect(orientationController.autoRotateEnabled.value, isTrue);
      orientationController.setAutoRotateEnabled(false);
      expect(orientationController.autoRotateEnabled.value, isFalse);

      final List<FlutterReadonlySignal<Object?>> orientationSignals =
          <FlutterReadonlySignal<Object?>>[
            orientationController.currentOrientation,
            orientationController.physicalOrientation,
            orientationController.sensorConfidence,
            orientationController.isFullscreen,
            orientationController.isLocked,
            orientationController.isAwaitingPortraitReset,
            orientationController.isAwaitingLandscapeSettle,
            orientationController.autoRotateEnabled,
            orientationController.cssRotationRadians,
          ];

      await controller.dispose();
      // 33 PlaybackSessionState signals/computeds are disposed; backend.textureId stays reusable.
      for (final FlutterReadonlySignal<Object?> sig in controllerSignals.take(33)) {
        expect(sig.disposed, isTrue);
      }
      expect(controller.textureId.disposed, isFalse);

      orientationController.dispose();
      for (final FlutterReadonlySignal<Object?> sig in orientationSignals) {
        expect(sig.disposed, isTrue);
      }
      // Post-dispose mutation call must safely no-op without SignalsWriteAfterDisposeError.
      orientationController.setAutoRotateEnabled(true);
      orientationPlatform.dispose();
    });

    test(
      'ChannelPlayerBackend supports dispose -> create reuse without SignalsWriteAfterDisposeError',
      () async {
        final _FakeHostBridge bridge = _FakeHostBridge();
        final ChannelPlayerBackend backend = ChannelPlayerBackend(bridge: bridge);

        bridge.nextTextureId = 42;
        expect(await backend.create(), 42);
        expect(backend.textureId.value, 42);
        expect(backend.textureId.disposed, isFalse);

        await backend.dispose();
        expect(backend.textureId.value, isNull);
        expect(backend.textureId.disposed, isFalse);

        bridge.nextTextureId = 99;
        expect(await backend.create(), 99);
        expect(backend.textureId.value, 99);

        final List<PlayerEvent> received = <PlayerEvent>[];
        final StreamSubscription<PlayerEvent> sub = backend.events.listen(received.add);
        bridge.emit(PlayerEventData(kind: NativePlayerEventType.position, intValue: 700));
        await Future<void>.delayed(Duration.zero);

        expect(received.single, isA<PlayerPositionEvent>());
        expect(
          (received.single as PlayerPositionEvent).position,
          const Duration(milliseconds: 700),
        );

        await sub.cancel();
        await backend.dispose();
        bridge.close();
      },
    );
  });

  group('Progress stall, seek keyframe timeout & cross-source reset regressions', () {
    late Directory tempDir;
    late File mediaFileA;
    late File mediaFileB;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('xhnvp-progress-reg-');
      mediaFileA = File('${tempDir.path}/a.mp4');
      mediaFileB = File('${tempDir.path}/b.mp4');
      await mediaFileA.writeAsBytes(List<int>.filled(32, 1), flush: true);
      await mediaFileB.writeAsBytes(List<int>.filled(32, 2), flush: true);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('synchronous duration/videoSize/position emitted inside backend.open() avoids 3s readyFallbackDelay stall', () async {
      final Duration previousFallback = PlaybackSession.readyFallbackDelay;
      PlaybackSession.readyFallbackDelay = const Duration(seconds: 30);
      addTearDown(() => PlaybackSession.readyFallbackDelay = previousFallback);

      final _TestPlayerBackend backend = _TestPlayerBackend(
        onOpenCallback: (_TestPlayerBackend self) {
          // Simulate cached/local media emitting ready metadata synchronously before open() returns.
          self.emit(const PlayerEvent.duration(Duration(seconds: 20)));
          self.emit(const PlayerEvent.videoSize(Size(1280, 720), 0));
          self.emit(const PlayerEvent.position(Duration(milliseconds: 100)));
        },
      );
      final VideoPlayerController controller = VideoPlayerController(
        backend: backend,
        fullscreen: _NoopFullscreen(),
        brightness: _FixedBrightness(),
      );
      await controller.initialize();

      await controller.playFile(mediaFileA.path);
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.playing);
      expect(controller.duration.value, const Duration(seconds: 20));
      expect(controller.videoSize.value, const Size(1280, 720));
      expect(controller.position.value, const Duration(milliseconds: 100));

      // Next 100ms native tick immediately advances position without any 3s freeze.
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 200)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(milliseconds: 200));

      await controller.dispose();
    });

    test('open failure rolls back _activeEventEpoch so stray native events are ignored', () async {
      final _TestPlayerBackend backend = _TestPlayerBackend(
        onOpenCallback: (_) => throw StateError('disk failure'),
      );
      final VideoPlayerController controller = VideoPlayerController(
        backend: backend,
        fullscreen: _NoopFullscreen(),
        brightness: _FixedBrightness(),
      );
      await controller.initialize();

      await controller.openFile(mediaFileA.path);
      expect(controller.playState.value, PlayState.error);
      expect(controller.errorMessage.value, contains('disk failure'));

      backend.emit(const PlayerEvent.duration(Duration(seconds: 15)));
      backend.emit(const PlayerEvent.position(Duration(seconds: 3)));
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.error);
      expect(controller.duration.value, Duration.zero);
      expect(controller.position.value, Duration.zero);

      await controller.dispose();
    });

    test('seek settle guard filters pre-seek stale ticks, recovers after seekSettleMaxWait on coarse keyframe offset (>900ms), and clears across openSource', () async {
      DateTime now = DateTime.utc(2027, 1, 1, 0, 0, 0);
      final _TestPlayerBackend backend = _TestPlayerBackend(autoEmitSeekPosition: false);
      final VideoPlayerController controller = VideoPlayerController(
        backend: backend,
        fullscreen: _NoopFullscreen(),
        brightness: _FixedBrightness(),
        clock: () => now,
      );
      await controller.initialize();

      await controller.playFile(mediaFileA.path);
      backend.emit(const PlayerEvent.duration(Duration(seconds: 60)));
      backend.emit(const PlayerEvent.position(Duration(seconds: 5)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(seconds: 5));

      // 1. Seek to 10s; within 150ms a stale pre-seek tick at 5.1s arrives and MUST be ignored.
      await controller.seek(const Duration(seconds: 10));
      expect(controller.position.value, const Duration(seconds: 10));

      now = now.add(const Duration(milliseconds: 150));
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 5100)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(seconds: 10));

      // 2. Native decoder lands on a coarse keyframe at 11.5s (> 900ms tolerance).
      // Once seekSettleMaxWait (1000ms) elapses, position MUST unlock and track 11.5s -> 11.6s!
      now = now.add(PlaybackSession.seekSettleMaxWait);
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 11500)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(milliseconds: 11500));

      backend.emit(const PlayerEvent.position(Duration(milliseconds: 11600)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(milliseconds: 11600));

      // 3. Seek to 30s, then immediately switch to mediaFileB; 0.1s ticks on B MUST NOT be blocked!
      await controller.seek(const Duration(seconds: 30));
      expect(controller.position.value, const Duration(seconds: 30));

      await controller.playFile(mediaFileB.path);
      backend.emit(const PlayerEvent.duration(Duration(seconds: 15)));
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 100)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(milliseconds: 100));

      backend.emit(const PlayerEvent.position(Duration(milliseconds: 200)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(milliseconds: 200));

      await controller.dispose();
    });

    test(
      'progressPercent is safely clamped to [0.0, 1.0] for zero, negative, and overshoot values',
      () async {
        final _TestPlayerBackend backend = _TestPlayerBackend();
        final VideoPlayerController controller = VideoPlayerController(
          backend: backend,
          fullscreen: _NoopFullscreen(),
          brightness: _FixedBrightness(),
        );
        await controller.initialize();
        await controller.openFile(mediaFileA.path);

        // Duration == 0 -> progressPercent == 0.0
        expect(controller.progressPercent.value, 0.0);

        backend.emit(const PlayerEvent.duration(Duration(seconds: -5)));
        await Future<void>.delayed(Duration.zero);
        expect(controller.progressPercent.value, 0.0);

        backend.emit(const PlayerEvent.duration(Duration(seconds: 10)));
        backend.emit(const PlayerEvent.position(Duration(milliseconds: -300)));
        await Future<void>.delayed(Duration.zero);
        expect(controller.progressPercent.value, 0.0);

        backend.emit(const PlayerEvent.position(Duration(seconds: 4)));
        await Future<void>.delayed(Duration.zero);
        expect(controller.progressPercent.value, closeTo(0.4, 1e-6));

        // Position slightly overshoots reported duration near EOS -> clamped to 1.0
        backend.emit(const PlayerEvent.position(Duration(milliseconds: 10450)));
        await Future<void>.delayed(Duration.zero);
        expect(controller.progressPercent.value, 1.0);

        await controller.dispose();
      },
    );
  });

  group('10Hz VideoPlayer UI leaf isolation, time rounding & auto-reactive custom slots', () {
    testWidgets(
      '100ms position ticks update scrubber and elapsed+remaining==total without rebuilding sibling chrome',
      (WidgetTester tester) async {
        final _TestPlayerBackend backend = _TestPlayerBackend();
        final VideoPlayerController controller = VideoPlayerController(
          backend: backend,
          fullscreen: _NoopFullscreen(),
          brightness: _FixedBrightness(),
        );
        await controller.initialize();
        await controller.playNetwork('https://example.com/clip.mp4', enableCache: false);
        backend.emit(const PlayerEvent.duration(Duration(seconds: 10)));

        int topActionBuilds = 0;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 360,
                child: VideoPlayer(
                  controller: controller,
                  autoHideDelay: Duration.zero,
                  actions: <Widget>[
                    Builder(
                      builder: (BuildContext context) {
                        topActionBuilds++;
                        return const SizedBox(width: 16, height: 16);
                      },
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        final int baselineTopBuilds = topActionBuilds;
        expect(baselineTopBuilds, greaterThan(0));

        final List<int> sampleTicksMs = <int>[
          0,
          100,
          200,
          500,
          900,
          1000,
          1100,
          1900,
          5400,
          9900,
          10000,
        ];

        for (final int ms in sampleTicksMs) {
          backend.emit(PlayerEvent.position(Duration(milliseconds: ms)));
          await tester.pump();
          await tester.pump();

          final PlayerScrubberSlider slider = tester.widget<PlayerScrubberSlider>(
            find.byKey(const ValueKey<String>('video_player_scrubber')),
          );
          expect(slider.value, closeTo(ms / 10000.0, 1e-6));

          final Iterable<String> timeLabels = tester
              .widgetList<Text>(find.byType(Text))
              .map((Text t) => t.data)
              .whereType<String>()
              .where((String s) => RegExp(r'^-?\d{2}:\d{2}$').hasMatch(s));

          final String elapsedText = timeLabels.firstWhere((String s) => !s.startsWith('-'));
          final String remainingText = timeLabels.firstWhere((String s) => s.startsWith('-'));

          final int elapsedSec = _parseMmSs(elapsedText);
          final int remainingSec = _parseMmSs(remainingText.substring(1));
          expect(
            elapsedSec + remainingSec,
            10,
            reason: 'At ${ms}ms elapsed ($elapsedText) + remaining ($remainingText) must equal 10s',
          );
        }

        // Across 11 consecutive 100ms position updates, sibling top bar actions never rebuilt!
        expect(topActionBuilds, baselineTopBuilds);

        await controller.dispose();
      },
    );

    testWidgets(
      'custom slot builders automatically track signal reads in isolated leaf SignalBuilders',
      (WidgetTester tester) async {
        final _TestPlayerBackend backend = _TestPlayerBackend();
        final VideoPlayerController controller = VideoPlayerController(
          backend: backend,
          fullscreen: _NoopFullscreen(),
          brightness: _FixedBrightness(),
        );
        await controller.initialize();
        await controller.playNetwork('https://example.com/clip.mp4', enableCache: false);
        backend.emit(const PlayerEvent.duration(Duration(seconds: 20)));

        int customTopBuilds = 0;
        int customBottomBuilds = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 360,
                child: VideoPlayer(
                  controller: controller,
                  autoHideDelay: Duration.zero,
                  topBarBuilder: (BuildContext context, VideoPlayerSlotContext slot) {
                    customTopBuilds++;
                    return Text('state:${slot.controller.playState.value.name}');
                  },
                  bottomScrubberBuilder: (BuildContext context, VideoPlayerSlotContext slot) {
                    customBottomBuilds++;
                    // Direct .value read WITHOUT manual SignalBuilder wrapper!
                    return Text('ms:${slot.controller.position.value.inMilliseconds}');
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('ms:0'), findsOneWidget);
        final int initialTopBuilds = customTopBuilds;
        final int initialBottomBuilds = customBottomBuilds;

        for (final int ms in <int>[100, 200, 300]) {
          backend.emit(PlayerEvent.position(Duration(milliseconds: ms)));
          await tester.pump();
          await tester.pump();
          expect(find.text('ms:$ms'), findsOneWidget);
        }

        expect(customBottomBuilds, greaterThan(initialBottomBuilds));
        expect(customTopBuilds, initialTopBuilds);

        await controller.dispose();
      },
    );

    testWidgets(
      'active scrubber drag cancelled by media duration reset restores auto-hide via onInteractEnd',
      (WidgetTester tester) async {
        final _TestPlayerBackend backend = _TestPlayerBackend();
        final VideoPlayerController controller = VideoPlayerController(
          backend: backend,
          fullscreen: _NoopFullscreen(),
          brightness: _FixedBrightness(),
        );
        await tester.runAsync(() async {
          await controller.initialize();
          await controller.playFile('/tmp/xhnvp_drag_a.mp4');
        });
        backend.emit(const PlayerEvent.duration(Duration(seconds: 20)));

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SizedBox(
                width: 640,
                height: 360,
                child: VideoPlayer(
                  controller: controller,
                  title: const Text('Episode 1'),
                  autoHideDelay: const Duration(seconds: 2),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Start dragging the scrubber without lifting the pointer (onInteractStart pauses auto-hide).
        final Finder sliderFinder = find.byKey(const ValueKey<String>('video_player_scrubber'));
        final TestGesture dragGesture = await tester.startGesture(tester.getCenter(sliderFinder));
        await dragGesture.moveBy(const Offset(60, 0));
        await tester.pump();

        // While dragging, waiting past autoHideDelay keeps chrome visible.
        await tester.pump(const Duration(seconds: 3));
        expect(find.byKey(const ValueKey<String>('controls_visible')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('controls_hidden')), findsNothing);

        // Switch media while the drag is still active: reset() sets duration to Duration.zero,
        // which cancels _dragValue and invokes onInteractEnd() to re-arm the auto-hide timer.
        await tester.runAsync(() => controller.playFile('/tmp/xhnvp_drag_b.mp4'));
        backend.emit(const PlayerEvent.duration(Duration(seconds: 15)));
        await tester.pump();
        await dragGesture.cancel();
        await tester.pump();

        // Advancing past autoHideDelay + fadeDuration hides chrome instead of staying stuck!
        await tester.pump(const Duration(seconds: 3));
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.byKey(const ValueKey<String>('controls_hidden')), findsOneWidget);
        expect(find.byKey(const ValueKey<String>('controls_visible')), findsNothing);

        await tester.runAsync(() => controller.dispose());
      },
    );
  });

  group('Replay anti-snapback & LivePhotoPlayer async lifecycle race regressions', () {
    const List<int> kValid1x1Png = <int>[
      0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, //
      0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
      0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
      0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
      0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
      0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
      0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
      0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
      0x42, 0x60, 0x82,
    ];

    late Directory tempDir;
    late File mediaFile;
    late File stillImageFile;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('xhnvp-replay-live-reg-');
      mediaFile = File('${tempDir.path}/clip.mp4');
      stillImageFile = File('${tempDir.path}/still.png');
      await mediaFile.writeAsBytes(List<int>.filled(64, 7), flush: true);
      await stillImageFile.writeAsBytes(kValid1x1Png, flush: true);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('completed replay play() arms Duration.zero settle guard and blocks stale tail position ticks', () async {
      final DateTime now = DateTime.utc(2027, 1, 1, 12, 0, 0);
      final _TestPlayerBackend backend = _TestPlayerBackend(autoEmitSeekPosition: false);
      final VideoPlayerController controller = VideoPlayerController(
        backend: backend,
        fullscreen: _NoopFullscreen(),
        brightness: _FixedBrightness(),
        clock: () => now,
      );
      await controller.initialize();
      await controller.playFile(mediaFile.path);

      backend.emit(const PlayerEvent.duration(Duration(seconds: 30)));
      backend.emit(const PlayerEvent.position(Duration(seconds: 30)));
      backend.emit(const PlayerEvent.completed());
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.completed);
      expect(controller.position.value, const Duration(seconds: 30));

      // Trigger replay from completed state.
      await controller.play();
      expect(controller.position.value, Duration.zero);
      expect(controller.playState.value, PlayState.playing);

      // Stale in-flight 10Hz tail tick at 29.9s arrives before native seek(0) settles -> dropped!
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 29900)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, Duration.zero);

      // Fresh post-rewind 100ms tick settles within tolerance and advances position smoothly.
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 100)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(milliseconds: 100));

      await controller.dispose();
    });

    test('looping PlayerCompletedEvent arms Duration.zero settle guard and blocks stale tail position ticks', () async {
      final DateTime now = DateTime.utc(2027, 1, 1, 12, 5, 0);
      final _TestPlayerBackend backend = _TestPlayerBackend(autoEmitSeekPosition: false);
      final VideoPlayerController controller = VideoPlayerController(
        backend: backend,
        fullscreen: _NoopFullscreen(),
        brightness: _FixedBrightness(),
        clock: () => now,
      );
      await controller.initialize();
      controller.setLooping(true);
      await controller.playFile(mediaFile.path);

      backend.emit(const PlayerEvent.duration(Duration(seconds: 30)));
      backend.emit(const PlayerEvent.position(Duration(seconds: 30)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(seconds: 30));

      // Native emits completed while isLooping == true.
      backend.emit(const PlayerEvent.completed());
      await Future<void>.delayed(Duration.zero);
      expect(controller.playState.value, PlayState.playing);
      expect(controller.position.value, Duration.zero);

      // Stale tail tick at 29.9s MUST NOT snap the loop progress bar back to 29.9s!
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 29900)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, Duration.zero);

      // Post-rewind tick at 100ms advances position cleanly.
      backend.emit(const PlayerEvent.position(Duration(milliseconds: 100)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.position.value, const Duration(milliseconds: 100));

      await controller.dispose();
    });

    testWidgets(
      'LivePhotoPlayer unmounted or preempted while auto-controller initialize() is in flight throws zero SignalsError',
      (WidgetTester tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.linux;
        final Directory localTempDir = await tester.runAsync(
          () => Directory.systemTemp.createTemp('xhnvp-live-widget-'),
        ) as Directory;
        final File localMediaFile = File('${localTempDir.path}/clip.mp4');
        final File localStillFile = File('${localTempDir.path}/still.png');
        await tester.runAsync(() async {
          await localMediaFile.writeAsBytes(List<int>.filled(64, 7), flush: true);
          await localStillFile.writeAsBytes(kValid1x1Png, flush: true);
        });

        final VideoPlayerHostBridge previousBridge = VideoPlayerHostBridge.instance;
        final _DelayedCreateHostBridge delayedBridge = _DelayedCreateHostBridge();
        VideoPlayerHostBridge.instance = delayedBridge;

        try {
          final LivePhotoSource pairedSource = LivePhotoSource.paired(
            image: VideoSource.file(localStillFile.path),
            video: VideoSource.file(localMediaFile.path),
          );

          // 1. Mount LivePhotoPlayer in autoPlayOnce + initiallyMuted=true so _ensureControllerReady()
          // suspends at `await ctrl.initialize()`, and would read `_isMuted.peek()` upon resume.
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: SizedBox(
                  width: 240,
                  height: 320,
                  child: LivePhotoPlayer(
                    source: pairedSource,
                    playMode: LivePhotoPlayMode.autoPlayOnce,
                    initiallyMuted: true,
                  ),
                ),
              ),
            ),
          );

          await tester.runAsync(() async {
            for (int i = 0; i < 40 && delayedBridge.pendingCreates.isEmpty; i++) {
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
          });
          await tester.pump();
          expect(delayedBridge.pendingCreates, hasLength(1));

          // Unmount LivePhotoPlayer while `await ctrl.initialize()` is still pending!
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.runAsync(() async {
            delayedBridge.pendingCreates.removeAt(0).complete(1);
            await Future<void>.delayed(const Duration(milliseconds: 20));
          });
          await tester.pump();

          expect(tester.takeException(), isNull);
          expect(PlaybackSession.hasActiveNativeSession, isFalse);

          // 2. Verify preemption race: Player 1 is awaiting initialize() when Player 2 preempts it.
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Column(
                  children: <Widget>[
                    SizedBox(
                      width: 200,
                      height: 160,
                      child: LivePhotoPlayer(
                        key: const ValueKey<String>('lp_1'),
                        source: pairedSource,
                        playMode: LivePhotoPlayMode.autoPlayOnce,
                        initiallyMuted: true,
                      ),
                    ),
                    SizedBox(
                      width: 200,
                      height: 160,
                      child: LivePhotoPlayer(
                        key: const ValueKey<String>('lp_2'),
                        source: pairedSource,
                        playMode: LivePhotoPlayMode.tap,
                        initiallyMuted: true,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );

          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 40));
          });
          await tester.pump();
          expect(delayedBridge.pendingCreates, hasLength(1));

          // Tap Player 2 so it preempts Player 1 while Player 1's create() is still suspended.
          await tester.tap(find.byKey(const ValueKey<String>('lp_2')));
          await tester.pump();
          expect(delayedBridge.pendingCreates, hasLength(2));

          // Complete Player 1's stale create(), then Player 2's active create().
          delayedBridge.pendingCreates.removeAt(0).complete(1);
          await tester.pump();
          delayedBridge.pendingCreates.removeAt(0).complete(1);
          await tester.pump();
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 40));
          });
          await tester.pump();

          expect(tester.takeException(), isNull);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            await Future<void>.delayed(const Duration(milliseconds: 40));
          });
          await tester.pump();
          expect(tester.takeException(), isNull);
          expect(PlaybackSession.hasActiveNativeSession, isFalse);
        } finally {
          debugDefaultTargetPlatformOverride = null;
          delayedBridge.close();
          VideoPlayerHostBridge.instance = previousBridge;
          await tester.runAsync(() async {
            if (await localTempDir.exists()) {
              await localTempDir.delete(recursive: true);
            }
          });
        }
      },
    );
  });

  group('Native Assets & Apple FFI contract consistency', () {
    const String expectedAssetName = 'src/pigeon/player_api.g.ffi.dart';
    const String expectedAssetId =
        'package:xue_hua_navite_video_player/src/pigeon/player_api.g.ffi.dart';
    const String expectedDylibFileName = 'xue_hua_navite_video_player_objc_gen.dylib';
    const String legacyDylibAssetId =
        'package:xue_hua_navite_video_player/xue_hua_navite_video_player_objc_gen.dylib';

    test(
      'hook/build.dart, player_api.g.ffi.dart, and Pigeon tooling lock identical FFI CodeAsset ID',
      () {
        final String hookSource = File('hook/build.dart').readAsStringSync();
        expect(hookSource, contains("'$expectedAssetName'"));
        expect(hookSource, contains("'$expectedDylibFileName'"));
        expect(hookSource, contains('name: _ffiAssetName'));
        expect(hookSource, contains("'-Wl,-encryptable'"));
        expect(hookSource, isNot(contains('if (targetOS == OS.iOS) \'-Wl,-encryptable\'')));
        expect(hookSource, isNot(contains('-undefined')));
        expect(hookSource, contains("'--find'"));
        // Must register exactly one CodeAsset so Apple bundler does not duplicate frameworks.
        expect('output.assets.code.add('.allMatches(hookSource).length, 1);

        final String ffiDartHeader = File('lib/src/pigeon/player_api.g.ffi.dart')
            .readAsLinesSync()
            .take(25)
            .join('\n');
        expect(
          RegExp(
            "@ffi\\.DefaultAsset\\(\\s*'${RegExp.escape(expectedAssetId)}',?\\s*\\)\\r?\\nlibrary;",
          ).hasMatch(ffiDartHeader),
          isTrue,
        );
        expect(ffiDartHeader, isNot(contains(legacyDylibAssetId)));

        final String generatorSource = File('tool/generate_pigeon.dart').readAsStringSync();
        expect(generatorSource, contains("'$expectedAssetId'"));
        expect(generatorSource, isNot(contains(legacyDylibAssetId)));

        final String ffigenConfigSource = File('tool/pigeon/player_api_ffigen_config.dart')
            .readAsStringSync();
        expect(ffigenConfigSource, contains("assetId: '$expectedAssetId'"));
        expect(ffigenConfigSource, isNot(contains(legacyDylibAssetId)));
      },
    );

    test(
      'iOS and macOS _objc_gen sources are byte-identical with zero residual .o object files',
      () {
        final Directory iosObjcGenDir = Directory(
          'ios/xue_hua_navite_video_player/Sources/xue_hua_navite_video_player_objc_gen',
        );
        final Directory macosObjcGenDir = Directory(
          'macos/xue_hua_navite_video_player/Sources/xue_hua_navite_video_player_objc_gen',
        );
        expect(iosObjcGenDir.existsSync(), isTrue);
        expect(macosObjcGenDir.existsSync(), isTrue);

        for (final Directory dir in <Directory>[iosObjcGenDir, macosObjcGenDir]) {
          final List<FileSystemEntity> strayObjects = dir
              .listSync(recursive: true)
              .where((FileSystemEntity e) => e.path.endsWith('.o'))
              .toList();
          expect(strayObjects, isEmpty, reason: 'Residual .o found in ${dir.path}');
        }

        for (final String fileName in <String>['PlayerApi.g.m', 'xue_hua_navite_video_player.h']) {
          final File iosFile = File('${iosObjcGenDir.path}/$fileName');
          final File macosFile = File('${macosObjcGenDir.path}/$fileName');
          expect(iosFile.existsSync(), isTrue);
          expect(macosFile.existsSync(), isTrue);
          expect(
            macosFile.readAsBytesSync(),
            equals(iosFile.readAsBytesSync()),
            reason: 'iOS and macOS _objc_gen/$fileName must remain byte-identical',
          );
        }

        final String pubignore = File('.pubignore').readAsStringSync();
        expect(pubignore, contains('**/*_objc_gen/*.o'));
        expect(pubignore, contains('**/.gradle/'));
        expect(pubignore, contains('example/build/'));
      },
    );
  });
}

int _parseMmSs(String value) {
  final List<String> parts = value.split(':');
  return int.parse(parts[0]) * 60 + int.parse(parts[1]);
}

class _TestPlayerBackend implements PlayerBackend {
  _TestPlayerBackend({this.onOpenCallback, this.autoEmitSeekPosition = true});

  final void Function(_TestPlayerBackend self)? onOpenCallback;
  final bool autoEmitSeekPosition;
  final StreamController<PlayerEvent> _events = StreamController<PlayerEvent>.broadcast();
  final FlutterSignal<int?> _textureId = signal<int?>(null);

  @override
  FlutterReadonlySignal<int?> get textureId => _textureId;

  @override
  Stream<PlayerEvent> get events => _events.stream;

  @override
  Future<int> create() async {
    _textureId.value = 1;
    return 1;
  }

  @override
  Future<void> open(
    String url, {
    String? castUrl,
    String? cacheKey,
    Map<String, String>? headers,
    bool? enableCache,
  }) async {
    onOpenCallback?.call(this);
  }

  @override
  Future<void> play() async {
    emit(const PlayerEvent.playing(true));
  }

  @override
  Future<void> pause() async {
    emit(const PlayerEvent.playing(false));
  }

  @override
  Future<void> seek(int positionMs) async {
    if (autoEmitSeekPosition) {
      emit(PlayerEvent.position(Duration(milliseconds: positionMs)));
    }
  }

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setAspectRatioMode(AspectRatioMode mode) async {}

  @override
  Future<void> setVideoViewSize({
    required double width,
    required double height,
    required double devicePixelRatio,
  }) async {}

  @override
  Future<void> showCastPicker() async {}

  @override
  Future<void> stopCasting() async {}

  @override
  Future<void> dispose() async {
    _textureId.value = null;
  }

  @override
  Future<NaviteFile> takeSnapshot({String? savePath}) async {
    throw UnsupportedError('not used');
  }

  void emit(PlayerEvent event) {
    if (!_events.isClosed) {
      _events.add(event);
    }
  }
}

class _NoopFullscreen implements FullscreenCoordinator {
  final StreamController<bool> _external = StreamController<bool>.broadcast();

  @override
  Stream<bool> get externalChanges => _external.stream;

  @override
  Future<void> enter({required bool landscapeVideo}) async {}

  @override
  Future<void> exit() async {}

  @override
  Future<void> setOrientationLocked({
    required bool locked,
    required bool landscapeVideo,
    DeviceOrientation? lockedOrientation,
  }) async {}

  @override
  void dispose() {
    unawaited(_external.close());
  }
}

class _FixedBrightness implements BrightnessController {
  @override
  Future<double> get current async => 1.0;

  @override
  Future<void> setBrightness(double value) async {}
}

class _FakeHostBridge implements VideoPlayerHostBridge {
  int nextTextureId = 1;
  final StreamController<PlayerEventData> _events = StreamController<PlayerEventData>.broadcast();

  void emit(PlayerEventData event) {
    if (!_events.isClosed) {
      _events.add(event);
    }
  }

  void close() {
    unawaited(_events.close());
  }

  @override
  Stream<PlayerEventData> get events => _events.stream;

  @override
  Future<int> create() async => nextTextureId;

  @override
  Future<void> setAspectRatioMode(NativeAspectRatioMode mode) async {}

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeOrientationPlatform extends PlayerOrientationPlatform {
  final StreamController<OrientationSensorEvent> _stream =
      StreamController<OrientationSensorEvent>.broadcast();

  @override
  bool get usesCssFallbackRotation => false;

  @override
  Stream<OrientationSensorEvent> get physicalOrientationStream => _stream.stream;

  @override
  Future<void> setTargetOrientation(DevicePhysicalOrientation orientation) async {}

  @override
  Future<DevicePhysicalOrientation> getCurrentOrientation() async =>
      DevicePhysicalOrientation.portraitUp;

  @override
  Future<void> startSensorListening() async {}

  @override
  Future<void> stopSensorListening() async {}

  @override
  Future<void> setImmersiveFullscreen(bool enabled) async {}

  @override
  void dispose() {
    if (!_stream.isClosed) {
      unawaited(_stream.close());
    }
  }
}

class _DelayedCreateHostBridge implements VideoPlayerHostBridge {
  final List<Completer<int>> pendingCreates = <Completer<int>>[];
  final StreamController<PlayerEventData> _events = StreamController<PlayerEventData>.broadcast();

  void close() {
    for (final Completer<int> c in pendingCreates) {
      if (!c.isCompleted) {
        c.complete(0);
      }
    }
    pendingCreates.clear();
    unawaited(_events.close());
  }

  @override
  Stream<PlayerEventData> get events => _events.stream;

  @override
  Stream<bool> get fullscreenEvents => const Stream<bool>.empty();

  @override
  Stream<CacheProgressData> get cacheProgressEvents => const Stream<CacheProgressData>.empty();

  @override
  Future<int> create() {
    final Completer<int> completer = Completer<int>();
    pendingCreates.add(completer);
    return completer.future;
  }

  @override
  Future<void> open(OpenMediaRequest request) async {}

  @override
  Future<void> play() async {}

  @override
  Future<void> pause() async {}

  @override
  Future<void> seek(int positionMs) async {}

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setSpeed(double speed) async {}

  @override
  Future<void> setAspectRatioMode(NativeAspectRatioMode mode) async {}

  @override
  Future<void> setVideoViewSize(double width, double height, double devicePixelRatio) async {}

  @override
  Future<double> getBrightness() async => 0.8;

  @override
  Future<void> setBrightness(double value) async {}

  @override
  Future<List<CoverFrameData>> extractCovers(CoverExtractRequest request) async =>
      const <CoverFrameData>[];

  @override
  Future<void> pinCacheKey(String cacheKey) async {}

  @override
  Future<void> unpinCacheKey(String cacheKey) async {}

  @override
  Future<void> dispose() async {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
