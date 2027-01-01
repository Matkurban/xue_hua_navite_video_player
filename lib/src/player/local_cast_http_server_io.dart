import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../utils/mime_detector.dart';

/// 轻量级局域网单文件 HTTP Range 媒体代理服务。
///
/// 用于在投屏本地文件（`VideoSource.file`）或已解压资源（`VideoSource.asset`）时，
/// 为只接受 `http://` 地址的远端接收器（如 Android Google Cast、Windows Cast）
/// 提供支持 `206 Partial Content` 字节范围拖动（Seek）的局域网流地址。
///
/// Lightweight in-process LAN HTTP Range server for casting local files and
/// extracted assets to remote receivers that require an `http://` URL.
class LocalCastHttpServer {
  HttpServer? _server;
  File? _activeFile;
  String? _activeToken;
  String? _activeMimeType;
  String? _servingUrl;
  int _generation = 0;

  /// 当前正在提供服务的局域网 HTTP URL（未启动时为 `null`）。
  ///
  /// Currently active LAN HTTP URL, or `null` when stopped.
  String? get servingUrl => _servingUrl;

  /// 绑定指定 IP 地址（默认 `InternetAddress.anyIPv4`，测试时可传入 `loopbackIPv4`）。
  ///
  /// Optional bind address (defaults to `InternetAddress.anyIPv4`).
  final InternetAddress? bindAddress;

  /// 覆盖对外暴露的主机 IP 字符串（主要用于单元测试）。
  ///
  /// Optional host IP override (primarily for unit tests).
  final String? overrideHostIp;

  /// 创建局域网本地投屏 HTTP 服务实例。
  ///
  /// Creates a [LocalCastHttpServer] with optional [bindAddress] and [overrideHostIp].
  LocalCastHttpServer({this.bindAddress, this.overrideHostIp});

  /// 将本地文件或 `file://` URI（[nativeUrl]）映射为局域网 HTTP Range 流地址。
  ///
  /// Starts or reuses the LAN HTTP server for [nativeUrl] (using optional [mimeType])
  /// and returns `http://<lan-ip>:<port>/cast/<token>.<ext>`, or `null` if unavailable.
  Future<String?> serveLocalFileUrl(String nativeUrl, {String? mimeType}) async {
    final int gen = _generation;
    final filePath = _extractFilePath(nativeUrl);
    if (filePath == null) return null;

    final file = File(filePath);
    if (!await file.exists() || gen != _generation) return null;

    final hostIp = overrideHostIp ?? await _resolveLanIpv4();
    if (hostIp == null || hostIp.isEmpty || gen != _generation) return null;

    await _ensureServerStarted(gen);
    final server = _server;
    if (server == null || gen != _generation) return null;

    _activeFile = file;
    _activeMimeType = mimeType ?? MimeDetector.detect(filePath);
    final ext = _extensionOf(filePath);
    _activeToken = '${_randomHex(16)}$ext';
    _servingUrl = 'http://$hostIp:${server.port}/cast/$_activeToken';
    return _servingUrl;
  }

  /// 停止 HTTP 服务并释放端口。
  Future<void> stop() async {
    _generation++;
    _activeFile = null;
    _activeToken = null;
    _activeMimeType = null;
    _servingUrl = null;
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
    }
  }

  Future<void> _ensureServerStarted(int gen) async {
    if (_server != null || gen != _generation) return;
    final addr = bindAddress ?? InternetAddress.anyIPv4;
    final server = await HttpServer.bind(addr, 0, shared: true);
    if (gen != _generation) {
      try {
        await server.close(force: true);
      } catch (_) {}
      return;
    }
    if (_server != null) {
      try {
        await server.close(force: true);
      } catch (_) {}
      return;
    }
    _server = server;
    server.listen(_handleRequest, onError: (_) {}, cancelOnError: false);
  }

  Future<void> _handleRequest(HttpRequest request) async {
    final response = request.response;
    try {
      final file = _activeFile;
      final token = _activeToken;
      final expectedPath = token != null ? '/cast/$token' : null;
      if (file == null || expectedPath == null || request.uri.path != expectedPath) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      if (request.method != 'GET' && request.method != 'HEAD') {
        response.statusCode = HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }

      if (!await file.exists()) {
        response.statusCode = HttpStatus.notFound;
        await response.close();
        return;
      }

      final totalLength = await file.length();
      final contentType = _activeMimeType ?? 'video/mp4';

      response.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
      response.headers.set(HttpHeaders.contentTypeHeader, contentType);
      response.headers.set('Access-Control-Allow-Origin', '*');

      final rangeHeader = request.headers.value(HttpHeaders.rangeHeader);
      if (rangeHeader != null && rangeHeader.startsWith('bytes=')) {
        final rangeSpec = rangeHeader.substring('bytes='.length).split(',').first.trim();
        final parts = rangeSpec.split('-');
        if (parts.length == 2) {
          int? start = parts[0].isEmpty ? null : int.tryParse(parts[0]);
          int? end = parts[1].isEmpty ? null : int.tryParse(parts[1]);

          if (start == null && end != null) {
            // Suffix byte range: bytes=-500
            start = (totalLength - end).clamp(0, totalLength);
            end = totalLength - 1;
          } else {
            start ??= 0;
            end = (end == null || end >= totalLength) ? (totalLength - 1) : end;
          }

          if (start < 0 || start >= totalLength || end < start) {
            response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
            response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$totalLength');
            await response.close();
            return;
          }

          final chunkLength = end - start + 1;
          response.statusCode = HttpStatus.partialContent;
          response.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/$totalLength');
          response.contentLength = chunkLength;

          if (request.method == 'HEAD') {
            await response.close();
            return;
          }

          await response.addStream(file.openRead(start, end + 1));
          await response.close();
          return;
        }
      }

      response.statusCode = HttpStatus.ok;
      response.contentLength = totalLength;
      if (request.method == 'HEAD') {
        await response.close();
        return;
      }
      await response.addStream(file.openRead());
      await response.close();
    } catch (_) {
      try {
        await response.close();
      } catch (_) {}
    }
  }

  static String? _extractFilePath(String url) {
    if (url.startsWith('file://')) {
      try {
        return Uri.parse(url).toFilePath();
      } catch (_) {
        return url.substring('file://'.length);
      }
    }
    if (url.startsWith('/')) {
      return url;
    }
    // Windows drive path (e.g. C:\...)
    if (RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(url)) {
      return url;
    }
    return null;
  }

  static String _extensionOf(String path) {
    final slashIdx = path.replaceAll('\\', '/').lastIndexOf('/');
    final fileName = slashIdx >= 0 ? path.substring(slashIdx + 1) : path;
    final dotIdx = fileName.lastIndexOf('.');
    if (dotIdx <= 0) return '.mp4';
    return fileName.substring(dotIdx);
  }

  static String _randomHex(int length) {
    final rng = Random.secure();
    const chars = '0123456789abcdef';
    return List.generate(length, (_) => chars[rng.nextInt(chars.length)]).join();
  }

  static Future<String?> _resolveLanIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(
        includeLoopback: false,
        type: InternetAddressType.IPv4,
      );
      String? fallbackIp;
      for (final iface in interfaces) {
        final name = iface.name.toLowerCase();
        // Skip virtual/tunnel interfaces when possible
        final isVirtual =
            name.startsWith('tun') ||
            name.startsWith('tap') ||
            name.startsWith('utun') ||
            name.startsWith('docker') ||
            name.startsWith('veth') ||
            name.startsWith('vmnet');
        for (final addr in iface.addresses) {
          if (addr.isLoopback) continue;
          final ip = addr.address;
          if (!isVirtual &&
              (ip.startsWith('192.168.') || ip.startsWith('10.') || ip.startsWith('172.'))) {
            return ip;
          }
          fallbackIp ??= ip;
        }
      }
      return fallbackIp;
    } catch (_) {
      return null;
    }
  }
}
