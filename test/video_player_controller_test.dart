import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:signals_flutter/signals_flutter.dart';
import 'package:xue_hua_navite_video_player/src/bridge/video_player_host_bridge.dart';
import 'package:xue_hua_navite_video_player/src/data/enums/aspect_ratio_mode.dart';
import 'package:xue_hua_navite_video_player/src/data/enums/cast_state.dart';
import 'package:xue_hua_navite_video_player/src/data/enums/play_state.dart';
import 'package:xue_hua_navite_video_player/src/data/enums/skip_second_type.dart';
import 'package:xue_hua_navite_video_player/src/data/models/navite_file.dart';
import 'package:xue_hua_navite_video_player/src/pigeon/player_api.g.dart';
import 'package:xue_hua_navite_video_player/src/player/brightness_controller.dart';
import 'package:xue_hua_navite_video_player/src/player/channel_player_backend.dart';
import 'package:xue_hua_navite_video_player/src/player/fullscreen_coordinator.dart';
import 'package:xue_hua_navite_video_player/src/player/local_cast_http_server.dart';
import 'package:xue_hua_navite_video_player/src/player/playback_session.dart';
import 'package:xue_hua_navite_video_player/src/player/player_backend.dart';
import 'package:xue_hua_navite_video_player/src/player/player_event.dart';
import 'package:xue_hua_navite_video_player/src/player/video_player_controller.dart';
import 'package:xue_hua_navite_video_player/src/ui/video_player.dart';
import 'package:xue_hua_navite_video_player/src/utils/mime_detector.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('VideoPlayerController', () {
    late Directory tempDir;
    late File mediaFile;
    late File mediaFileB;

    setUp(() async {
      tempDir = await Directory.systemTemp.createTemp('fcvp-controller-test-');
      mediaFile = File('${tempDir.path}/sample.mp4');
      mediaFileB = File('${tempDir.path}/sample-b.mp4');
      await mediaFile.writeAsBytes(List<int>.filled(32, 7), flush: true);
      await mediaFileB.writeAsBytes(List<int>.filled(32, 9), flush: true);
    });

    tearDown(() async {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    });

    test('openFile leaves loading when duration arrives before playing', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.openFile(mediaFile.path);

      expect(controller.playState.value, PlayState.loading);

      backend.emit(const PlayerEvent.duration(Duration(seconds: 5)));
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.paused);
      expect(controller.duration.value, const Duration(seconds: 5));
      expect(controller.isBuffering.value, isFalse);

      await controller.dispose();
    });

    test('openFile leaves loading when video size arrives before duration', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.openFile(mediaFile.path);

      expect(controller.playState.value, PlayState.loading);

      backend.emit(const PlayerEvent.videoSize(Size(640, 360), 0));
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.paused);
      expect(controller.videoSize.value, const Size(640, 360));

      await controller.dispose();
    });

    test('playFile opens and starts playback', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.playFile(mediaFile.path);

      await Future<void>.delayed(Duration.zero);
      expect(controller.playState.value, PlayState.playing);

      backend.emit(const PlayerEvent.duration(Duration(seconds: 8)));
      backend.emit(const PlayerEvent.position(Duration(seconds: 2)));
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.playing);
      expect(controller.duration.value, const Duration(seconds: 8));
      expect(controller.position.value, const Duration(seconds: 2));

      await controller.dispose();
    });

    test('keeps stopped state when the native player later reports paused', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.playFile(mediaFile.path);

      backend.emit(const PlayerEvent.duration(Duration(seconds: 6)));
      backend.emit(const PlayerEvent.playing(true));
      backend.emit(const PlayerEvent.position(Duration(seconds: 1)));
      await Future<void>.delayed(Duration.zero);

      await controller.stop();
      backend.emit(const PlayerEvent.playing(false));
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.stopped);

      await controller.dispose();
    });

    test('keeps playing while buffering even if native reports playing=false', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.playFile(mediaFile.path);
      backend.emit(const PlayerEvent.duration(Duration(seconds: 10)));
      backend.emit(const PlayerEvent.playing(true));
      await Future<void>.delayed(Duration.zero);
      expect(controller.playState.value, PlayState.playing);

      backend.emit(const PlayerEvent.buffering(true));
      backend.emit(const PlayerEvent.playing(false));
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.playing);
      expect(controller.isBuffering.value, isTrue);

      await controller.dispose();
    });

    test('completed is distinct from stop and replay seeks to zero', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.playFile(mediaFile.path);
      backend.emit(const PlayerEvent.duration(Duration(seconds: 4)));
      backend.emit(const PlayerEvent.playing(true));
      backend.emit(const PlayerEvent.position(Duration(seconds: 4)));
      await Future<void>.delayed(Duration.zero);

      backend.emit(const PlayerEvent.completed());
      await Future<void>.delayed(Duration.zero);
      expect(controller.playState.value, PlayState.completed);

      await controller.play();
      expect(backend.lastSeekMs, 0);
      expect(controller.position.value, Duration.zero);

      await controller.dispose();
    });

    test('concurrent openSource keeps the later URL', () async {
      final backend = _FakePlayerBackend(openDelay: const Duration(milliseconds: 40));
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      final first = controller.openFile(mediaFile.path);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final second = controller.openFile(mediaFileB.path);
      await Future.wait([first, second]);

      expect(backend.lastOpenedUrl, contains('sample-b.mp4'));
      expect(controller.currentUrl.value, contains('sample-b.mp4'));

      await controller.dispose();
    });

    test('re-applies volume and speed after open', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.setVolume(0.25);
      await controller.setSpeed(1.5);
      await controller.openFile(mediaFile.path);

      expect(backend.lastVolume, closeTo(0.25, 0.001));
      expect(backend.lastSpeed, closeTo(1.5, 0.001));

      await controller.dispose();
    });

    test('dispose then recreate still receives events', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.dispose();

      final controller2 = VideoPlayerController(backend: backend);
      await controller2.initialize();
      await controller2.openFile(mediaFile.path);
      backend.emit(const PlayerEvent.duration(Duration(seconds: 3)));
      await Future<void>.delayed(Duration.zero);

      expect(controller2.playState.value, PlayState.paused);
      expect(controller2.duration.value, const Duration(seconds: 3));

      await controller2.dispose();
    });

    test('setMuted / toggleMuted restores prior volume', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);
      await controller.initialize();
      await controller.setVolume(0.4);
      await controller.setMuted(true);
      expect(controller.muted.value, isTrue);
      expect(backend.lastVolume, 0.0);
      await controller.toggleMuted();
      expect(controller.muted.value, isFalse);
      expect(controller.volume.value, 0.4);
      await controller.dispose();
    });

    test('setSkipSecondType and seekForward / seekBackward', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);
      await controller.initialize();
      await controller.playFile(mediaFile.path);
      backend.emit(const PlayerEvent.duration(Duration(seconds: 60)));
      backend.emit(const PlayerEvent.position(Duration(seconds: 20)));
      await Future<void>.delayed(Duration.zero);

      controller.setSkipSecondType(SkipSecondType.second5);
      expect(controller.skipSecondType.value, SkipSecondType.second5);
      await controller.seekForward();
      expect(backend.lastSeekMs, 25000);
      await controller.seekBackward();
      expect(backend.lastSeekMs, 20000);
      await controller.dispose();
    });

    test('setAspectRatioMode forwards to backend', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);
      await controller.initialize();
      expect(backend.lastAspectRatioMode, AspectRatioMode.fit);
      await controller.setAspectRatioMode(AspectRatioMode.fill);
      expect(controller.aspectRatioMode.value, AspectRatioMode.fill);
      expect(backend.lastAspectRatioMode, AspectRatioMode.fill);
      await controller.dispose();
    });

    test('setVideoViewSize forwards to backend', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);
      await controller.initialize();
      await controller.setVideoViewSize(width: 320, height: 180, devicePixelRatio: 2);
      expect(backend.lastViewWidth, 320);
      expect(backend.lastViewHeight, 180);
      expect(backend.lastViewDpr, 2);
      await controller.dispose();
    });

    test('enterFullscreen / exitFullscreen / toggleFullscreen', () async {
      final backend = _FakePlayerBackend();
      final fs = _FakeFullscreen();
      final controller = VideoPlayerController(backend: backend, fullscreen: fs);
      await controller.initialize();
      backend.emit(const PlayerEvent.videoSize(Size(1920, 1080), 0));
      await Future<void>.delayed(Duration.zero);

      await controller.enterFullscreen();
      expect(controller.isFullscreen.value, isTrue);
      expect(fs.entered, isTrue);
      expect(fs.lastLandscape, isTrue);

      await controller.exitFullscreen();
      expect(controller.isFullscreen.value, isFalse);
      expect(fs.entered, isFalse);

      await controller.toggleFullscreen();
      expect(controller.isFullscreen.value, isTrue);
      await controller.dispose();
    });

    test('external fullscreen exit clears isFullscreen without calling exit', () async {
      final backend = _FakePlayerBackend();
      final fs = _FakeFullscreen();
      final controller = VideoPlayerController(backend: backend, fullscreen: fs);
      await controller.initialize();

      await controller.enterFullscreen();
      expect(controller.isFullscreen.value, isTrue);
      expect(fs.exitCount, 0);

      fs.external.add(false);
      await Future<void>.delayed(Duration.zero);

      expect(controller.isFullscreen.value, isFalse);
      expect(fs.exitCount, 0);
      await controller.dispose();
    });

    test('events emitted during create() before any open leave the session idle', () async {
      // Native players (e.g. mpv's initial `pause=no` notification) may emit
      // state during create(); with no source opened yet the session must
      // stay idle instead of reporting playing.
      final backend = _EmitOnCreateBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.idle);

      await controller.dispose();
    });

    test('zero duration (live) still leaves loading', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      await controller.openFile(mediaFile.path);
      backend.emit(const PlayerEvent.duration(Duration.zero));
      await Future<void>.delayed(Duration.zero);

      expect(controller.playState.value, PlayState.paused);
      expect(controller.duration.value, Duration.zero);

      await controller.dispose();
    });

    test('stale events from a superseded open are ignored', () async {
      final backend = _FakePlayerBackend(openDelay: const Duration(milliseconds: 40));
      final controller = VideoPlayerController(backend: backend);

      await controller.initialize();
      final first = controller.openFile(mediaFile.path);
      await Future<void>.delayed(const Duration(milliseconds: 5));
      final second = controller.openFile(mediaFileB.path);

      backend.emit(const PlayerEvent.duration(Duration(seconds: 99)));
      await Future.wait([first, second]);
      await Future<void>.delayed(Duration.zero);

      expect(controller.duration.value, Duration.zero);

      backend.emit(const PlayerEvent.duration(Duration(seconds: 3)));
      await Future<void>.delayed(Duration.zero);
      expect(controller.duration.value, const Duration(seconds: 3));

      await controller.dispose();
    });

    test('ready fallback leaves loading when no metadata arrives', () async {
      final previous = PlaybackSession.readyFallbackDelay;
      PlaybackSession.readyFallbackDelay = const Duration(milliseconds: 20);
      addTearDown(() => PlaybackSession.readyFallbackDelay = previous);

      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);
      await controller.initialize();
      await controller.openFile(mediaFile.path);
      expect(controller.playState.value, PlayState.loading);

      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(controller.playState.value, PlayState.paused);

      await controller.dispose();
    });

    test('setBrightness updates signal via BrightnessController', () async {
      final backend = _FakePlayerBackend();
      final brightness = _FakeBrightness();
      final controller = VideoPlayerController(backend: backend, brightness: brightness);
      await controller.initialize();
      await controller.setBrightness(0.35);
      expect(controller.brightness.value, 0.35);
      expect(brightness.value, 0.35);
      await controller.dispose();
    });

    test('castState transitions and preserves cast session across openSource', () async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend);
      await controller.initialize();

      expect(controller.castState.value, CastState.unavailable);
      expect(controller.isCastSupported.value, isFalse);
      expect(controller.isCasting.value, isFalse);

      // Cast capability reported before any openSource call.
      backend.emit(const PlayerEvent.castState(CastState.notConnected));
      await Future<void>.delayed(Duration.zero);
      expect(controller.castState.value, CastState.notConnected);
      expect(controller.isCastSupported.value, isTrue);
      expect(controller.isCasting.value, isFalse);

      await controller.showCastPicker();
      expect(backend.showCastPickerCount, 1);

      backend.emit(const PlayerEvent.castState(CastState.connecting, deviceName: '客厅 Apple TV'));
      await Future<void>.delayed(Duration.zero);
      expect(controller.castState.value, CastState.connecting);
      expect(controller.isCasting.value, isTrue);
      expect(controller.castDeviceName.value, '客厅 Apple TV');

      backend.emit(const PlayerEvent.castState(CastState.connected, deviceName: '客厅 Apple TV'));
      await Future<void>.delayed(Duration.zero);
      expect(controller.castState.value, CastState.connected);
      expect(controller.isCasting.value, isTrue);
      expect(controller.castDeviceName.value, '客厅 Apple TV');

      // Switching episodes while casting must preserve castState & castDeviceName.
      await controller.playNetwork('https://example.com/episode-2.mp4');
      expect(controller.castState.value, CastState.connected);
      expect(controller.castDeviceName.value, '客厅 Apple TV');

      await controller.stopCasting();
      expect(backend.stopCastingCount, 1);

      backend.emit(const PlayerEvent.castState(CastState.notConnected));
      await Future<void>.delayed(Duration.zero);
      expect(controller.castState.value, CastState.notConnected);
      expect(controller.isCasting.value, isFalse);
      expect(controller.castDeviceName.value, isNull);

      await controller.dispose();
    });

    test('LocalCastHttpServer serves full and byte-range requests for local files', () async {
      final bytes = List<int>.generate(64, (i) => i);
      await mediaFile.writeAsBytes(bytes, flush: true);

      final castServer = LocalCastHttpServer(
        bindAddress: InternetAddress.loopbackIPv4,
        overrideHostIp: '127.0.0.1',
      );
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(backend: backend, localCastServer: castServer);

      await controller.initialize();
      await controller.openFile(mediaFile.path);

      final castUrl = backend.lastCastUrl;
      expect(castUrl, isNotNull);
      expect(castUrl, startsWith('http://127.0.0.1:'));

      // TestWidgetsFlutterBinding installs an HttpOverrides that returns 400 for
      // every request. Clear it so we hit the real LocalCastHttpServer.
      final HttpOverrides? previousOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final client = HttpClient();
      try {
        // 1. Full GET request
        final fullReq = await client.getUrl(Uri.parse(castUrl!));
        final fullRes = await fullReq.close();
        expect(fullRes.statusCode, HttpStatus.ok);
        expect(fullRes.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
        final fullBody = await fullRes.expand((chunk) => chunk).toList();
        expect(fullBody, bytes);

        // 2. Partial Range GET request (bytes=10-25)
        final rangeReq = await client.getUrl(Uri.parse(castUrl));
        rangeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=10-25');
        final rangeRes = await rangeReq.close();
        expect(rangeRes.statusCode, HttpStatus.partialContent);
        expect(rangeRes.headers.value(HttpHeaders.contentRangeHeader), 'bytes 10-25/64');
        final rangeBody = await rangeRes.expand((chunk) => chunk).toList();
        expect(rangeBody, bytes.sublist(10, 26));
      } finally {
        client.close(force: true);
        HttpOverrides.global = previousOverrides;
      }

      await controller.dispose();
    });

    test(
      'MimeDetector and openFile detect audio/video MIME types for local paths with special chars and data URIs',
      () async {
        expect(MimeDetector.detect('data:text/plain,hello;world'), 'text/plain');
        expect(MimeDetector.detect('data:audio/wav;base64,AAAA'), 'audio/wav');
        expect(MimeDetector.detect(r'C:\Music\[MV] 100% Track #1.mp3'), 'audio/mpeg');
        expect(MimeDetector.detect(r'file://C:\Music\[MV] 100% Track #1.mp3'), 'audio/mpeg');
        expect(MimeDetector.detect('/Users/demo/Videos/Episode [01] #final.mp4'), 'video/mp4');
        expect(
          MimeDetector.detect('file:///Users/demo/Videos/Episode [01] #final.mp4'),
          'video/mp4',
        );

        final mp3File = File('${tempDir.path}/[Live] 100% Track #1.mp3');
        final specialMp4File = File('${tempDir.path}/[Clip] 100% Video #1.mp4');
        await mp3File.writeAsBytes(List<int>.filled(16, 1), flush: true);
        await specialMp4File.writeAsBytes(List<int>.filled(32, 7), flush: true);

        final castServer = LocalCastHttpServer(
          bindAddress: InternetAddress.loopbackIPv4,
          overrideHostIp: '127.0.0.1',
        );
        final backend = _FakePlayerBackend();
        final controller = VideoPlayerController(backend: backend, localCastServer: castServer);
        await controller.initialize();

        await controller.openFile(mp3File.path);
        expect(controller.isAudio.value, isTrue);

        await controller.openFile(specialMp4File.path);
        expect(controller.isAudio.value, isFalse);
        final castUrl = backend.lastCastUrl;
        expect(castUrl, isNotNull);

        final HttpOverrides? previousOverrides = HttpOverrides.current;
        HttpOverrides.global = null;
        final client = HttpClient();
        try {
          final req = await client.getUrl(Uri.parse(castUrl!));
          final res = await req.close();
          expect(res.headers.contentType?.mimeType, 'video/mp4');
          await res.drain<void>();
        } finally {
          client.close(force: true);
          HttpOverrides.global = previousOverrides;
        }

        await controller.dispose();
      },
    );

    test(
      'exitFullscreen or dispose while enterFullscreen awaits brightness cancels native fullscreen entry',
      () async {
        // Case 1: exitFullscreen() runs while enterFullscreen() is awaiting brightness.current.
        final backend1 = _FakePlayerBackend();
        final fs1 = _FakeFullscreen();
        final brightness1 = _CompleterBrightness();
        final controller1 = VideoPlayerController(
          backend: backend1,
          fullscreen: fs1,
          brightness: brightness1,
        );
        await controller1.initialize();

        final hold1 = brightness1.holdNextRead();
        final enterFuture1 = controller1.enterFullscreen();
        await Future<void>.delayed(Duration.zero);
        expect(controller1.isFullscreen.value, isTrue);

        await controller1.exitFullscreen();
        expect(controller1.isFullscreen.value, isFalse);

        hold1.complete(0.6);
        await enterFuture1;

        expect(controller1.isFullscreen.value, isFalse);
        expect(fs1.entered, isFalse);
        expect(fs1.enterCount, 0);
        await controller1.dispose();

        // Case 2: dispose() runs while enterFullscreen() is awaiting brightness.current.
        final backend2 = _FakePlayerBackend();
        final fs2 = _FakeFullscreen();
        final brightness2 = _CompleterBrightness();
        final controller2 = VideoPlayerController(
          backend: backend2,
          fullscreen: fs2,
          brightness: brightness2,
        );
        await controller2.initialize();

        final hold2 = brightness2.holdNextRead();
        final enterFuture2 = controller2.enterFullscreen();
        await Future<void>.delayed(Duration.zero);
        await controller2.dispose();

        hold2.complete(0.6);
        await enterFuture2;

        expect(fs2.entered, isFalse);
        expect(fs2.enterCount, 0);
      },
    );

    test(
      'dispose while initialize awaits backend.create disposes the newly created backend',
      () async {
        final backend = _CompleterCreateBackend();
        final controller = VideoPlayerController(backend: backend);

        final initFuture = controller.initialize();
        await Future<void>.delayed(Duration.zero);

        final disposeFuture = controller.dispose();
        await Future<void>.delayed(Duration.zero);

        backend.createCompleter.complete(77);
        await Future.wait<void>(<Future<void>>[initFuture, disposeFuture]);

        expect(backend.activeNativeSession, isFalse);
        expect(backend.textureId.value, isNull);
      },
    );
  });

  group('ChannelBrightnessController', () {
    test('reads and writes via VideoPlayerHostBridge', () async {
      final bridge = _FakeBrightnessBridge(initialValue: 0.4);
      final brightness = ChannelBrightnessController(bridge: bridge);
      expect(await brightness.current, 0.4);
      await brightness.setBrightness(0.2);
      expect(bridge.lastSet, 0.2);
    });

    test('no-ops when the bridge is unimplemented', () async {
      final brightness = ChannelBrightnessController(bridge: _ThrowingBrightnessBridge());
      expect(await brightness.current, 1.0);
      await brightness.setBrightness(0.2);
    });
  });

  group('ChannelPlayerBackend.decodeEventForTest', () {
    test('accepts int payloads for position, duration, and buffered', () {
      final position = ChannelPlayerBackend.decodeEventForTest(
        PlayerEventData(kind: NativePlayerEventType.position, intValue: 1500),
      );
      expect(position, isA<PlayerPositionEvent>());
      expect((position as PlayerPositionEvent).position, const Duration(milliseconds: 1500));

      final duration = ChannelPlayerBackend.decodeEventForTest(
        PlayerEventData(kind: NativePlayerEventType.duration, intValue: 9000),
      );
      expect(duration, isA<PlayerDurationEvent>());

      final buffered = ChannelPlayerBackend.decodeEventForTest(
        PlayerEventData(kind: NativePlayerEventType.buffered, intValue: -50),
      );
      expect(buffered, isA<PlayerBufferedEvent>());
      expect((buffered as PlayerBufferedEvent).bufferedPosition, Duration.zero);
    });

    test('decodes castState payloads and normalizes videoSize rotation', () {
      final connected = ChannelPlayerBackend.decodeEventForTest(
        PlayerEventData(
          kind: NativePlayerEventType.castState,
          castState: NativeCastState.connected,
          castDeviceName: ' Living Room TV ',
        ),
      );
      expect(connected, isA<PlayerCastStateEvent>());
      final castEvent = connected as PlayerCastStateEvent;
      expect(castEvent.state, CastState.connected);
      expect(castEvent.deviceName, 'Living Room TV');

      final notConnected = ChannelPlayerBackend.decodeEventForTest(
        PlayerEventData(
          kind: NativePlayerEventType.castState,
          castState: NativeCastState.notConnected,
        ),
      );
      expect(notConnected, isA<PlayerCastStateEvent>());
      expect((notConnected as PlayerCastStateEvent).state, CastState.notConnected);

      final sized = ChannelPlayerBackend.decodeEventForTest(
        PlayerEventData(
          kind: NativePlayerEventType.videoSize,
          width: 1920,
          height: 1080,
          rotationDegrees: 450,
        ),
      );
      expect(sized, isA<PlayerVideoSizeEvent>());
      final sizeEvent = sized as PlayerVideoSizeEvent;
      expect(sizeEvent.size, const Size(1920, 1080));
      expect(sizeEvent.rotationDegrees, 90);
    });

    test('skips incomplete payloads instead of throwing', () {
      expect(
        ChannelPlayerBackend.decodeEventForTest(
          PlayerEventData(kind: NativePlayerEventType.playing),
        ),
        isNull,
      );
      expect(
        ChannelPlayerBackend.decodeEventForTest(
          PlayerEventData(kind: NativePlayerEventType.position),
        ),
        isNull,
      );
      expect(
        ChannelPlayerBackend.decodeEventForTest(
          PlayerEventData(kind: NativePlayerEventType.castState),
        ),
        isNull,
      );
    });
  });

  group('VideoPlayer casting UI', () {
    testWidgets('shows cast button when supported and casting overlay when connected', (
      WidgetTester tester,
    ) async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(
        backend: backend,
        fullscreen: _FakeFullscreen(),
        brightness: _FakeBrightness(),
      );
      await controller.initialize();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 640,
              height: 360,
              child: VideoPlayer(controller: controller, autoHideDelay: Duration.zero),
            ),
          ),
        ),
      );
      await tester.pump();

      // Initially unavailable -> cast button is hidden.
      expect(find.byKey(const ValueKey<String>('video_player_cast_button')), findsNothing);

      // Platform reports cast available (notConnected) -> cast button appears.
      backend.emit(const PlayerEvent.castState(CastState.notConnected));
      // SignalBuilder rebuilds on the next frame after the castState signal flips.
      await tester.pump();
      await tester.pump();
      final castBtn = find.byKey(const ValueKey<String>('video_player_cast_button'));
      expect(castBtn, findsOneWidget);

      await tester.tap(castBtn);
      await tester.pump();
      expect(backend.showCastPickerCount, 1);

      // Platform transitions to connected -> casting overlay & quick actions appear.
      backend.emit(const PlayerEvent.castState(CastState.connected, deviceName: '客厅电视'));
      await tester.pump();

      expect(find.text('正在投屏至「客厅电视」'), findsOneWidget);
      final switchBtn = find.byKey(const ValueKey<String>('video_player_cast_switch_button'));
      final stopBtn = find.byKey(const ValueKey<String>('video_player_cast_stop_button'));
      expect(switchBtn, findsOneWidget);
      expect(stopBtn, findsOneWidget);

      await tester.tap(switchBtn);
      await tester.pump();
      expect(backend.showCastPickerCount, 2);

      await tester.tap(stopBtn);
      await tester.pump();
      expect(backend.stopCastingCount, 1);

      await controller.dispose();
    });
  });
}

class _EmitOnCreateBackend extends _FakePlayerBackend {
  @override
  Future<int> create() async {
    final id = await super.create();
    emit(const PlayerEvent.playing(true));
    return id;
  }
}

class _FakePlayerBackend implements PlayerBackend {
  _FakePlayerBackend({this.openDelay});

  final Duration? openDelay;
  final _controller = StreamController<PlayerEvent>.broadcast();
  final FlutterSignal<int?> _textureId = signal<int?>(null);

  String? lastOpenedUrl;
  String? lastCastUrl;
  String? lastCacheKey;
  Map<String, String>? lastHeaders;
  bool? lastEnableCache;
  double? lastVolume;
  double? lastSpeed;
  int? lastSeekMs;
  AspectRatioMode? lastAspectRatioMode;
  double? lastViewWidth;
  double? lastViewHeight;
  double? lastViewDpr;
  int showCastPickerCount = 0;
  int stopCastingCount = 0;

  @override
  FlutterSignal<int?> get textureId => _textureId;

  @override
  Stream<PlayerEvent> get events => _controller.stream;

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
    if (openDelay != null) {
      await Future<void>.delayed(openDelay!);
    }
    lastOpenedUrl = url;
    lastCastUrl = castUrl;
    lastCacheKey = cacheKey;
    lastHeaders = headers;
    lastEnableCache = enableCache;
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
    lastSeekMs = positionMs;
    emit(PlayerEvent.position(Duration(milliseconds: positionMs)));
  }

  @override
  Future<void> setVolume(double volume) async {
    lastVolume = volume;
  }

  @override
  Future<void> setSpeed(double speed) async {
    lastSpeed = speed;
  }

  @override
  Future<void> setAspectRatioMode(AspectRatioMode mode) async {
    lastAspectRatioMode = mode;
  }

  @override
  Future<void> setVideoViewSize({
    required double width,
    required double height,
    required double devicePixelRatio,
  }) async {
    lastViewWidth = width;
    lastViewHeight = height;
    lastViewDpr = devicePixelRatio;
  }

  @override
  Future<void> showCastPicker() async {
    showCastPickerCount++;
  }

  @override
  Future<void> stopCasting() async {
    stopCastingCount++;
  }

  @override
  Future<void> dispose() async {
    _textureId.value = null;
  }

  @override
  Future<NaviteFile> takeSnapshot({String? savePath}) async {
    throw UnsupportedError('not used in tests');
  }

  void emit(PlayerEvent event) {
    if (!_controller.isClosed) {
      _controller.add(event);
    }
  }
}

class _FakeFullscreen implements FullscreenCoordinator {
  bool entered = false;
  bool? lastLandscape;
  int enterCount = 0;
  int exitCount = 0;
  final StreamController<bool> external = StreamController<bool>.broadcast();

  @override
  Stream<bool> get externalChanges => external.stream;

  @override
  Future<void> enter({required bool landscapeVideo}) async {
    entered = true;
    enterCount++;
    lastLandscape = landscapeVideo;
  }

  @override
  Future<void> exit() async {
    entered = false;
    exitCount++;
  }

  @override
  Future<void> setOrientationLocked({
    required bool locked,
    required bool landscapeVideo,
    DeviceOrientation? lockedOrientation,
  }) async {}

  @override
  void dispose() {
    external.close();
  }
}

class _FakeBrightness implements BrightnessController {
  double value = 1.0;

  @override
  Future<double> get current async => value;

  @override
  Future<void> setBrightness(double v) async {
    value = v.clamp(0.0, 1.0);
  }
}

class _FakeBrightnessBridge implements VideoPlayerHostBridge {
  _FakeBrightnessBridge({this.initialValue = 1.0});

  final double initialValue;
  double? lastSet;

  @override
  Future<double> getBrightness() async => initialValue;

  @override
  Future<void> setBrightness(double value) async {
    lastSet = value;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ThrowingBrightnessBridge implements VideoPlayerHostBridge {
  @override
  Future<double> getBrightness() async => throw MissingPluginException('none');

  @override
  Future<void> setBrightness(double value) async => throw MissingPluginException('none');

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CompleterBrightness implements BrightnessController {
  Completer<double>? _pendingRead;
  double lastSet = 1.0;

  Completer<double> holdNextRead() {
    final c = Completer<double>();
    _pendingRead = c;
    return c;
  }

  @override
  Future<double> get current {
    final pending = _pendingRead;
    _pendingRead = null;
    if (pending != null) {
      return pending.future;
    }
    return Future<double>.value(1.0);
  }

  @override
  Future<void> setBrightness(double value) async {
    lastSet = value;
  }
}

class _CompleterCreateBackend extends _FakePlayerBackend {
  final Completer<int> createCompleter = Completer<int>();
  bool activeNativeSession = false;

  @override
  Future<int> create() async {
    final id = await createCompleter.future;
    activeNativeSession = true;
    textureId.value = id;
    return id;
  }

  @override
  Future<void> dispose() async {
    activeNativeSession = false;
    await super.dispose();
  }
}
