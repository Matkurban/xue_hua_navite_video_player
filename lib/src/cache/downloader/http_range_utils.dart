import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../../data/models/video_cache_config.dart';
import '../video_cache_types.dart';

/// 默认用于上游媒体 HTTP 请求的跨平台桌面浏览器 User-Agent 字符串。
///
/// Default cross-platform desktop browser User-Agent header for upstream media requests.
const String kDefaultCacheUserAgent =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 '
    '(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36';

/// RFC 7233 `Range` 请求头解析结果模型。
///
/// Parsed result of an RFC 7233 HTTP `Range` request header.
class ParsedByteRange {
  /// 请求范围超出文件总长度时返回的 `416 Range Not Satisfiable` 哨兵实例。
  ///
  /// Sentinel instance indicating an unsatisfiable `416` byte range.
  static const ParsedByteRange unsatisfiable = ParsedByteRange(null, isUnsatisfiable: true);

  /// 解析后的半开字节区间 `[start, end)`；不可满足时为 `null`。
  ///
  /// Parsed half-open byte interval `[start, end)`, or `null` if unsatisfiable.
  final ByteInterval? interval;

  /// 当前范围是否不可满足（应返回 HTTP 416）。
  ///
  /// Whether the requested byte range is unsatisfiable (HTTP 416).
  final bool isUnsatisfiable;

  /// 创建 `Range` 解析结果对象。
  ///
  /// Creates a [ParsedByteRange].
  ///
  /// - [interval]：解析后的有效半开字节区间。Parsed valid half-open byte interval.
  /// - [isUnsatisfiable]：是否为 416 不可满足范围。Whether the range is unsatisfiable.
  const ParsedByteRange(this.interval, {this.isUnsatisfiable = false});
}

/// RFC 7233 `Content-Range` 响应头解析结果模型（如 `bytes 0-1023/4096`）。
///
/// Parsed representation of an RFC 7233 HTTP `Content-Range` response header.
class ParsedContentRange {
  /// 响应数据起始字节偏移量（包含）。
  ///
  /// Inclusive starting byte offset of the response slice.
  final int start;

  /// 响应数据结束字节偏移量（包含）。
  ///
  /// Inclusive ending byte offset of the response slice.
  final int endInclusive;

  /// 完整资源的总字节长度（若服务端返回 `*` 则为 `-1`）。
  ///
  /// Total resource length in bytes, or `-1` when reported as `*`.
  final int totalLength;

  /// 创建 `Content-Range` 解析结果对象。
  ///
  /// Creates a [ParsedContentRange].
  ///
  /// - [start]：起始偏移（包含）。Inclusive start byte offset.
  /// - [endInclusive]：结束偏移（包含）。Inclusive end byte offset.
  /// - [totalLength]：总长度（未知时为 `-1`）。Total length (`-1` if `*`).
  const ParsedContentRange({
    required this.start,
    required this.endInclusive,
    required this.totalLength,
  });
}

/// HTTP Range 解析、请求头合并、MIME 推断与指数退避重试工具集。
///
/// Utility helpers for RFC 7233 Range/Content-Range parsing, case-insensitive
/// HTTP header merging, MIME lookup, and exponential retry backoff.
abstract final class HttpRangeUtils {
  static final Random _jitterRng = Random();

  /// 合并全局默认请求头 [defaultHeaders] 与单源请求头 [sourceHeaders]（单源按大小写不敏感优先覆盖）。
  ///
  /// Merges [defaultHeaders] with [sourceHeaders], letting [sourceHeaders] override
  /// global defaults case-insensitively.
  ///
  /// - [defaultHeaders]：全局默认 HTTP 请求头映射。Global default HTTP headers.
  /// - [sourceHeaders]：单媒体源自定义 HTTP 请求头映射。Per-source custom HTTP headers.
  ///
  /// 返回值 / Returns：合并后的新请求头映射（含默认 User-Agent 兜底）。Merged header map.
  static Map<String, String> mergeHeaders(
    Map<String, String>? defaultHeaders,
    Map<String, String>? sourceHeaders,
  ) {
    final merged = <String, String>{};
    final lowerKeyToActual = <String, String>{};

    void putAll(Map<String, String>? map) {
      if (map == null) return;
      map.forEach((key, value) {
        final lower = key.toLowerCase();
        final existingKey = lowerKeyToActual[lower];
        if (existingKey != null && existingKey != key) {
          merged.remove(existingKey);
        }
        lowerKeyToActual[lower] = key;
        merged[key] = value;
      });
    }

    putAll(defaultHeaders);
    putAll(sourceHeaders);

    if (!lowerKeyToActual.containsKey('user-agent')) {
      merged[HttpHeaders.userAgentHeader] = kDefaultCacheUserAgent;
    }
    return merged;
  }

  /// 将合并后的请求头应用到 [HttpClientRequest]。
  ///
  /// Applies merged default and per-source HTTP headers to [request].
  ///
  /// - [request]：目标 `dart:io` HTTP 请求。Target `dart:io` HTTP request.
  /// - [defaultHeaders]：全局默认请求头。Global default headers.
  /// - [sourceHeaders]：单源请求头。Per-source headers.
  static void applyHeaders(
    HttpClientRequest request, {
    Map<String, String>? defaultHeaders,
    Map<String, String>? sourceHeaders,
  }) {
    final headers = mergeHeaders(defaultHeaders, sourceHeaders);
    headers.forEach((key, value) {
      request.headers.set(key, value);
    });
  }

  /// 解析客户端请求中的 `Range: bytes=...` 头部并结合 [totalLength] 计算半开区间。
  ///
  /// Parses an HTTP `Range: bytes=...` request header against [totalLength].
  ///
  /// - [rangeHeader]：原始 `Range` 请求头字符串。Raw `Range` header value.
  /// - [totalLength]：已知媒体总长度（字节）。Known total media byte length.
  ///
  /// 返回值 / Returns：解析后的 [ParsedByteRange]；无 Range 头或格式非 bytes 时返回 `null`。
  /// Parsed [ParsedByteRange], or `null` if absent/unrecognized.
  static ParsedByteRange? parseRangeHeader(String? rangeHeader, int totalLength) {
    if (rangeHeader == null || !rangeHeader.startsWith('bytes=')) {
      return null;
    }
    final spec = rangeHeader.substring('bytes='.length).split(',').first.trim();
    final parts = spec.split('-');
    if (parts.length != 2) return null;

    int? start = parts[0].isEmpty ? null : int.tryParse(parts[0]);
    int? end = parts[1].isEmpty ? null : int.tryParse(parts[1]);

    if (start == null && end != null) {
      if (end <= 0) return ParsedByteRange.unsatisfiable;
      start = (totalLength - end).clamp(0, totalLength);
      end = totalLength - 1;
    } else if (start != null) {
      end = (end == null || end >= totalLength) ? (totalLength - 1) : end;
    } else {
      return null;
    }

    if (start < 0 || start >= totalLength || end < start) {
      return ParsedByteRange.unsatisfiable;
    }
    return ParsedByteRange(ByteInterval(start, end + 1));
  }

  /// 解析客户端原始 `Range` 请求头的起始与可选结束偏移（不依赖已知总长度）。
  ///
  /// Parses raw start and optional inclusive end offsets from a `Range` header
  /// without requiring a known total length.
  ///
  /// - [rangeHeader]：原始 `Range` 头字符串。Raw `Range` header string.
  ///
  /// 返回值 / Returns：`(start, endInclusive)` 记录元组；非前缀范围或解析失败返回 `null`。
  /// `(start, endInclusive)` record, or `null` if invalid or suffix range.
  static ({int start, int? endInclusive})? parseRawRangeOffsets(String? rangeHeader) {
    if (rangeHeader == null || !rangeHeader.startsWith('bytes=')) return null;
    final spec = rangeHeader.substring('bytes='.length).split(',').first.trim();
    if (spec.startsWith('-')) return null;
    final parts = spec.split('-');
    if (parts.length != 2) return null;
    final start = int.tryParse(parts[0]);
    if (start == null || start < 0) return null;
    final end = parts[1].isEmpty ? null : int.tryParse(parts[1]);
    if (end != null && end < start) return null;
    return (start: start, endInclusive: end);
  }

  /// 解析上游响应的 `Content-Range` 头部（如 `bytes 0-1023/987654`）。
  ///
  /// Parses an upstream HTTP `Content-Range` header (e.g. `bytes 0-1023/987654`).
  ///
  /// - [header]：原始 `Content-Range` 响应头值。Raw `Content-Range` header value.
  ///
  /// 返回值 / Returns：解析成功返回 [ParsedContentRange]，格式不符返回 `null`。
  /// Parsed [ParsedContentRange], or `null` if invalid.
  static ParsedContentRange? parseContentRange(String? header) {
    if (header == null) return null;
    final trimmed = header.trim();
    if (!trimmed.toLowerCase().startsWith('bytes ')) return null;
    final body = trimmed.substring(6).trim();
    final slash = body.indexOf('/');
    if (slash <= 0 || slash >= body.length - 1) return null;

    final rangePart = body.substring(0, slash).trim();
    final totalPart = body.substring(slash + 1).trim();
    final dash = rangePart.indexOf('-');
    if (dash <= 0 || dash >= rangePart.length - 1) return null;

    final start = int.tryParse(rangePart.substring(0, dash).trim());
    final endInclusive = int.tryParse(rangePart.substring(dash + 1).trim());
    if (start == null || endInclusive == null || start < 0 || endInclusive < start) {
      return null;
    }

    final totalLength = totalPart == '*' ? -1 : (int.tryParse(totalPart) ?? -1);
    return ParsedContentRange(start: start, endInclusive: endInclusive, totalLength: totalLength);
  }

  /// 判断 HTTP 状态码 [statusCode] 是否属于可退避重试的瞬时服务端/限流错误。
  ///
  /// Returns `true` if HTTP [statusCode] is a transient retryable error (`408`, `429`, `5xx`).
  ///
  /// - [statusCode]：HTTP 响应状态码。HTTP status code.
  ///
  /// 返回值 / Returns：可重试返回 `true`，不可重试返回 `false`。`true` if retryable.
  static bool isRetryableStatusCode(int statusCode) {
    return statusCode == HttpStatus.requestTimeout ||
        statusCode == HttpStatus.tooManyRequests ||
        (statusCode >= 500 && statusCode < 600);
  }

  /// 判断异常对象 [error] 是否属于可退避重试的瞬时网络 I/O 错误。
  ///
  /// Returns `true` if [error] represents a transient retryable network or timeout failure.
  ///
  /// - [error]：捕获的异常对象。Caught exception object.
  ///
  /// 返回值 / Returns：可重试返回 `true`，否则返回 `false`。`true` if retryable.
  static bool isRetryableError(Object error) {
    return error is SocketException ||
        error is TimeoutException ||
        error is HttpException ||
        error is HandshakeException;
  }

  /// 计算第 [attempt] 次重试的指数退避延迟时间（含 0~25% 随机抖动）。
  ///
  /// Computes exponential retry backoff delay (`base * 2^(attempt - 1)` plus jitter).
  ///
  /// - [baseDelay]：基础退避延迟。Base backoff duration.
  /// - [attempt]：从 1 开始的重试次数。One-based retry attempt number.
  ///
  /// 返回值 / Returns：本次重试前应等待的 [Duration]。Backoff [Duration] before retry.
  static Duration computeBackoffDelay(Duration baseDelay, int attempt) {
    if (baseDelay <= Duration.zero) return Duration.zero;
    final shift = (attempt - 1).clamp(0, 6);
    final expMs = baseDelay.inMilliseconds * (1 << shift);
    final jitterMs = expMs > 0 ? _jitterRng.nextInt(max(1, expMs ~/ 4)) : 0;
    return Duration(milliseconds: expMs + jitterMs);
  }

  /// 判断当前媒体在配置 [config] 下是否满足启用多线程分片下载的条件。
  ///
  /// Returns `true` if multi-threaded segmented downloading should be used for a
  /// media entry with [totalLength] and [supportsRange] under [config].
  ///
  /// - [config]：当前全局缓存配置。Active [VideoCacheConfig].
  /// - [totalLength]：已知媒体总长度（字节）。Known total media size in bytes.
  /// - [supportsRange]：上游是否支持 `Range` 字节范围请求。Whether upstream supports ranges.
  /// - [effectiveSpanBytes]：可选实际下载字节跨度（如部分 `preloadBytes`）。Optional effective span.
  ///
  /// 返回值 / Returns：满足多线程分片条件返回 `true`，否则回退单连接。`true` for segmented mode.
  static bool shouldUseSegmentedDownload({
    required VideoCacheConfig config,
    required int totalLength,
    required bool supportsRange,
    int? effectiveSpanBytes,
  }) {
    if (!config.enableSegmentedDownload) return false;
    if (config.concurrentDownloadThreads <= 1) return false;
    if (!supportsRange) return false;
    if (totalLength <= 0 || totalLength > config.maxSingleFileBytes) return false;
    final span = effectiveSpanBytes ?? totalLength;
    if (span < config.minSegmentedFileSizeBytes) return false;
    return span > config.segmentSizeBytes;
  }

  /// 根据容器扩展名 [ext] 返回对应的标准媒体 MIME 类型字符串。
  ///
  /// Maps a canonical media container extension [ext] (with leading `.`) to its MIME type.
  ///
  /// - [ext]：容器扩展名（如 `.mp4`、`.mov`、`.mp3`）。Container file extension.
  ///
  /// 返回值 / Returns：标准 MIME Content-Type 字符串。Standard MIME Content-Type string.
  static String mimeFromExtension(String ext) {
    return switch (ext.toLowerCase()) {
      '.mov' => 'video/quicktime',
      '.m4v' => 'video/x-m4v',
      '.webm' => 'video/webm',
      '.mkv' => 'video/x-matroska',
      '.avi' => 'video/x-msvideo',
      '.flv' => 'video/x-flv',
      '.ts' => 'video/mp2t',
      '.3gp' => 'video/3gpp',
      '.mp3' => 'audio/mpeg',
      '.m4a' => 'audio/mp4',
      '.aac' => 'audio/aac',
      '.wav' => 'audio/wav',
      '.ogg' => 'audio/ogg',
      '.flac' => 'audio/flac',
      _ => 'video/mp4',
    };
  }
}
