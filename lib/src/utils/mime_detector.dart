/// MIME 类型检测器，根据文件扩展名、协议或 `data:` URI 推断媒体类型。
///
/// MIME type detector that infers media types from file extensions, `data:` URIs,
/// or `livephoto://` schemes.
class MimeDetector {
  static const _extensionMap = {
    '.mp4': 'video/mp4',
    '.m4v': 'video/mp4',
    '.mkv': 'video/x-matroska',
    '.webm': 'video/webm',
    '.avi': 'video/x-msvideo',
    '.mov': 'video/quicktime',
    '.flv': 'video/x-flv',
    '.wmv': 'video/x-ms-wmv',
    '.ts': 'video/mp2t',
    '.mp3': 'audio/mpeg',
    '.m4a': 'audio/mp4',
    '.aac': 'audio/aac',
    '.ogg': 'audio/ogg',
    '.opus': 'audio/opus',
    '.wav': 'audio/wav',
    '.flac': 'audio/flac',
    '.wma': 'audio/x-ms-wma',
  };

  static const _imageExtensions = <String>[
    '.jpg',
    '.jpeg',
    '.heic',
    '.heif',
    '.avif',
    '.png',
    '.webp',
    '.pvt',
  ];

  /// 根据 [url] 或文件路径推断 MIME 类型；无法识别时返回 `'application/octet-stream'`。
  ///
  /// - [url]：媒体 URL、文件路径、`data:` URI 或 `livephoto://` 标识。
  /// - 返回值：推断出的标准 MIME 类型字符串。
  ///
  /// Detects the MIME type from [url], returning `'application/octet-stream'` when unknown.
  static String detect(String url) {
    if (url.startsWith('livephoto://')) {
      return 'video/mp4';
    }
    if (url.startsWith('data:')) {
      final comma = url.indexOf(',');
      if (comma == -1) return 'application/octet-stream';
      final semicolon = url.indexOf(';');
      final end = (semicolon != -1 && semicolon < comma) ? semicolon : comma;
      if (end > 5) {
        return url.substring(5, end);
      }
      return 'application/octet-stream';
    }

    final path = _extractPathForExtension(url).toLowerCase();
    for (final entry in _extensionMap.entries) {
      if (path.endsWith(entry.key)) return entry.value;
    }
    return 'application/octet-stream';
  }

  /// 判断路径或 [url] 是否为可能携带动态照片的静态图片或 `.pvt` 包扩展名。
  ///
  /// - [url]：待检测的路径或 URL。
  /// - 返回值：命中图片扩展名、`.pvt` 或 `livephoto://` 时返回 `true`。
  ///
  /// Returns `true` if [url] ends with an image or `.pvt` Live Photo bundle extension.
  static bool isCandidateLivePhotoContainer(String url) {
    if (url.startsWith('livephoto://')) return true;
    final path = _extractPathForExtension(url).toLowerCase();
    for (final ext in _imageExtensions) {
      if (path.endsWith(ext)) return true;
    }
    return false;
  }

  static String _extractPathForExtension(String url) {
    final lower = url.toLowerCase();
    if (lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('rtsp://') ||
        lower.startsWith('rtmp://') ||
        lower.startsWith('mms://') ||
        lower.startsWith('blob:')) {
      final uri = Uri.tryParse(url);
      if (uri != null) return uri.path;
      final q = url.indexOf('?');
      final h = url.indexOf('#');
      var cut = url.length;
      if (q != -1 && q < cut) cut = q;
      if (h != -1 && h < cut) cut = h;
      return url.substring(0, cut);
    }
    if (lower.startsWith('file://')) {
      if (!url.contains('#') && !url.contains('?')) {
        final uri = Uri.tryParse(url);
        if (uri != null && uri.path.isNotEmpty) {
          return uri.path;
        }
      }
      return url.substring('file://'.length);
    }
    return url;
  }

  /// 判断 [mimeType] 是否为视频类型（以 `'video/'` 开头）。
  ///
  /// Checks whether [mimeType] represents a video MIME type (`video/*`).
  static bool isVideo(String mimeType) => mimeType.startsWith('video/');

  /// 判断 [mimeType] 是否为音频类型（以 `'audio/'` 开头）。
  ///
  /// Checks whether [mimeType] represents an audio MIME type (`audio/*`).
  static bool isAudio(String mimeType) => mimeType.startsWith('audio/');
}
