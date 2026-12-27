import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:signals_flutter/signals_flutter.dart';
import 'package:xue_hua_navite_video_player/src/cache/downloader/segmented_download_scheduler.dart';
import 'package:xue_hua_navite_video_player/src/cache/local_video_cache_server_io.dart';
import 'package:xue_hua_navite_video_player/src/cache/store/cache_entry_metadata.dart';
import 'package:xue_hua_navite_video_player/src/cache/store/cache_eviction_manager.dart';
import 'package:xue_hua_navite_video_player/src/cache/store/chunked_disk_store.dart';
import 'package:xue_hua_navite_video_player/src/cache/video_cache_manager.dart';
import 'package:xue_hua_navite_video_player/src/cache/video_cache_types.dart';
import 'package:xue_hua_navite_video_player/src/player/brightness_controller.dart';
import 'package:xue_hua_navite_video_player/src/player/fullscreen_coordinator.dart';
import 'package:xue_hua_navite_video_player/src/player/player_backend.dart';
import 'package:xue_hua_navite_video_player/src/player/player_event.dart';
import 'package:xue_hua_navite_video_player/src/ui/widgets/player_bottom_scrubber.dart';
import 'package:xue_hua_navite_video_player/src/utils/live_photo_extractor.dart';
import 'package:xue_hua_navite_video_player/xue_hua_navite_video_player.dart';

/// Deterministic synthetic MP4 byte generator.
Uint8List _generateMp4Payload(int totalBytes) {
  final header = <int>[
    0x00, 0x00, 0x00, 0x18,
    0x66, 0x74, 0x79, 0x70, // 'ftyp'
    0x69, 0x73, 0x6F, 0x6D, // 'isom'
    0x00, 0x00, 0x02, 0x00,
    0x69, 0x73, 0x6F, 0x6D,
    0x6D, 0x70, 0x34, 0x32,
  ];
  final out = Uint8List(totalBytes);
  for (var i = 0; i < totalBytes; i++) {
    out[i] = i < header.length ? header[i] : ((i * 31 + 17) & 0xFF);
  }
  return out;
}

Uint8List _buildMinimalJpegBytes() {
  return Uint8List.fromList(<int>[
    0xFF,
    0xD8,
    0xFF,
    0xE0,
    0x00,
    0x10,
    0x4A,
    0x46,
    0x49,
    0x46,
    0x00,
    0x01,
    0x01,
    0x01,
    0x00,
    0x48,
    0x00,
    0x48,
    0x00,
    0x00,
    0xFF,
    0xD9,
  ]);
}

/// Counting local HTTP server supporting standard `200 OK` & `206 Partial Content` Range requests.
class _CountingUpstreamServer {
  final HttpServer _server;
  final Map<String, Uint8List> _files = <String, Uint8List>{};
  final Map<String, String> _contentTypes = <String, String>{};
  int hitCount = 0;
  final List<String?> receivedRanges = <String?>[];
  final List<Map<String, String>> receivedHeaders = <Map<String, String>>[];

  _CountingUpstreamServer._(this._server) {
    _server.listen(_handle);
  }

  static Future<_CountingUpstreamServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return _CountingUpstreamServer._(server);
  }

  String registerFile(String path, Uint8List bytes, {String contentType = 'video/mp4'}) {
    final normalized = path.startsWith('/') ? path : '/$path';
    _files[normalized] = bytes;
    _contentTypes[normalized] = contentType;
    return 'http://127.0.0.1:${_server.port}$normalized';
  }

  Future<void> close() async {
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest req) async {
    hitCount++;
    final hdrs = <String, String>{};
    req.headers.forEach((name, values) {
      hdrs[name.toLowerCase()] = values.join(', ');
    });
    receivedHeaders.add(hdrs);
    final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
    receivedRanges.add(rangeHeader);

    final bytes = _files[req.uri.path];
    if (bytes == null) {
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
      return;
    }

    final total = bytes.length;
    req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
    req.response.headers.set(
      HttpHeaders.contentTypeHeader,
      _contentTypes[req.uri.path] ?? 'video/mp4',
    );

    if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
      final spec = rangeHeader.substring('bytes='.length).split(',').first.trim();
      final parts = spec.split('-');
      final start = parts[0].isEmpty ? 0 : int.parse(parts[0]);
      final end = (parts.length < 2 || parts[1].isEmpty)
          ? (total - 1)
          : int.parse(parts[1]).clamp(0, total - 1);

      if (start < 0 || start >= total || end < start) {
        req.response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$total');
        await req.response.close();
        return;
      }

      final slice = Uint8List.sublistView(bytes, start, end + 1);
      req.response.statusCode = HttpStatus.partialContent;
      req.response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$total');
      req.response.contentLength = slice.length;
      if (req.method != 'HEAD') {
        req.response.add(slice);
      }
      await req.response.close();
      return;
    }

    req.response.statusCode = HttpStatus.ok;
    req.response.contentLength = total;
    if (req.method != 'HEAD') {
      req.response.add(bytes);
    }
    await req.response.close();
  }
}

Future<Uint8List> _httpGetBytes(String url, {int? rangeStart, int? rangeEnd}) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse(url));
    if (rangeStart != null) {
      final endPart = rangeEnd != null ? '$rangeEnd' : '';
      req.headers.set(HttpHeaders.rangeHeader, 'bytes=$rangeStart-$endPart');
    }
    final res = await req.close();
    expect(
      res.statusCode == HttpStatus.ok || res.statusCode == HttpStatus.partialContent,
      isTrue,
      reason: 'Expected HTTP 200 or 206, got ${res.statusCode}',
    );
    final builder = BytesBuilder(copy: false);
    await for (final chunk in res) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  } finally {
    client.close(force: true);
  }
}

class _FakePlayerBackend implements PlayerBackend {
  final StreamController<PlayerEvent> _events = StreamController<PlayerEvent>.broadcast();
  @override
  final FlutterSignal<int?> textureId = signal<int?>(null);

  String? lastOpenedUrl;
  String? lastCastUrl;
  String? lastCacheKey;
  Map<String, String>? lastHeaders;
  bool? lastEnableCache;

  @override
  Stream<PlayerEvent> get events => _events.stream;

  void emit(PlayerEvent event) => _events.add(event);

  @override
  Future<int> create() async {
    textureId.value = 1;
    return 1;
  }

  @override
  Future<void> open(
    String mediaUrl, {
    String? castUrl,
    String? cacheKey,
    Map<String, String>? headers,
    bool? enableCache,
  }) async {
    lastOpenedUrl = mediaUrl;
    lastCastUrl = castUrl;
    lastCacheKey = cacheKey;
    lastHeaders = headers;
    lastEnableCache = enableCache;
  }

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
  Future<NaviteFile> takeSnapshot({String? savePath}) async => NaviteFile.fromBytes(Uint8List(0));

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}

class _FakeFullscreen implements FullscreenCoordinator {
  final StreamController<bool> _ctrl = StreamController<bool>.broadcast();
  @override
  Stream<bool> get externalChanges => _ctrl.stream;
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
    _ctrl.close();
  }
}

class _FakeBrightness implements BrightnessController {
  @override
  Future<double> get current async => 0.5;
  @override
  Future<void> setBrightness(double value) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  HttpOverrides? savedHttpOverrides;
  late Directory tempRoot;

  setUpAll(() {
    savedHttpOverrides = HttpOverrides.current;
    HttpOverrides.global = null;
  });

  tearDownAll(() {
    HttpOverrides.global = savedHttpOverrides;
  });

  setUp(() async {
    HttpOverrides.global = null;
    tempRoot = await Directory.systemTemp.createTemp('xh_video_cache_test_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      (MethodCall call) async => tempRoot.path,
    );
  });

  tearDown(() async {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'),
      null,
    );
    try {
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    } catch (_) {}
  });

  group('ByteInterval & VideoCacheKeyUtils', () {
    test('merges overlapping and adjacent byte intervals and checks range coverage', () {
      final merged = ByteInterval.merge(const <ByteInterval>[
        ByteInterval(200, 300),
        ByteInterval(0, 120),
        ByteInterval(100, 200),
        ByteInterval(400, 500),
      ]);
      expect(merged, equals(const <ByteInterval>[ByteInterval(0, 300), ByteInterval(400, 500)]));
      expect(ByteInterval.coversRange(merged, 0, 300), isTrue);
      expect(ByteInterval.coversRange(merged, 50, 250), isTrue);
      expect(ByteInterval.coversRange(merged, 0, 500), isFalse);
    });

    test('resolves explicit cacheKey, global cacheKeyBuilder, and streaming manifest URLs', () {
      final cfg = VideoCacheConfig(cacheKeyBuilder: (Uri uri) => uri.replace(query: '').toString());
      final s1 = NetworkVideoSource('https://cdn.example.com/v.mp4?token=111');
      final s2 = NetworkVideoSource('https://cdn.example.com/v.mp4?token=222');
      final s3 = NetworkVideoSource(
        'https://cdn.example.com/other.mp4?token=999',
        cacheKey: 'custom-fixed-id',
      );

      final id1 = VideoCacheKeyUtils.resolveRawIdentity(s1, cfg);
      final id2 = VideoCacheKeyUtils.resolveRawIdentity(s2, cfg);
      final id3 = VideoCacheKeyUtils.resolveRawIdentity(s3, cfg);

      expect(id1, equals(id2));
      expect(
        VideoCacheKeyUtils.computeSha1Key(id1),
        equals(VideoCacheKeyUtils.computeSha1Key(id2)),
      );
      expect(id3, equals('custom-fixed-id'));
      expect(
        VideoCacheKeyUtils.isStreamingManifestUrl('https://a.com/live/index.m3u8?k=1'),
        isTrue,
      );
      expect(VideoCacheKeyUtils.isStreamingManifestUrl('https://a.com/dash/manifest.mpd'), isTrue);
      expect(VideoCacheKeyUtils.isStreamingManifestUrl('https://a.com/vod/clip.mp4'), isFalse);
    });
  });

  group('LocalVideoCacheEngine progressive & sparse Range caching', () {
    test(
      'streams and caches on first play, then serves file:// with zero network when offline',
      () async {
        final upstream = await _CountingUpstreamServer.start();
        final engine = LocalVideoCacheEngine();
        await engine.configure(VideoCacheConfig(cacheDirectory: '${tempRoot.path}/cache1'));

        try {
          final payload = _generateMp4Payload(64 * 1024);
          final url = upstream.registerFile('/videos/sample.mp4', payload);
          final source = NetworkVideoSource(url);

          expect(await engine.isCached(source), isFalse);

          // 1st playback: streams via 127.0.0.1 loopback proxy and caches to disk.
          final firstTarget = await engine.resolveForPlayback(source);
          expect(firstTarget.playUrl, startsWith('http://127.0.0.1:'));
          expect(firstTarget.castUrl, equals(url));
          expect(firstTarget.isCompleteFileHit, isFalse);

          final downloaded = await _httpGetBytes(firstTarget.playUrl);
          expect(downloaded, equals(payload));
          expect(upstream.hitCount, equals(1));
          expect(await engine.isCached(source), isTrue);
          expect(await engine.getCacheSize(), equals(payload.length));

          // Simulate complete network disconnection by shutting down upstream!
          await upstream.close();

          // 2nd playback: hits local file:// directly with 0 network requests!
          final secondTarget = await engine.resolveForPlayback(source);
          expect(secondTarget.playUrl, startsWith('file://'));
          expect(secondTarget.castUrl, equals(url));
          expect(secondTarget.isCompleteFileHit, isTrue);

          final localFile = File.fromUri(Uri.parse(secondTarget.playUrl));
          expect(await localFile.readAsBytes(), equals(payload));
          expect(upstream.hitCount, equals(1));
        } finally {
          await engine.dispose();
          await upstream.close();
        }
      },
    );

    test('assembles non-contiguous sparse Range requests (head + tail moov + gap) with zero duplicate downloads', () async {
      final upstream = await _CountingUpstreamServer.start();
      final engine = LocalVideoCacheEngine();
      await engine.configure(VideoCacheConfig(cacheDirectory: '${tempRoot.path}/cache_sparse'));

      try {
        final payload = _generateMp4Payload(50000);
        final expectedSha1 = sha1.convert(payload).toString();
        final url = upstream.registerFile('/videos/tail_moov.mp4', payload);
        final source = NetworkVideoSource(url);

        final target = await engine.resolveForPlayback(source);
        final proxyUrl = target.playUrl;

        // Step 1: Demuxer probes head [0..4095].
        final head = await _httpGetBytes(proxyUrl, rangeStart: 0, rangeEnd: 4095);
        expect(head, equals(payload.sublist(0, 4096)));
        expect(upstream.hitCount, equals(1));

        // Step 2: Demuxer seeks to tail [45000..49999] to read `moov` atom.
        final tail = await _httpGetBytes(proxyUrl, rangeStart: 45000, rangeEnd: 49999);
        expect(tail, equals(payload.sublist(45000, 50000)));
        expect(upstream.hitCount, equals(2));

        // Step 3: Re-reading already-cached slices causes 0 upstream requests!
        final cachedHeadSlice = await _httpGetBytes(proxyUrl, rangeStart: 512, rangeEnd: 2047);
        final cachedTailSlice = await _httpGetBytes(proxyUrl, rangeStart: 46000, rangeEnd: 48999);
        expect(cachedHeadSlice, equals(payload.sublist(512, 2048)));
        expect(cachedTailSlice, equals(payload.sublist(46000, 49000)));
        expect(upstream.hitCount, equals(2));

        // Step 4: Full read [0..49999] fetches ONLY the missing middle gap [4096..44999]!
        final fullBytes = await _httpGetBytes(proxyUrl, rangeStart: 0, rangeEnd: 49999);
        expect(sha1.convert(fullBytes).toString(), equals(expectedSha1));
        expect(upstream.hitCount, equals(3));
        expect(upstream.receivedRanges.last, equals('bytes=4096-44999'));

        // Sparse segments must now be promoted into a single complete MP4 file!
        expect(await engine.isCached(source), isTrue);
        final promotedTarget = await engine.resolveForPlayback(source);
        expect(promotedTarget.playUrl, startsWith('file://'));
        expect(
          sha1
              .convert(await File.fromUri(Uri.parse(promotedTarget.playUrl)).readAsBytes())
              .toString(),
          equals(expectedSha1),
        );
      } finally {
        await engine.dispose();
        await upstream.close();
      }
    });

    test(
      'deduplicates rotating signed URLs via cacheKey and forwards custom HTTP headers',
      () async {
        final upstream = await _CountingUpstreamServer.start();
        final engine = LocalVideoCacheEngine();
        await engine.configure(VideoCacheConfig(cacheDirectory: '${tempRoot.path}/cache_signed'));

        try {
          final payload = _generateMp4Payload(24 * 1024);
          final baseUrl = upstream.registerFile('/signed/clip.mp4', payload);

          final sourceV1 = NetworkVideoSource(
            '$baseUrl?expires=1000&sig=aaa',
            cacheKey: 'media-clip-99',
            headers: const <String, String>{'Authorization': 'Bearer token-v1'},
          );
          final target1 = await engine.resolveForPlayback(sourceV1);
          final data1 = await _httpGetBytes(target1.playUrl);
          expect(data1, equals(payload));
          expect(upstream.receivedHeaders.single['authorization'], equals('Bearer token-v1'));

          await upstream.close();

          // New signed token for the same logical video hits local file:// offline!
          final sourceV2 = NetworkVideoSource(
            '$baseUrl?expires=9999&sig=bbb',
            cacheKey: 'media-clip-99',
          );
          expect(await engine.isCached(sourceV2), isTrue);
          final target2 = await engine.resolveForPlayback(sourceV2);
          expect(target2.playUrl, startsWith('file://'));
          expect(target2.castUrl, equals('$baseUrl?expires=9999&sig=bbb'));
        } finally {
          await engine.dispose();
          await upstream.close();
        }
      },
    );

    test('bypasses disk write when exceeding maxSingleFileBytes and evicts unpinned LRU entries', () async {
      final upstream = await _CountingUpstreamServer.start();
      final engine = LocalVideoCacheEngine();

      try {
        // 1. maxSingleFileBytes bypass test: 32 KiB file with 10 KiB single-file limit.
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/cache_limits',
            maxCacheBytes: 100 * 1024,
            maxSingleFileBytes: 10 * 1024,
          ),
        );
        final largePayload = _generateMp4Payload(32 * 1024);
        final largeUrl = upstream.registerFile('/large.mp4', largePayload);
        final largeSource = NetworkVideoSource(largeUrl);

        final largeTarget = await engine.resolveForPlayback(largeSource);
        final streamedLarge = await _httpGetBytes(largeTarget.playUrl);
        expect(streamedLarge, equals(largePayload));
        expect(await engine.isCached(largeSource), isFalse);
        expect(await engine.getCacheSize(), equals(0));

        // 2. LRU eviction + active pin protection test: maxCacheBytes = 50 KiB, three 20 KiB files.
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/cache_limits',
            maxCacheBytes: 50 * 1024,
            maxSingleFileBytes: 50 * 1024,
          ),
        );

        final bytesA = _generateMp4Payload(20 * 1024);
        final bytesB = _generateMp4Payload(20 * 1024);
        final bytesC = _generateMp4Payload(20 * 1024);

        final srcA = NetworkVideoSource(upstream.registerFile('/a.mp4', bytesA), cacheKey: 'vid-a');
        final srcB = NetworkVideoSource(upstream.registerFile('/b.mp4', bytesB), cacheKey: 'vid-b');
        final srcC = NetworkVideoSource(upstream.registerFile('/c.mp4', bytesC), cacheKey: 'vid-c');

        await engine.precache(srcA);
        await engine.precache(srcB);
        expect(await engine.isCached(srcA), isTrue);
        expect(await engine.isCached(srcB), isTrue);

        // Make A look oldest on disk, BUT pin A as actively playing!
        final keyA = VideoCacheKeyUtils.computeSha1Key('vid-a');
        final keyB = VideoCacheKeyUtils.computeSha1Key('vid-b');
        final fileA = (await LocalVideoCacheEngine.findCompleteFileInDir(
          await engine.resolveCacheDir(),
          keyA,
        ))!;
        final fileB = (await LocalVideoCacheEngine.findCompleteFileInDir(
          await engine.resolveCacheDir(),
          keyB,
        ))!;
        fileA.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 10)));
        fileB.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 5)));

        engine.pin(keyA);

        // Precaching C pushes total to 60 KiB > 50 KiB -> must skip pinned A and evict B!
        await engine.precache(srcC);
        expect(
          await engine.isCached(srcA),
          isTrue,
          reason: 'Pinned active video A must not be evicted',
        );
        expect(
          await engine.isCached(srcB),
          isFalse,
          reason: 'Unpinned older video B must be evicted',
        );
        expect(await engine.isCached(srcC), isTrue);
        expect(await engine.getCacheSize(), lessThanOrEqualTo(50 * 1024));

        // Unpin A and clearCache: now everything can be cleaned.
        engine.unpin(keyA);
        await engine.clearCache();
        expect(await engine.getCacheSize(), equals(0));
      } finally {
        await engine.dispose();
        await upstream.close();
      }
    });

    test(
      'supports partial head precache(preloadBytes) followed by full precache and removeCache',
      () async {
        final upstream = await _CountingUpstreamServer.start();
        final engine = LocalVideoCacheEngine();
        await engine.configure(VideoCacheConfig(cacheDirectory: '${tempRoot.path}/cache_precache'));

        try {
          final payload = _generateMp4Payload(40 * 1024);
          final url = upstream.registerFile('/feed/item1.mp4', payload);
          final source = NetworkVideoSource(url);

          await engine.precache(source, preloadBytes: 8192);
          expect(upstream.receivedRanges.last, equals('bytes=0-8191'));
          expect(await engine.isCached(source), isFalse);
          expect(await engine.getCacheSize(), greaterThanOrEqualTo(8192));

          // Complete remaining bytes via full precache: resumes from 8192!
          await engine.precache(source);
          expect(upstream.receivedRanges.last, startsWith('bytes=8192-'));
          expect(await engine.isCached(source), isTrue);

          await engine.removeCache(source);
          expect(await engine.isCached(source), isFalse);
          expect(await engine.getCacheSize(), equals(0));
        } finally {
          await engine.dispose();
          await upstream.close();
        }
      },
    );
  });

  group('VideoPlayerController cache + Cast isolation + buffered progress UI', () {
    test('preserves remote https castUrl when opening proxy or file:// cached video and updates bufferedPercent', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      final upstream = await _CountingUpstreamServer.start();
      await VideoCacheManager.instance.configure(
        VideoCacheConfig(cacheDirectory: '${tempRoot.path}/controller_cache'),
      );

      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(
        backend: backend,
        fullscreen: _FakeFullscreen(),
        brightness: _FakeBrightness(),
        cacheManager: VideoCacheManager.instance,
      );
      await controller.initialize();

      try {
        final payload = _generateMp4Payload(16 * 1024);
        final remoteUrl = upstream.registerFile('/castable.mp4', payload);

        // 1. Uncached network open on desktop: playUrl uses 127.0.0.1 proxy, castUrl stays remote!
        await controller.openNetwork(remoteUrl, cacheKey: 'cast-video-1');
        expect(backend.lastOpenedUrl, startsWith('http://127.0.0.1:'));
        expect(backend.lastCastUrl, equals(remoteUrl));

        backend.emit(const PlayerEvent.duration(Duration(seconds: 100)));
        backend.emit(const PlayerEvent.buffered(Duration(seconds: 35)));
        await Future<void>.delayed(Duration.zero);
        expect(controller.bufferedPosition.value, equals(const Duration(seconds: 35)));
        expect(controller.bufferedPercent.value, closeTo(0.35, 1e-6));

        // 2. Precache to 100% completion and re-open: playUrl uses file://, castUrl STILL stays remote,
        // and bufferedPercent immediately reflects 100% once duration arrives!
        await XueHuaNaviteVideoPlayer.instance.precache(
          VideoSource.network(remoteUrl, cacheKey: 'cast-video-1'),
        );
        await controller.openNetwork(remoteUrl, cacheKey: 'cast-video-1');
        expect(backend.lastOpenedUrl, startsWith('file://'));
        expect(backend.lastCastUrl, equals(remoteUrl));

        backend.emit(const PlayerEvent.duration(Duration(seconds: 80)));
        await Future<void>.delayed(Duration.zero);
        expect(controller.bufferedPosition.value, equals(const Duration(seconds: 80)));
        expect(controller.bufferedPercent.value, closeTo(1.0, 1e-6));
      } finally {
        await controller.dispose();
        await VideoCacheManager.instance.clearCache();
        await upstream.close();
      }
    });

    testWidgets('PlayerBottomScrubber renders dual-layer buffered track cleanly', (
      WidgetTester tester,
    ) async {
      final backend = _FakePlayerBackend();
      final controller = VideoPlayerController(
        backend: backend,
        fullscreen: _FakeFullscreen(),
        brightness: _FakeBrightness(),
      );
      await controller.initialize();
      await controller.openNetwork('https://example.com/demo.mp4');
      backend.emit(const PlayerEvent.duration(Duration(seconds: 120)));
      backend.emit(const PlayerEvent.position(Duration(seconds: 30)));
      backend.emit(const PlayerEvent.buffered(Duration(seconds: 90)));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 480,
                height: 270,
                child: VideoPlayer(
                  controller: controller,
                  initiallyVisible: true,
                  autoHideDelay: const Duration(minutes: 5),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(controller.bufferedPercent.value, closeTo(0.75, 1e-6));
      expect(find.byType(PlayerBottomScrubber), findsOneWidget);

      await controller.dispose();
    });
  });

  group('Network single-file Motion Photo cache reuse', () {
    test(
      'downloads single-file network Motion Photo only once across repeated resolutions',
      () async {
        final upstream = await _CountingUpstreamServer.start();
        try {
          final motionPhotoBytes = LivePhotoParser.createMotionPhotoBytes(
            imageBytes: _buildMinimalJpegBytes(),
            videoBytes: _generateMp4Payload(8192),
            presentationTimestamp: const Duration(milliseconds: 500),
          );
          final baseUrl = upstream.registerFile(
            '/moments/IMG_0001.JPG',
            motionPhotoBytes,
            contentType: 'image/jpeg',
          );

          final bundle1 = await LivePhotoExtractor.resolve(
            LivePhotoSource.network(imageUrl: '$baseUrl?token=first', cacheKey: 'moment-lp-001'),
          );
          expect(upstream.hitCount, equals(1));
          expect(await bundle1.imageFile!.length(), greaterThan(0));

          // Shut down upstream server completely: 2nd resolution with rotated token must hit disk cache!
          await upstream.close();

          final bundle2 = await LivePhotoExtractor.resolve(
            LivePhotoSource.network(imageUrl: '$baseUrl?token=second', cacheKey: 'moment-lp-001'),
          );
          expect(upstream.hitCount, equals(1));
          expect(bundle2.nativeVideoUrl, equals(bundle1.nativeVideoUrl));
          expect(await File(bundle2.imageFile!.path).exists(), isTrue);
        } finally {
          await upstream.close();
        }
      },
    );
  });

  group('v3.0.0 multi-threaded segmented cache & bug-fix regressions', () {
    test(
      'downloads segments concurrently with 3 threads, reports progress, and promotes atomically',
      () async {
        var inFlight = 0;
        var maxConcurrent = 0;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final payload = _generateMp4Payload(1024 * 1024);
        final expectedSha1 = sha1.convert(payload).toString();

        server.listen((HttpRequest req) async {
          inFlight++;
          if (inFlight > maxConcurrent) maxConcurrent = inFlight;
          try {
            await Future<void>.delayed(const Duration(milliseconds: 35));
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
            req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            req.response.headers.set(HttpHeaders.etagHeader, '"v3-etag-1"');
            req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
            if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
              final spec = rangeHeader.substring('bytes='.length).split('-');
              final start = int.parse(spec[0]);
              final end = (spec.length < 2 || spec[1].isEmpty)
                  ? payload.length - 1
                  : int.parse(spec[1]).clamp(0, payload.length - 1);
              final slice = Uint8List.sublistView(payload, start, end + 1);
              req.response.statusCode = HttpStatus.partialContent;
              req.response.headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes $start-$end/${payload.length}',
              );
              req.response.contentLength = slice.length;
              if (req.method != 'HEAD') req.response.add(slice);
            } else {
              req.response.statusCode = HttpStatus.ok;
              req.response.contentLength = payload.length;
              if (req.method != 'HEAD') req.response.add(payload);
            }
            await req.response.close();
          } finally {
            inFlight--;
          }
        });

        final engine = LocalVideoCacheEngine();
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/v3_mt',
            enableSegmentedDownload: true,
            concurrentDownloadThreads: 3,
            segmentSizeBytes: 256 * 1024,
            minSegmentedFileSizeBytes: 512 * 1024,
            prefetchAheadSegments: 3,
          ),
        );

        try {
          final url = 'http://127.0.0.1:${server.port}/mt.mp4';
          final source = NetworkVideoSource(url, cacheKey: 'v3-mt-1');
          final progressEvents = <VideoCacheProgress>[];
          final sub = engine.precacheProgressStream.listen(progressEvents.add);

          await engine.precache(source);
          await sub.cancel();

          expect(maxConcurrent, greaterThanOrEqualTo(2));
          expect(progressEvents, isNotEmpty);
          expect(progressEvents.any((p) => p.state == VideoCacheState.complete), isTrue);

          final status = await engine.getCacheStatus(source);
          expect(status.state, equals(VideoCacheState.complete));
          expect(status.cachedBytes, equals(payload.length));
          expect(status.totalBytes, equals(payload.length));

          final target = await engine.resolveForPlayback(source);
          expect(target.playUrl, startsWith('file://'));
          final diskBytes = await File.fromUri(Uri.parse(target.playUrl)).readAsBytes();
          expect(sha1.convert(diskBytes).toString(), equals(expectedSha1));
        } finally {
          await engine.dispose();
          await server.close(force: true);
        }
      },
    );

    test('falls back to single connection when enableSegmentedDownload is false', () async {
      var inFlight = 0;
      var maxConcurrent = 0;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = _generateMp4Payload(512 * 1024);

      server.listen((HttpRequest req) async {
        inFlight++;
        if (inFlight > maxConcurrent) maxConcurrent = inFlight;
        try {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = payload.length;
          if (req.method != 'HEAD') req.response.add(payload);
          await req.response.close();
        } finally {
          inFlight--;
        }
      });

      final engine = LocalVideoCacheEngine();
      await engine.configure(
        VideoCacheConfig(
          cacheDirectory: '${tempRoot.path}/v3_single',
          enableSegmentedDownload: false,
          concurrentDownloadThreads: 4,
          segmentSizeBytes: 256 * 1024,
          minSegmentedFileSizeBytes: 512 * 1024,
        ),
      );

      try {
        final source = NetworkVideoSource('http://127.0.0.1:${server.port}/single.mp4');
        await engine.precache(source);
        expect(maxConcurrent, equals(1));
        expect(await engine.isCached(source), isTrue);
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test(
      'Bug #1 & #9 regressions: ignores .promoting.tmp files and uses reference-counted pin/unpin',
      () async {
        final engine = LocalVideoCacheEngine();
        final cacheDirPath = '${tempRoot.path}/v3_bugs';
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: cacheDirPath,
            maxCacheBytes: 1024 * 1024,
            maxCacheAge: const Duration(milliseconds: 50),
          ),
        );

        try {
          final dir = await engine.resolveCacheDir();
          final key = VideoCacheKeyUtils.computeSha1Key('bug-test-key');

          final promotingTmp = File('$dir/$key.mp4.promoting.tmp.abc');
          await promotingTmp.writeAsBytes(Uint8List(1024));
          final legacyTmp = File('$dir/$key.mp4.tmp.12345');
          await legacyTmp.writeAsBytes(Uint8List(1024));
          expect(await LocalVideoCacheEngine.findCompleteFileInDir(dir, key), isNull);

          final realFile = File('$dir/$key.mp4');
          await realFile.writeAsBytes(Uint8List(2048));
          realFile.setLastModifiedSync(DateTime.now().subtract(const Duration(seconds: 10)));

          engine.pin(key);
          engine.pin(key);
          engine.unpin(key);
          expect(await engine.clearExpiredCache(), equals(0));
          expect(await realFile.exists(), isTrue);

          engine.unpin(key);
          final freed = await engine.clearExpiredCache();
          expect(freed, equals(2048));
          expect(await realFile.exists(), isFalse);
        } finally {
          await engine.dispose();
        }
      },
    );

    test('Bug #7 regression: proxy returns RFC 206 with exact Content-Length when upstream ignores Range', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = _generateMp4Payload(40 * 1024);

      server.listen((HttpRequest req) async {
        req.response.statusCode = HttpStatus.ok;
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        req.response.contentLength = payload.length;
        if (req.method != 'HEAD') req.response.add(payload);
        await req.response.close();
      });

      final engine = LocalVideoCacheEngine();
      await engine.configure(
        VideoCacheConfig(cacheDirectory: '${tempRoot.path}/v3_bug7', maxSingleFileBytes: 10 * 1024),
      );

      try {
        final source = NetworkVideoSource('http://127.0.0.1:${server.port}/norange.mp4');
        final target = await engine.resolveForPlayback(source);
        final client = HttpClient();
        try {
          final req = await client.getUrl(Uri.parse(target.playUrl));
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=1000-4999');
          final res = await req.close();
          final body = await res.fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
          expect(res.statusCode, equals(HttpStatus.partialContent));
          expect(res.contentLength, equals(4000));
          expect(body.length, equals(4000));
          expect(body, equals(payload.sublist(1000, 5000)));
        } finally {
          client.close(force: true);
        }
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('online playback proxy cold-starts cleanly in segmented mode, handles mid-stream Seek, avoids duplicate chunk downloads, and promotes atomically', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = _generateMp4Payload(1024 * 1024); // 1 MiB = 4 x 256 KiB chunks
      final expectedSha1 = sha1.convert(payload).toString();
      final requestedRanges = <String>[];

      server.listen((HttpRequest req) async {
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        if (rangeHeader != null) requestedRanges.add(rangeHeader);
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(HttpHeaders.etagHeader, '"proxy-seg-v1"');
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final spec = rangeHeader.substring('bytes='.length).split('-');
          final start = int.parse(spec[0]);
          final end = (spec.length < 2 || spec[1].isEmpty)
              ? payload.length - 1
              : int.parse(spec[1]).clamp(0, payload.length - 1);
          final slice = Uint8List.sublistView(payload, start, end + 1);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
          req.response.contentLength = slice.length;
          if (req.method != 'HEAD') req.response.add(slice);
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = payload.length;
          if (req.method != 'HEAD') req.response.add(payload);
        }
        await req.response.close();
      });

      final engine = LocalVideoCacheEngine();
      await engine.configure(
        VideoCacheConfig(
          cacheDirectory: '${tempRoot.path}/v3_proxy_seek',
          enableSegmentedDownload: true,
          concurrentDownloadThreads: 3,
          segmentSizeBytes: 256 * 1024,
          minSegmentedFileSizeBytes: 512 * 1024,
          prefetchAheadSegments: 2,
        ),
      );

      try {
        final source = NetworkVideoSource(
          'http://127.0.0.1:${server.port}/segmented_play.mp4',
          cacheKey: 'v3-proxy-seek',
        );
        final target = await engine.resolveForPlayback(source);
        expect(target.playUrl, startsWith('http://127.0.0.1:'));

        // 1. Seek directly to chunk 3 (tail) first, simulating moov atom probe on cold start.
        final tailBytes = await _httpGetBytes(
          target.playUrl,
          rangeStart: 768 * 1024,
          rangeEnd: payload.length - 1,
        );
        expect(tailBytes, equals(payload.sublist(768 * 1024)));

        // 2. Full sequential playback [0..end] across all 4 chunks.
        final fullBytes = await _httpGetBytes(target.playUrl, rangeStart: 0);
        expect(sha1.convert(fullBytes).toString(), equals(expectedSha1));

        // Wait briefly for promotion to finalize.
        for (var i = 0; i < 40; i++) {
          if (await engine.isCached(source)) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(await engine.isCached(source), isTrue);

        // Verify promoted file SHA-1 matches exactly and chunk 3 wasn't fetched redundantly.
        final promoted = await engine.resolveForPlayback(source);
        expect(promoted.playUrl, startsWith('file://'));
        final diskBytes = await File.fromUri(Uri.parse(promoted.playUrl)).readAsBytes();
        expect(sha1.convert(diskBytes).toString(), equals(expectedSha1));
        final chunk3Hits = requestedRanges.where((r) => r.startsWith('bytes=786432-')).length;
        expect(chunk3Hits, equals(1));
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test(
      'preserves intra-chunk .chk.part on cancel and resumes from exact offset with matching SHA-1',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final payload = _generateMp4Payload(512 * 1024); // 2 x 256 KiB chunks
        final expectedSha1 = sha1.convert(payload).toString();
        final requestedRanges = <String>[];
        var throttleFirstDownload = true;

        server.listen((HttpRequest req) async {
          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
          if (rangeHeader != null) requestedRanges.add(rangeHeader);
          req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          req.response.headers.set(HttpHeaders.etagHeader, '"etag-part-resume"');
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            final spec = rangeHeader.substring('bytes='.length).split('-');
            final start = int.parse(spec[0]);
            final end = (spec.length < 2 || spec[1].isEmpty)
                ? payload.length - 1
                : int.parse(spec[1]).clamp(0, payload.length - 1);
            final len = end - start + 1;
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            );
            req.response.contentLength = len;
            if (req.method != 'HEAD') {
              if (throttleFirstDownload) {
                var pos = start;
                while (pos <= end) {
                  final step = (pos + 32 * 1024).clamp(start, end + 1);
                  try {
                    req.response.add(Uint8List.sublistView(payload, pos, step));
                    await req.response.flush();
                  } catch (_) {
                    break;
                  }
                  pos = step;
                  await Future<void>.delayed(const Duration(milliseconds: 45));
                }
              } else {
                req.response.add(Uint8List.sublistView(payload, start, end + 1));
              }
            }
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = payload.length;
            if (req.method != 'HEAD') req.response.add(payload);
          }
          try {
            await req.response.close();
          } catch (_) {}
        });

        final engine = LocalVideoCacheEngine();
        final cacheDirPath = '${tempRoot.path}/v3_part_resume';
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: cacheDirPath,
            enableSegmentedDownload: true,
            concurrentDownloadThreads: 1,
            segmentSizeBytes: 256 * 1024,
            minSegmentedFileSizeBytes: 512 * 1024,
          ),
        );

        try {
          final source = NetworkVideoSource(
            'http://127.0.0.1:${server.port}/resume_part.mp4',
            cacheKey: 'v3-part-resume',
          );
          final key = VideoCacheKeyUtils.computeSha1Key('v3-part-resume');

          // Start precache, wait until 0.chk.part has partial bytes, then cancel.
          final firstRun = engine.precache(source);
          final partFile = File('$cacheDirPath/$key.part/0.chk.part');
          for (var i = 0; i < 40; i++) {
            if (await partFile.exists() && await partFile.length() > 0) break;
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          await engine.cancelPrecache(source);
          await firstRun;

          expect(await partFile.exists(), isTrue);
          final partialLen = await partFile.length();
          expect(partialLen, greaterThan(0));
          expect(partialLen, lessThan(256 * 1024));

          // Resume precache without throttling and verify offset resume + SHA-1.
          throttleFirstDownload = false;
          await engine.precache(source);
          expect(
            requestedRanges.any((r) => r.startsWith('bytes=$partialLen-')),
            isTrue,
            reason: 'Expected chunk 0 to resume from offset $partialLen, got $requestedRanges',
          );
          expect(await engine.isCached(source), isTrue);
          final promoted = await engine.resolveForPlayback(source);
          final diskBytes = await File.fromUri(Uri.parse(promoted.playUrl)).readAsBytes();
          expect(sha1.convert(diskBytes).toString(), equals(expectedSha1));
        } finally {
          await engine.dispose();
          await server.close(force: true);
        }
      },
    );

    test('resets stale partial cache automatically when upstream ETag changes during precache and playback', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payloadV1 = _generateMp4Payload(512 * 1024);
      final payloadV2 = Uint8List.fromList(
        List<int>.generate(512 * 1024, (i) => (payloadV1[i] ^ 0x5A) & 0xFF),
      );
      final sha1V2 = sha1.convert(payloadV2).toString();
      var version = 1;

      server.listen((HttpRequest req) async {
        final payload = version == 1 ? payloadV1 : payloadV2;
        final etag = version == 1 ? '"etag-v1"' : '"etag-v2"';
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(HttpHeaders.etagHeader, etag);
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final spec = rangeHeader.substring('bytes='.length).split('-');
          final start = int.parse(spec[0]);
          final end = (spec.length < 2 || spec[1].isEmpty)
              ? payload.length - 1
              : int.parse(spec[1]).clamp(0, payload.length - 1);
          final slice = Uint8List.sublistView(payload, start, end + 1);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
          req.response.contentLength = slice.length;
          if (req.method != 'HEAD') req.response.add(slice);
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = payload.length;
          if (req.method != 'HEAD') req.response.add(payload);
        }
        await req.response.close();
      });

      final engine = LocalVideoCacheEngine();
      await engine.configure(
        VideoCacheConfig(
          cacheDirectory: '${tempRoot.path}/v3_etag_reset',
          enableSegmentedDownload: true,
          concurrentDownloadThreads: 2,
          segmentSizeBytes: 256 * 1024,
          minSegmentedFileSizeBytes: 512 * 1024,
          validateContentIntegrity: true,
        ),
      );

      try {
        // Case A: precache detects ETag change and resets stale partial chunks.
        final sourceA = NetworkVideoSource(
          'http://127.0.0.1:${server.port}/etag_a.mp4',
          cacheKey: 'v3-etag-a',
        );
        await engine.precache(sourceA, preloadBytes: 256 * 1024);
        expect(await engine.isCached(sourceA), isFalse);

        version = 2;
        await engine.precache(sourceA);
        expect(await engine.isCached(sourceA), isTrue);
        final targetA = await engine.resolveForPlayback(sourceA);
        final bytesA = await File.fromUri(Uri.parse(targetA.playUrl)).readAsBytes();
        expect(sha1.convert(bytesA).toString(), equals(sha1V2));

        // Case B: playback proxy detects ETag change on cached partial chunk and recovers.
        version = 1;
        final sourceB = NetworkVideoSource(
          'http://127.0.0.1:${server.port}/etag_b.mp4',
          cacheKey: 'v3-etag-b',
        );
        await engine.precache(sourceB, preloadBytes: 256 * 1024);

        version = 2;
        final targetB = await engine.resolveForPlayback(sourceB);
        final tailB = await _httpGetBytes(
          targetB.playUrl,
          rangeStart: 256 * 1024,
          rangeEnd: payloadV2.length - 1,
        );
        expect(tailB, equals(payloadV2.sublist(256 * 1024)));
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test(
      'retries transient HTTP 429/503 responses with exponential backoff and completes cleanly',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final payload = _generateMp4Payload(512 * 1024);
        final expectedSha1 = sha1.convert(payload).toString();
        var chunk0Attempts = 0;

        server.listen((HttpRequest req) async {
          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
          req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          req.response.headers.set(HttpHeaders.etagHeader, '"etag-retry"');
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
          if (req.method != 'HEAD' &&
              rangeHeader != null &&
              rangeHeader.startsWith('bytes=0-262143')) {
            chunk0Attempts++;
            if (chunk0Attempts == 1) {
              req.response.statusCode = HttpStatus.tooManyRequests;
              await req.response.close();
              return;
            }
            if (chunk0Attempts == 2) {
              req.response.statusCode = HttpStatus.serviceUnavailable;
              await req.response.close();
              return;
            }
          }
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            final spec = rangeHeader.substring('bytes='.length).split('-');
            final start = int.parse(spec[0]);
            final end = (spec.length < 2 || spec[1].isEmpty)
                ? payload.length - 1
                : int.parse(spec[1]).clamp(0, payload.length - 1);
            final slice = Uint8List.sublistView(payload, start, end + 1);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            );
            req.response.contentLength = slice.length;
            if (req.method != 'HEAD') req.response.add(slice);
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = payload.length;
            if (req.method != 'HEAD') req.response.add(payload);
          }
          await req.response.close();
        });

        final engine = LocalVideoCacheEngine();
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/v3_retry',
            enableSegmentedDownload: true,
            concurrentDownloadThreads: 2,
            segmentSizeBytes: 256 * 1024,
            minSegmentedFileSizeBytes: 512 * 1024,
            maxRetryCount: 3,
            retryBaseDelay: const Duration(milliseconds: 20),
          ),
        );

        try {
          final source = NetworkVideoSource(
            'http://127.0.0.1:${server.port}/flaky.mp4',
            cacheKey: 'v3-retry',
          );
          await engine.precache(source);
          expect(chunk0Attempts, equals(3));
          expect(await engine.isCached(source), isTrue);
          final target = await engine.resolveForPlayback(source);
          final diskBytes = await File.fromUri(Uri.parse(target.playUrl)).readAsBytes();
          expect(sha1.convert(diskBytes).toString(), equals(expectedSha1));
        } finally {
          await engine.dispose();
          await server.close(force: true);
        }
      },
    );

    test('enforces maxConcurrentPrecacheTasks=1 queue limit and cancelAllPrecaches aborts active + queued jobs', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = _generateMp4Payload(512 * 1024);
      final activePaths = <String>{};
      var maxConcurrentVideos = 0;

      server.listen((HttpRequest req) async {
        activePaths.add(req.uri.path);
        if (activePaths.length > maxConcurrentVideos) {
          maxConcurrentVideos = activePaths.length;
        }
        try {
          req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            final spec = rangeHeader.substring('bytes='.length).split('-');
            final start = int.parse(spec[0]);
            final end = (spec.length < 2 || spec[1].isEmpty)
                ? payload.length - 1
                : int.parse(spec[1]).clamp(0, payload.length - 1);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            );
            req.response.contentLength = end - start + 1;
            if (req.method != 'HEAD') {
              var pos = start;
              while (pos <= end) {
                final step = (pos + 64 * 1024).clamp(start, end + 1);
                try {
                  req.response.add(Uint8List.sublistView(payload, pos, step));
                  await req.response.flush();
                } catch (_) {
                  break;
                }
                pos = step;
                await Future<void>.delayed(const Duration(milliseconds: 35));
              }
            }
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = payload.length;
            if (req.method != 'HEAD') req.response.add(payload);
          }
          try {
            await req.response.close();
          } catch (_) {}
        } finally {
          activePaths.remove(req.uri.path);
        }
      });

      final engine = LocalVideoCacheEngine();
      await engine.configure(
        VideoCacheConfig(
          cacheDirectory: '${tempRoot.path}/v3_queue',
          enableSegmentedDownload: true,
          concurrentDownloadThreads: 2,
          segmentSizeBytes: 256 * 1024,
          minSegmentedFileSizeBytes: 512 * 1024,
          maxConcurrentPrecacheTasks: 1,
        ),
      );

      try {
        final s1 = NetworkVideoSource('http://127.0.0.1:${server.port}/q1.mp4', cacheKey: 'v3-q1');
        final s2 = NetworkVideoSource('http://127.0.0.1:${server.port}/q2.mp4', cacheKey: 'v3-q2');
        final s3 = NetworkVideoSource('http://127.0.0.1:${server.port}/q3.mp4', cacheKey: 'v3-q3');

        final f1 = engine.precache(s1);
        final f2 = engine.precache(s2);
        final f3 = engine.precache(s3);

        await Future<void>.delayed(const Duration(milliseconds: 60));
        expect(maxConcurrentVideos, equals(1));

        await engine.cancelAllPrecaches();
        await Future.wait(<Future<void>>[f1, f2, f3]);

        expect(await engine.isCached(s2), isFalse);
        expect(await engine.isCached(s3), isFalse);
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test(
      'auto-cleans legacy .seg directories and rejects zero or negative VideoCacheConfig Durations',
      () async {
        expect(
          () => VideoCacheConfig(connectTimeout: Duration.zero),
          throwsA(isA<AssertionError>()),
        );
        expect(
          () => VideoCacheConfig(connectTimeout: const Duration(milliseconds: -1)),
          throwsA(isA<AssertionError>()),
        );
        expect(() => VideoCacheConfig(readTimeout: Duration.zero), throwsA(isA<AssertionError>()));
        expect(
          () => VideoCacheConfig(retryBaseDelay: const Duration(milliseconds: -5)),
          throwsA(isA<AssertionError>()),
        );
        expect(() => VideoCacheConfig(maxCacheAge: Duration.zero), throwsA(isA<AssertionError>()));
        expect(
          () => VideoCacheConfig(maxCacheAge: const Duration(seconds: -1)),
          throwsA(isA<AssertionError>()),
        );

        final cacheDirPath = '${tempRoot.path}/v3_legacy_seg';
        final legacyKey = 'f' * 40;
        final legacyPartDir = Directory('$cacheDirPath/$legacyKey.part');
        await legacyPartDir.create(recursive: true);
        final legacySegFile = File('${legacyPartDir.path}/0.seg');
        await legacySegFile.writeAsBytes(Uint8List(128));
        await File('${legacyPartDir.path}/meta.json').writeAsString('{"version":1}');
        expect(await legacySegFile.exists(), isTrue);

        final store = ChunkedDiskStore();
        await store.ensureV2PartDir(cacheDirPath, legacyKey);
        expect(await legacySegFile.exists(), isFalse);
        expect(await File('${legacyPartDir.path}/meta.json').exists(), isFalse);
      },
    );

    test('concurrent cold-start proxy requests serialize chunk 0 via ExternalChunkLease without corruption', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = _generateMp4Payload(768 * 1024);
      final expectedMd5 = md5.convert(payload).toString();

      server.listen((HttpRequest req) async {
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(HttpHeaders.etagHeader, '"etag-cold-race"');
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final spec = rangeHeader.substring('bytes='.length).split('-');
          final start = int.parse(spec[0]);
          final end = (spec.length < 2 || spec[1].isEmpty)
              ? payload.length - 1
              : int.parse(spec[1]).clamp(0, payload.length - 1);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
          req.response.contentLength = end - start + 1;
          if (req.method != 'HEAD') {
            var pos = start;
            while (pos <= end) {
              final step = (pos + 32 * 1024).clamp(start, end + 1);
              try {
                req.response.add(Uint8List.sublistView(payload, pos, step));
                await req.response.flush();
              } catch (_) {
                break;
              }
              pos = step;
              await Future<void>.delayed(const Duration(milliseconds: 5));
            }
          }
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = payload.length;
          if (req.method != 'HEAD') req.response.add(payload);
        }
        try {
          await req.response.close();
        } catch (_) {}
      });

      final engine = LocalVideoCacheEngine();
      await engine.configure(
        VideoCacheConfig(
          cacheDirectory: '${tempRoot.path}/v3_cold_race',
          enableSegmentedDownload: true,
          concurrentDownloadThreads: 3,
          segmentSizeBytes: 256 * 1024,
          minSegmentedFileSizeBytes: 512 * 1024,
        ),
      );

      try {
        final source = NetworkVideoSource(
          'http://127.0.0.1:${server.port}/cold_race.mp4',
          cacheKey: 'v3-cold-race',
        );
        final target = await engine.resolveForPlayback(source);

        final results = await Future.wait<Uint8List>(<Future<Uint8List>>[
          _httpGetBytes(target.playUrl, rangeStart: 0),
          _httpGetBytes(target.playUrl, rangeStart: 0, rangeEnd: 65535),
        ]);

        expect(md5.convert(results[0]).toString(), equals(expectedMd5));
        expect(results[1], equals(payload.sublist(0, 65536)));

        for (var i = 0; i < 40; i++) {
          if (await engine.isCached(source)) break;
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        expect(await engine.isCached(source), isTrue);
        final promoted = await engine.resolveForPlayback(source);
        final diskBytes = await File.fromUri(Uri.parse(promoted.playUrl)).readAsBytes();
        expect(md5.convert(diskBytes).toString(), equals(expectedMd5));
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('cancelPrecache/cancelAllPrecaches preserve playback chunks and cancelPlaybackChunks preserves precache chunks', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = _generateMp4Payload(512 * 1024);
      final expectedSha1 = sha1.convert(payload).toString();

      server.listen((HttpRequest req) async {
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
        req.response.headers.set(HttpHeaders.etagHeader, '"etag-iso"');
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
          final spec = rangeHeader.substring('bytes='.length).split('-');
          final start = int.parse(spec[0]);
          final end = (spec.length < 2 || spec[1].isEmpty)
              ? payload.length - 1
              : int.parse(spec[1]).clamp(0, payload.length - 1);
          req.response.statusCode = HttpStatus.partialContent;
          req.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${payload.length}',
          );
          req.response.contentLength = end - start + 1;
          if (req.method != 'HEAD') {
            var pos = start;
            while (pos <= end) {
              final step = (pos + 32 * 1024).clamp(start, end + 1);
              try {
                req.response.add(Uint8List.sublistView(payload, pos, step));
                await req.response.flush();
              } catch (_) {
                break;
              }
              pos = step;
              await Future<void>.delayed(const Duration(milliseconds: 15));
            }
          }
        } else {
          req.response.statusCode = HttpStatus.ok;
          req.response.contentLength = payload.length;
          if (req.method != 'HEAD') req.response.add(payload);
        }
        try {
          await req.response.close();
        } catch (_) {}
      });

      final cacheDir = '${tempRoot.path}/v3_cancel_iso';
      await Directory(cacheDir).create(recursive: true);
      final store = ChunkedDiskStore();
      final eviction = CacheEvictionManager(pinRegistry: CachePinRegistry());
      final config = VideoCacheConfig(
        cacheDirectory: cacheDir,
        enableSegmentedDownload: true,
        concurrentDownloadThreads: 2,
        segmentSizeBytes: 256 * 1024,
        minSegmentedFileSizeBytes: 512 * 1024,
        prefetchAheadSegments: 1,
      );
      final scheduler = SegmentedDownloadScheduler(
        store: store,
        eviction: eviction,
        configProvider: () => config,
      );

      try {
        // 1. Playback chunk on keyA survives cancelPrecacheTasks & cancelAllPrecaches.
        final urlA = 'http://127.0.0.1:${server.port}/play_iso.mp4';
        final keyA = VideoCacheKeyUtils.computeSha1Key('iso-play-a');
        final CacheEntryMetadata metaA = (await scheduler.probeMetadata(
          cacheDir: cacheDir,
          cacheKey: keyA,
          url: urlA,
        ))!;
        scheduler.schedulePlaybackWindow(
          cacheDir: cacheDir,
          cacheKey: keyA,
          url: urlA,
          meta: metaA,
          cursorByte: 0,
        );
        await Future<void>.delayed(const Duration(milliseconds: 25));
        scheduler.cancelPrecacheTasks(keyA);
        scheduler.cancelAllPrecaches();

        final ready = await scheduler.waitForChunkData(
          cacheDir: cacheDir,
          cacheKey: keyA,
          url: urlA,
          meta: metaA,
          chunkIndex: 0,
          localOffset: 0,
        );
        expect(ready, isNotNull);
        expect(ready!.availableBytes, greaterThan(0));

        // 2. Precache job on keyB survives cancelPlaybackChunks.
        final urlB = 'http://127.0.0.1:${server.port}/precache_iso.mp4';
        final keyB = VideoCacheKeyUtils.computeSha1Key('iso-precache-b');
        final precacheFuture = scheduler.precache(url: urlB, cacheKey: keyB, cacheDir: cacheDir);
        await Future<void>.delayed(const Duration(milliseconds: 35));
        scheduler.cancelPlaybackChunks(keyB);
        await precacheFuture;

        final completeB = await ChunkedDiskStore.findCompleteFileInDir(cacheDir, keyB);
        expect(completeB, isNotNull);
        expect(sha1.convert(await completeB!.readAsBytes()).toString(), equals(expectedSha1));
      } finally {
        await scheduler.dispose();
        await server.close(force: true);
      }
    });

    test('single-connection precache retries after HTTP 503, emits terminal partial progress on preloadBytes, and triggers eviction', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final payload = _generateMp4Payload(48 * 1024);
      var fullGetAttempts = 0;

      server.listen((HttpRequest req) async {
        final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
        req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
        // Non-Range upstream: probe sends bytes=0-0, single-connection precache sends no Range header.
        if (rangeHeader == null) {
          fullGetAttempts++;
          if (fullGetAttempts == 1) {
            req.response.statusCode = HttpStatus.serviceUnavailable;
            await req.response.close();
            return;
          }
        }
        req.response.statusCode = HttpStatus.ok;
        req.response.contentLength = payload.length;
        if (req.method != 'HEAD') req.response.add(payload);
        await req.response.close();
      });

      final cacheDir = '${tempRoot.path}/v3_single_503';
      await Directory(cacheDir).create(recursive: true);
      final oldKey = VideoCacheKeyUtils.computeSha1Key('old-evictable-entry');
      final oldFile = File('$cacheDir/$oldKey.mp4');
      await oldFile.writeAsBytes(Uint8List(40 * 1024));
      oldFile.setLastModifiedSync(DateTime.now().subtract(const Duration(minutes: 10)));

      final engine = LocalVideoCacheEngine();
      await engine.configure(
        VideoCacheConfig(
          cacheDirectory: cacheDir,
          maxCacheBytes: 45 * 1024,
          maxSingleFileBytes: 100 * 1024,
          enableSegmentedDownload: true,
          maxRetryCount: 2,
          retryBaseDelay: const Duration(milliseconds: 20),
        ),
      );

      try {
        final source = NetworkVideoSource(
          'http://127.0.0.1:${server.port}/norange_503.mp4',
          cacheKey: 'v3-single-503',
        );
        final events = <VideoCacheProgress>[];
        final sub = engine.precacheProgressStream.listen(events.add);

        await engine.precache(source, preloadBytes: 16 * 1024);
        await sub.cancel();

        expect(fullGetAttempts, equals(2));
        expect(events, isNotEmpty);
        expect(events.last.state, equals(VideoCacheState.partial));
        expect(events.last.cachedBytes, equals(16 * 1024));
        expect(events.last.errorMessage, isNull);
        expect(await oldFile.exists(), isFalse);
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test(
      'non-segmented small video with .slice file reports partial state and non-zero cachedBytes',
      () async {
        final upstream = await _CountingUpstreamServer.start();
        final engine = LocalVideoCacheEngine();
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/v3_slice_status',
            enableSegmentedDownload: true,
            minSegmentedFileSizeBytes: 512 * 1024,
          ),
        );

        try {
          final payload = _generateMp4Payload(40 * 1024);
          final url = upstream.registerFile('/small_slice.mp4', payload);
          final source = NetworkVideoSource(url, cacheKey: 'v3-small-slice');
          final target = await engine.resolveForPlayback(source);

          // Non-zero range request creates a .slice file in the non-segmented part directory.
          final tail = await _httpGetBytes(target.playUrl, rangeStart: 30000, rangeEnd: 39999);
          expect(tail, equals(payload.sublist(30000, 40000)));

          final status = await engine.getCacheStatus(source);
          expect(status.state, equals(VideoCacheState.partial));
          expect(status.cachedBytes, equals(10000));
          expect(status.totalBytes, equals(payload.length));
        } finally {
          await engine.dispose();
          await upstream.close();
        }
      },
    );

    test(
      'concurrent full precache upgrades an in-flight or queued partial preloadBytes precache to complete file',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final payload = _generateMp4Payload(512 * 1024); // 2 x 256 KiB chunks
        final expectedSha1 = sha1.convert(payload).toString();

        server.listen((HttpRequest req) async {
          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
          req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          req.response.headers.set(HttpHeaders.etagHeader, '"etag-upgrade"');
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            final spec = rangeHeader.substring('bytes='.length).split('-');
            final start = int.parse(spec[0]);
            final end = (spec.length < 2 || spec[1].isEmpty)
                ? payload.length - 1
                : int.parse(spec[1]).clamp(0, payload.length - 1);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            );
            req.response.contentLength = end - start + 1;
            if (req.method != 'HEAD') {
              var pos = start;
              while (pos <= end) {
                final step = (pos + 64 * 1024).clamp(start, end + 1);
                try {
                  req.response.add(Uint8List.sublistView(payload, pos, step));
                  await req.response.flush();
                } catch (_) {
                  break;
                }
                pos = step;
                await Future<void>.delayed(const Duration(milliseconds: 25));
              }
            }
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = payload.length;
            if (req.method != 'HEAD') req.response.add(payload);
          }
          try {
            await req.response.close();
          } catch (_) {}
        });

        final engine = LocalVideoCacheEngine();
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/v3_upgrade_precache',
            enableSegmentedDownload: true,
            concurrentDownloadThreads: 2,
            segmentSizeBytes: 256 * 1024,
            minSegmentedFileSizeBytes: 512 * 1024,
            maxConcurrentPrecacheTasks: 1,
          ),
        );

        try {
          // 1. In-flight partial precache upgraded concurrently by full precache.
          final sourceActive = NetworkVideoSource(
            'http://127.0.0.1:${server.port}/upgrade_active.mp4',
            cacheKey: 'v3-upgrade-active',
          );
          final partialActive = engine.precache(sourceActive, preloadBytes: 256 * 1024);
          await Future<void>.delayed(const Duration(milliseconds: 30));

          // 2. While sourceActive occupies the single worker slot, queue partial + full for sourceQueued.
          final sourceQueued = NetworkVideoSource(
            'http://127.0.0.1:${server.port}/upgrade_queued.mp4',
            cacheKey: 'v3-upgrade-queued',
          );
          final partialQueued = engine.precache(sourceQueued, preloadBytes: 256 * 1024);
          final fullQueued = engine.precache(sourceQueued);
          final fullActive = engine.precache(sourceActive);

          await Future.wait<void>(<Future<void>>[
            partialActive,
            fullActive,
            partialQueued,
            fullQueued,
          ]);

          expect(await engine.isCached(sourceActive), isTrue);
          final activeTarget = await engine.resolveForPlayback(sourceActive);
          final activeBytes = await File.fromUri(Uri.parse(activeTarget.playUrl)).readAsBytes();
          expect(sha1.convert(activeBytes).toString(), equals(expectedSha1));

          expect(await engine.isCached(sourceQueued), isTrue);
          final queuedTarget = await engine.resolveForPlayback(sourceQueued);
          final queuedBytes = await File.fromUri(Uri.parse(queuedTarget.playUrl)).readAsBytes();
          expect(sha1.convert(queuedBytes).toString(), equals(expectedSha1));
        } finally {
          await engine.dispose();
          await server.close(force: true);
        }
      },
    );

    test(
      'network Motion Photo precache respects enableCache=false and expires cached status/read after maxCacheAge',
      () async {
        final upstream = await _CountingUpstreamServer.start();
        final motionBytes = LivePhotoParser.createMotionPhotoBytes(
          imageBytes: _buildMinimalJpegBytes(),
          videoBytes: _generateMp4Payload(16 * 1024),
          presentationTimestamp: const Duration(milliseconds: 250),
        );
        final motionUrl = upstream.registerFile(
          '/photos/IMG_MOTION.jpg',
          motionBytes,
          contentType: 'image/jpeg',
        );

        final previousConfig = VideoCacheManager.instance.config;
        await VideoCacheManager.instance.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/v3_motion_ttl',
            maxCacheAge: const Duration(milliseconds: 100),
          ),
        );

        try {
          // 1. precache with enableCache: false must be a zero-network no-op.
          final noCacheSource = NetworkVideoSource(motionUrl, enableCache: false);
          await VideoCacheManager.instance.precache(noCacheSource);
          await VideoCacheManager.instance.precache(
            VideoSource.livePhoto(LivePhotoSource.single(noCacheSource)),
          );
          expect(upstream.hitCount, equals(0));
          expect(await VideoCacheManager.instance.isCached(noCacheSource), isFalse);

          // 2. precache with caching enabled downloads and caches the network Motion Photo.
          final cachedSource = NetworkVideoSource(motionUrl);
          await VideoCacheManager.instance.precache(cachedSource);
          expect(upstream.hitCount, equals(1));
          expect(await VideoCacheManager.instance.isCached(cachedSource), isTrue);
          final freshStatus = await VideoCacheManager.instance.getCacheStatus(cachedSource);
          expect(freshStatus.state, equals(VideoCacheState.complete));

          // 3. Once maxCacheAge expires, isCached/getCacheStatus must report expired (notCached)
          // and LivePhotoExtractor must re-fetch instead of serving stale expired cache.
          await Future<void>.delayed(const Duration(milliseconds: 160));
          expect(await VideoCacheManager.instance.isCached(cachedSource), isFalse);
          final expiredStatus = await VideoCacheManager.instance.getCacheStatus(cachedSource);
          expect(expiredStatus.state, equals(VideoCacheState.notCached));

          final hitsBeforeExtract = upstream.hitCount;
          final refreshed = await LivePhotoExtractor.tryExtractFromVideoSource(cachedSource);
          expect(refreshed, isNotNull);
          expect(upstream.hitCount, greaterThan(hitsBeforeExtract));
        } finally {
          await VideoCacheManager.instance.configure(previousConfig);
          await upstream.close();
        }
      },
    );

    test(
      'short cold-start Range winning ExternalChunkLease followed by full stream survives chunk finalization and promotion',
      () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final payload = _generateMp4Payload(768 * 1024); // 3 x 256 KiB chunks
        final expectedSha1 = sha1.convert(payload).toString();

        server.listen((HttpRequest req) async {
          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
          req.response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          req.response.headers.set(HttpHeaders.etagHeader, '"etag-short-first"');
          req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
          if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
            final spec = rangeHeader.substring('bytes='.length).split('-');
            final start = int.parse(spec[0]);
            final end = (spec.length < 2 || spec[1].isEmpty)
                ? payload.length - 1
                : int.parse(spec[1]).clamp(0, payload.length - 1);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/${payload.length}',
            );
            req.response.contentLength = end - start + 1;
            if (req.method != 'HEAD') {
              var pos = start;
              while (pos <= end) {
                final step = (pos + 32 * 1024).clamp(start, end + 1);
                try {
                  req.response.add(Uint8List.sublistView(payload, pos, step));
                  await req.response.flush();
                } catch (_) {
                  break;
                }
                pos = step;
                await Future<void>.delayed(const Duration(milliseconds: 8));
              }
            }
          } else {
            req.response.statusCode = HttpStatus.ok;
            req.response.contentLength = payload.length;
            if (req.method != 'HEAD') req.response.add(payload);
          }
          try {
            await req.response.close();
          } catch (_) {}
        });

        final engine = LocalVideoCacheEngine();
        await engine.configure(
          VideoCacheConfig(
            cacheDirectory: '${tempRoot.path}/v3_short_first_race',
            enableSegmentedDownload: true,
            concurrentDownloadThreads: 3,
            segmentSizeBytes: 256 * 1024,
            minSegmentedFileSizeBytes: 512 * 1024,
          ),
        );

        try {
          final source = NetworkVideoSource(
            'http://127.0.0.1:${server.port}/short_first.mp4',
            cacheKey: 'v3-short-first',
          );
          final target = await engine.resolveForPlayback(source);

          // Launch short probe Range first so it deterministically wins chunk 0 ExternalChunkLease,
          // then start full Range stream while chunk 0 transitions from lease -> worker -> finalize -> promote.
          final shortFuture = _httpGetBytes(target.playUrl, rangeStart: 0, rangeEnd: 65535);
          await Future<void>.delayed(const Duration(milliseconds: 5));
          final fullFuture = _httpGetBytes(target.playUrl, rangeStart: 0);

          final results = await Future.wait<Uint8List>(<Future<Uint8List>>[
            shortFuture,
            fullFuture,
          ]);
          expect(results[0], equals(payload.sublist(0, 65536)));
          expect(sha1.convert(results[1]).toString(), equals(expectedSha1));
          expect(await engine.isCached(source), isTrue);
        } finally {
          await engine.dispose();
          await server.close(force: true);
        }
      },
    );
  });
}
