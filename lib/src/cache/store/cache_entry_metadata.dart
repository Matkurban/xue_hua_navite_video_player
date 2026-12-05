import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// 分片磁盘缓存条目元数据（统一 Schema v2 协议，跨 Android / iOS / macOS / Windows / Linux 保持一致）。
///
/// Metadata model for an in-progress segmented disk cache entry (unified Schema v2
/// protocol shared identically across Android, iOS, macOS, Windows, and Linux).
class CacheEntryMetadata {
  /// 当前磁盘分片协议版本号（固定为 `2`）。
  ///
  /// Current on-disk segmented storage schema version (fixed at `2`).
  static const int currentSchemaVersion = 2;

  /// 元数据协议版本号（`2`）。
  ///
  /// Metadata schema version (`2`).
  final int schemaVersion;

  /// 原始远程媒体 URL。
  ///
  /// Original remote media URL.
  final String url;

  /// 媒体文件总字节数（未知时为 `-1`）。
  ///
  /// Total media byte length (`-1` when unknown).
  final int totalLength;

  /// 固定分片大小（字节）。
  ///
  /// Fixed chunk size in bytes.
  final int chunkSize;

  /// 总分片数量（`ceil(totalLength / chunkSize)`，未知长度时为 `0`）。
  ///
  /// Total number of chunks (`ceil(totalLength / chunkSize)`, or `0` when length is unknown).
  final int chunkCount;

  /// 媒体 MIME Content-Type（如 `video/mp4`）。
  ///
  /// Media MIME Content-Type (e.g. `video/mp4`).
  final String contentType;

  /// 规范化容器扩展名（带 `.` 前缀，如 `.mp4`）。
  ///
  /// Canonical container extension with leading dot (e.g. `.mp4`).
  final String ext;

  /// 上游响应的 `ETag` 实体标识头（可选）。
  ///
  /// Optional upstream `ETag` validator header.
  final String? etag;

  /// 上游响应的 `Last-Modified` 最后修改时间头（可选）。
  ///
  /// Optional upstream `Last-Modified` validator header.
  final String? lastModified;

  /// 上游服务器是否确认支持字节范围请求（`206 Partial Content` 或 `Accept-Ranges: bytes`）。
  ///
  /// Whether the upstream server confirmed byte-range support (`206` or `Accept-Ranges: bytes`).
  final bool supportsRange;

  /// 元数据首次创建时间戳（Unix 毫秒）。
  ///
  /// Creation timestamp in Unix epoch milliseconds.
  final int createdAtMs;

  /// 元数据最近更新时间戳（Unix 毫秒）。
  ///
  /// Last update timestamp in Unix epoch milliseconds.
  final int updatedAtMs;

  /// 创建 Schema v2 分片缓存条目元数据对象。
  ///
  /// Creates a Schema v2 [CacheEntryMetadata] instance.
  ///
  /// - [url]：原始媒体 URL。Original media URL.
  /// - [totalLength]：媒体总字节数。Total byte length.
  /// - [chunkSize]：固定分片大小（字节）。Fixed chunk size in bytes.
  /// - [chunkCount]：总分片数量。Total chunk count.
  /// - [contentType]：媒体 MIME 类型。Media MIME type.
  /// - [ext]：容器扩展名（含 `.` 前缀）。Container extension with leading dot.
  /// - [etag]：可选 `ETag` 头。Optional `ETag` header.
  /// - [lastModified]：可选 `Last-Modified` 头。Optional `Last-Modified` header.
  /// - [supportsRange]：是否支持 `Range` 请求。Whether byte ranges are supported.
  /// - [createdAtMs]：创建时间戳（Unix 毫秒）。Creation timestamp in epoch ms.
  /// - [updatedAtMs]：更新时间戳（Unix 毫秒）。Update timestamp in epoch ms.
  /// - [schemaVersion]：协议版本号，默认 [currentSchemaVersion]。Schema version.
  const CacheEntryMetadata({
    this.schemaVersion = currentSchemaVersion,
    required this.url,
    required this.totalLength,
    required this.chunkSize,
    required this.chunkCount,
    required this.contentType,
    required this.ext,
    this.etag,
    this.lastModified,
    required this.supportsRange,
    required this.createdAtMs,
    required this.updatedAtMs,
  });

  /// 根据总长度与分片大小计算总分片数量。
  ///
  /// Computes total chunk count from [totalLength] and [chunkSize].
  ///
  /// - [totalLength]：媒体总字节数。Total byte length.
  /// - [chunkSize]：单个分片大小（字节）。Chunk size in bytes.
  ///
  /// 返回值 / Returns：分片总数（`totalLength <= 0` 时返回 `0`）。Total chunk count (`0` if length unknown).
  static int computeChunkCount(int totalLength, int chunkSize) {
    if (totalLength <= 0 || chunkSize <= 0) return 0;
    return (totalLength + chunkSize - 1) ~/ chunkSize;
  }

  /// 计算指定分片 [chunkIndex] 的全局起始字节偏移量（包含）。
  ///
  /// Computes the inclusive global starting byte offset for [chunkIndex].
  ///
  /// - [chunkIndex]：从 0 开始的分片索引。Zero-based chunk index.
  ///
  /// 返回值 / Returns：全局起始字节偏移量。Global inclusive start byte offset.
  int chunkStartOffset(int chunkIndex) => chunkIndex * chunkSize;

  /// 计算指定分片 [chunkIndex] 的全局结束字节偏移量（不包含）。
  ///
  /// Computes the exclusive global ending byte offset for [chunkIndex].
  ///
  /// - [chunkIndex]：从 0 开始的分片索引。Zero-based chunk index.
  ///
  /// 返回值 / Returns：全局结束字节偏移量。Global exclusive end byte offset.
  int chunkEndExclusive(int chunkIndex) {
    if (totalLength <= 0) return (chunkIndex + 1) * chunkSize;
    return min(totalLength, (chunkIndex + 1) * chunkSize);
  }

  /// 计算指定分片 [chunkIndex] 的期望精确字节长度。
  ///
  /// Computes the exact expected byte length for [chunkIndex].
  ///
  /// - [chunkIndex]：从 0 开始的分片索引。Zero-based chunk index.
  ///
  /// 返回值 / Returns：该分片的精确字节长度（越界时返回 `0`）。Expected byte length (`0` if out of bounds).
  int expectedChunkLength(int chunkIndex) {
    if (chunkIndex < 0 || totalLength <= 0) return 0;
    final start = chunkStartOffset(chunkIndex);
    if (start >= totalLength) return 0;
    return chunkEndExclusive(chunkIndex) - start;
  }

  /// 检查上游新返回的校验头或总长度是否与当前元数据冲突（用于断点续传内容一致性保护）。
  ///
  /// Checks whether newly observed upstream validators or length conflict with this metadata.
  ///
  /// - [newEtag]：上游新返回的 `ETag` 头。Newly observed `ETag` header.
  /// - [newLastModified]：上游新返回的 `Last-Modified` 头。Newly observed `Last-Modified` header.
  /// - [newTotalLength]：上游新返回的媒体总长度。Newly observed total byte length.
  ///
  /// 返回值 / Returns：若存在版本/长度冲突返回 `true`，否则返回 `false`。
  /// `true` if a content version or length mismatch is detected; `false` otherwise.
  bool conflictsWith({String? newEtag, String? newLastModified, int? newTotalLength}) {
    if (newTotalLength != null &&
        newTotalLength > 0 &&
        totalLength > 0 &&
        newTotalLength != totalLength) {
      return true;
    }
    if (newEtag != null &&
        newEtag.isNotEmpty &&
        etag != null &&
        etag!.isNotEmpty &&
        newEtag != etag) {
      return true;
    }
    if (newLastModified != null &&
        newLastModified.isNotEmpty &&
        lastModified != null &&
        lastModified!.isNotEmpty &&
        newLastModified != lastModified) {
      return true;
    }
    return false;
  }

  /// 创建替换部分字段后的新元数据副本。
  ///
  /// Creates a copy of this metadata with selected fields replaced.
  ///
  /// - [url]：替换后的 URL。Updated URL.
  /// - [totalLength]：替换后的总长度。Updated total length.
  /// - [chunkSize]：替换后的分片大小。Updated chunk size.
  /// - [chunkCount]：替换后的总分片数。Updated chunk count.
  /// - [contentType]：替换后的 MIME 类型。Updated MIME type.
  /// - [ext]：替换后的容器扩展名。Updated extension.
  /// - [etag]：替换后的 `ETag`。Updated `ETag`.
  /// - [lastModified]：替换后的 `Last-Modified`。Updated `Last-Modified`.
  /// - [supportsRange]：替换后的 `Range` 支持标记。Updated range-support flag.
  /// - [updatedAtMs]：替换后的更新时间戳。Updated timestamp in epoch ms.
  ///
  /// 返回值 / Returns：更新后的 [CacheEntryMetadata] 副本。Updated [CacheEntryMetadata] copy.
  CacheEntryMetadata copyWith({
    String? url,
    int? totalLength,
    int? chunkSize,
    int? chunkCount,
    String? contentType,
    String? ext,
    String? etag,
    String? lastModified,
    bool? supportsRange,
    int? updatedAtMs,
  }) {
    final nextTotal = totalLength ?? this.totalLength;
    final nextChunkSize = chunkSize ?? this.chunkSize;
    return CacheEntryMetadata(
      schemaVersion: schemaVersion,
      url: url ?? this.url,
      totalLength: nextTotal,
      chunkSize: nextChunkSize,
      chunkCount: chunkCount ?? computeChunkCount(nextTotal, nextChunkSize),
      contentType: contentType ?? this.contentType,
      ext: ext ?? this.ext,
      etag: etag ?? this.etag,
      lastModified: lastModified ?? this.lastModified,
      supportsRange: supportsRange ?? this.supportsRange,
      createdAtMs: createdAtMs,
      updatedAtMs: updatedAtMs ?? this.updatedAtMs,
    );
  }

  /// 序列化为符合 Schema v2 规范的 JSON 映射。
  ///
  /// Serializes this metadata into a Schema v2 JSON map.
  ///
  /// 返回值 / Returns：可编码为 JSON 字符串的键值字典。JSON-encodable key-value map.
  Map<String, dynamic> toJson() => <String, dynamic>{
    'schemaVersion': schemaVersion,
    'url': url,
    'totalLength': totalLength,
    'chunkSize': chunkSize,
    'chunkCount': chunkCount,
    'contentType': contentType,
    'ext': ext,
    if (etag != null) 'etag': etag,
    if (lastModified != null) 'lastModified': lastModified,
    'supportsRange': supportsRange,
    'createdAtMs': createdAtMs,
    'updatedAtMs': updatedAtMs,
  };

  /// 从已解码的 JSON 映射反序列化 [CacheEntryMetadata]；若协议版本不为 `2` 则返回 `null`。
  ///
  /// Deserializes a [CacheEntryMetadata] from [map], returning `null` if `schemaVersion != 2`.
  ///
  /// - [map]：解码后的 JSON 字典。Decoded JSON map.
  ///
  /// 返回值 / Returns：解析成功返回 [CacheEntryMetadata]，版本不匹配或字段非法返回 `null`。
  /// Parsed [CacheEntryMetadata], or `null` if invalid or legacy schema.
  static CacheEntryMetadata? fromJson(Map<String, dynamic> map) {
    final version = (map['schemaVersion'] as num?)?.toInt();
    if (version != currentSchemaVersion) return null;
    final totalLength = (map['totalLength'] as num?)?.toInt() ?? -1;
    final chunkSize = (map['chunkSize'] as num?)?.toInt() ?? 0;
    if (chunkSize <= 0) return null;
    final chunkCount =
        (map['chunkCount'] as num?)?.toInt() ?? computeChunkCount(totalLength, chunkSize);
    final now = DateTime.now().millisecondsSinceEpoch;
    return CacheEntryMetadata(
      schemaVersion: version!,
      url: (map['url'] as String?) ?? '',
      totalLength: totalLength,
      chunkSize: chunkSize,
      chunkCount: chunkCount,
      contentType: (map['contentType'] as String?) ?? 'video/mp4',
      ext: (map['ext'] as String?) ?? '.mp4',
      etag: map['etag'] as String?,
      lastModified: map['lastModified'] as String?,
      supportsRange: (map['supportsRange'] as bool?) ?? false,
      createdAtMs: (map['createdAtMs'] as num?)?.toInt() ?? now,
      updatedAtMs: (map['updatedAtMs'] as num?)?.toInt() ?? now,
    );
  }

  /// 从分片目录 [partDir] 读取 `meta.json`；若不存在、损坏或非 v2 版本则返回 `null`。
  ///
  /// Reads `meta.json` from [partDir], returning `null` if missing, corrupt, or non-v2.
  ///
  /// - [partDir]：分片缓存目录（`<cacheKey>.part`）。Segment directory (`<cacheKey>.part`).
  ///
  /// 返回值 / Returns：有效的 [CacheEntryMetadata] 或 `null`。Valid [CacheEntryMetadata] or `null`.
  static Future<CacheEntryMetadata?> readFrom(Directory partDir) async {
    final file = File('${partDir.path}/meta.json');
    if (!await file.exists()) return null;
    try {
      final content = await file.readAsString();
      final decoded = jsonDecode(content);
      if (decoded is Map<String, dynamic>) {
        return fromJson(decoded);
      }
    } catch (_) {}
    return null;
  }

  /// 以临时文件写入后原子重命名的方式将当前元数据持久化到 [partDir]/meta.json。
  ///
  /// Persists this metadata atomically to [partDir]/meta.json via temp-file rename.
  ///
  /// - [partDir]：目标分片缓存目录。Target segment directory.
  Future<void> writeTo(Directory partDir) async {
    await partDir.create(recursive: true);
    final targetPath = '${partDir.path}/meta.json';
    final tmp = File('$targetPath.tmp.${DateTime.now().microsecondsSinceEpoch}');
    try {
      await tmp.writeAsString(jsonEncode(toJson()), flush: true);
      await tmp.rename(targetPath);
    } catch (_) {
      try {
        if (await tmp.exists()) {
          await tmp.delete();
        }
      } catch (_) {}
    }
  }
}
