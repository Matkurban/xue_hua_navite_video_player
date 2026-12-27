import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../../data/enums/video_cache_state.dart';
import '../../data/models/video_cache_status.dart';
import '../video_cache_types.dart';
import 'cache_entry_metadata.dart';
import 'cache_eviction_manager.dart';

/// 固定分片磁盘存储层（Schema v2）：管理 `<cacheKey><ext>` 完整文件、`<cacheKey>.part/` 分片目录、
/// `<i>.chk` / `<i>.chk.part` 断点续传、旧版 `.seg` 自动迁移、每键串行锁与原子提升。
///
/// Fixed-chunk on-disk storage layer (Schema v2) managing complete cached files
/// (`<cacheKey><ext>`), `.part/` chunk directories (`<i>.chk` / `<i>.chk.part`),
/// legacy v2.x `.seg` migration, per-key serialization locks, and atomic promotion.
class ChunkedDiskStore {
  final Map<String, Future<void>> _keyLocks = <String, Future<void>>{};

  /// 在指定 [cacheKey] 的串行互斥锁保护下执行异步操作 [action]，防止提升/删除/重置竞态。
  ///
  /// Executes [action] under a per-key serialized async mutex to prevent races
  /// between promotion, deletion, and integrity resets.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [action]：受锁保护的异步临界区回调。Critical-section async callback.
  ///
  /// 返回值 / Returns：[action] 的异步执行结果。Result produced by [action].
  Future<T> withKeyLock<T>(String cacheKey, Future<T> Function() action) async {
    final previous = _keyLocks[cacheKey];
    final completer = Completer<void>();
    _keyLocks[cacheKey] = completer.future;
    if (previous != null) {
      try {
        await previous;
      } catch (_) {}
    }
    try {
      return await action();
    } finally {
      if (identical(_keyLocks[cacheKey], completer.future)) {
        _keyLocks.remove(cacheKey);
      }
      completer.complete();
    }
  }

  /// 在 [cacheDir] 中查找 [cacheKey] 对应的 100% 完整媒体文件（严格排除任何临时或分片文件）。
  ///
  /// 不会修改文件访问/修改时间戳（只读查询，不破坏 LRU 排序）；若配置了 [maxCacheAge] 且已过期
  /// 且未被固定，会自动删除并返回 `null`。
  ///
  /// Locates a complete non-empty cached media file for [cacheKey] in [cacheDir],
  /// strictly ignoring `.tmp`, `.promoting`, `.part`, and `.json` files.
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [maxCacheAge]：可选缓存 TTL 有效期。Optional cache TTL.
  /// - [isPinned]：可选检查缓存键是否被固定的回调。Optional pin-check callback.
  ///
  /// 返回值 / Returns：命中的完整缓存 [File]，未命中或已过期返回 `null`。
  /// Complete cached [File], or `null` on miss/expiration.
  static Future<File?> findCompleteFileInDir(
    String cacheDir,
    String cacheKey, {
    Duration? maxCacheAge,
    bool Function(String key)? isPinned,
  }) async {
    for (final ext in VideoCacheKeyUtils.knownMediaExtensions) {
      final candidate = File('$cacheDir/$cacheKey$ext');
      if (await candidate.exists()) {
        final valid = await _validateCompleteCandidate(
          candidate,
          cacheKey,
          maxCacheAge: maxCacheAge,
          isPinned: isPinned,
        );
        if (valid != null) return valid;
      }
    }

    final dir = Directory(cacheDir);
    if (!await dir.exists()) return null;
    final prefix = '$cacheKey.';
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = CacheEvictionManager.basename(entity.path);
        if (!name.startsWith(prefix)) continue;
        if (_isNonCompleteArtifact(name)) continue;
        final valid = await _validateCompleteCandidate(
          entity,
          cacheKey,
          maxCacheAge: maxCacheAge,
          isPinned: isPinned,
        );
        if (valid != null) return valid;
      }
    } on FileSystemException catch (_) {}
    return null;
  }

  static bool _isNonCompleteArtifact(String name) {
    return name.contains('.tmp') ||
        name.contains('.promoting') ||
        name.contains('.part') ||
        name.contains('.json');
  }

  static Future<File?> _validateCompleteCandidate(
    File file,
    String cacheKey, {
    Duration? maxCacheAge,
    bool Function(String key)? isPinned,
  }) async {
    try {
      final stat = await file.stat();
      if (stat.size <= 0) return null;
      if (maxCacheAge != null &&
          CacheEvictionManager.isExpired(stat.modified, maxCacheAge) &&
          !(isPinned?.call(cacheKey) ?? false)) {
        try {
          await file.delete();
        } catch (_) {}
        return null;
      }
      return file;
    } catch (_) {
      return null;
    }
  }

  /// 刷新完整缓存文件 [file] 的修改时间戳以更新 LRU 热度。
  ///
  /// Updates the last-modified timestamp of [file] to refresh its LRU recency.
  ///
  /// - [file]：目标完整缓存文件。Target complete cached file.
  static void touchFileBestEffort(File file) {
    try {
      file.setLastModifiedSync(DateTime.now());
    } catch (_) {}
  }

  /// 返回指定 [cacheKey] 对应的 `.part` 分片目录引用。
  ///
  /// Returns the `.part` directory reference for [cacheKey] under [cacheDir].
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：分片目录 [Directory] 对象。Segment [Directory] handle.
  static Directory partDirectory(String cacheDir, String cacheKey) {
    return Directory('$cacheDir/$cacheKey.part');
  }

  /// 返回分片 [chunkIndex] 的已完成文件路径（`<i>.chk`）。
  ///
  /// Returns the completed chunk file (`<i>.chk`) for [chunkIndex] in [partDir].
  ///
  /// - [partDir]：分片目录。Segment directory.
  /// - [chunkIndex]：从 0 开始的分片索引。Zero-based chunk index.
  ///
  /// 返回值 / Returns：已完成分片 [File]。Completed chunk [File].
  static File chunkFile(Directory partDir, int chunkIndex) {
    return File('${partDir.path}/$chunkIndex.chk');
  }

  /// 返回分片 [chunkIndex] 的下载中临时文件路径（`<i>.chk.part`）。
  ///
  /// Returns the in-progress partial chunk file (`<i>.chk.part`) for [chunkIndex].
  ///
  /// - [partDir]：分片目录。Segment directory.
  /// - [chunkIndex]：从 0 开始的分片索引。Zero-based chunk index.
  ///
  /// 返回值 / Returns：下载中分片 [File]。In-progress chunk [File].
  static File chunkPartFile(Directory partDir, int chunkIndex) {
    return File('${partDir.path}/$chunkIndex.chk.part');
  }

  /// 确保 [cacheKey] 对应的 `.part` 目录为合法的 Schema v2 目录；
  /// 若检测到旧版 v2.x `.seg` 文件或非 v2 元数据，则自动清空并重建。
  ///
  /// Ensures `<cacheKey>.part` conforms to Schema v2, deleting and recreating
  /// any legacy v2.x `.seg` or incompatible schema directory cleanly.
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：准备就绪的 Schema v2 分片 [Directory]。Ready Schema v2 [Directory].
  Future<Directory> ensureV2PartDir(String cacheDir, String cacheKey) async {
    return withKeyLock(cacheKey, () async {
      final dir = partDirectory(cacheDir, cacheKey);
      if (await dir.exists()) {
        var needsMigrationReset = false;
        final metaFile = File('${dir.path}/meta.json');
        if (await metaFile.exists()) {
          final meta = await CacheEntryMetadata.readFrom(dir);
          if (meta == null) {
            needsMigrationReset = true;
          }
        }
        if (!needsMigrationReset) {
          try {
            await for (final entity in dir.list(followLinks: false)) {
              final name = CacheEvictionManager.basename(entity.path);
              if (name.endsWith('.seg')) {
                needsMigrationReset = true;
                break;
              }
            }
          } on FileSystemException catch (_) {}
        }
        if (needsMigrationReset) {
          try {
            await dir.delete(recursive: true);
          } catch (_) {}
        }
      }
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      return dir;
    });
  }

  /// 删除并重建指定 [cacheKey] 的 `.part` 分片目录（用于内容校验不一致时的自动重置）。
  ///
  /// Deletes and recreates `<cacheKey>.part` under the per-key lock (used when
  /// content integrity validation detects an upstream version mismatch).
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  Future<void> resetPartDir(String cacheDir, String cacheKey) async {
    await withKeyLock(cacheKey, () async {
      final dir = partDirectory(cacheDir, cacheKey);
      if (await dir.exists()) {
        try {
          await dir.delete(recursive: true);
        } catch (_) {}
      }
      await dir.create(recursive: true);
    });
  }

  /// 检查分片 [chunkIndex] 是否已完整落盘为 `<i>.chk` 且字节长度精确匹配。
  ///
  /// Checks whether [chunkIndex] exists as a complete `<i>.chk` file with exact expected length.
  ///
  /// - [partDir]：分片目录。Segment directory.
  /// - [chunkIndex]：分片索引。Zero-based chunk index.
  /// - [meta]：条目 Schema v2 元数据。Entry Schema v2 metadata.
  ///
  /// 返回值 / Returns：完整落盘返回 `true`，否则返回 `false`。
  /// `true` if the chunk is complete and verified; `false` otherwise.
  static Future<bool> isChunkComplete(
    Directory partDir,
    int chunkIndex,
    CacheEntryMetadata meta,
  ) async {
    final expected = meta.expectedChunkLength(chunkIndex);
    if (expected <= 0) return false;
    final file = chunkFile(partDir, chunkIndex);
    if (!await file.exists()) return false;
    try {
      return await file.length() == expected;
    } catch (_) {
      return false;
    }
  }

  /// 查询分片 [chunkIndex] 当前已落盘的有效字节数（优先检查 `.chk`，其次检查 `.chk.part`）。
  ///
  /// Returns the number of valid bytes persisted for [chunkIndex] across `.chk` and `.chk.part`.
  ///
  /// - [partDir]：分片目录。Segment directory.
  /// - [chunkIndex]：分片索引。Zero-based chunk index.
  /// - [meta]：条目 Schema v2 元数据。Entry Schema v2 metadata.
  ///
  /// 返回值 / Returns：已落盘字节数（`0..expectedLength`）。Persisted byte length for the chunk.
  static Future<int> existingChunkBytes(
    Directory partDir,
    int chunkIndex,
    CacheEntryMetadata meta,
  ) async {
    final expected = meta.expectedChunkLength(chunkIndex);
    if (expected <= 0) return 0;
    final complete = chunkFile(partDir, chunkIndex);
    if (await complete.exists()) {
      try {
        final len = await complete.length();
        if (len == expected) return expected;
      } catch (_) {}
    }
    final part = chunkPartFile(partDir, chunkIndex);
    if (await part.exists()) {
      try {
        final len = await part.length();
        return min(len, expected);
      } catch (_) {}
    }
    return 0;
  }

  /// 将下载完成的 `<i>.chk.part` 校验精确长度后原子重命名为 `<i>.chk`。
  ///
  /// Validates `<i>.chk.part` against [expectedLength] and atomically renames it to `<i>.chk`.
  ///
  /// - [partDir]：分片目录。Segment directory.
  /// - [chunkIndex]：分片索引。Zero-based chunk index.
  /// - [expectedLength]：该分片的期望精确字节长度。Exact expected chunk byte length.
  ///
  /// 返回值 / Returns：原子重命名成功返回 `true`，长度不符或失败返回 `false`。
  /// `true` if finalized atomically; `false` otherwise.
  static Future<bool> finalizeChunk(Directory partDir, int chunkIndex, int expectedLength) async {
    final target = chunkFile(partDir, chunkIndex);
    final part = chunkPartFile(partDir, chunkIndex);
    if (!await part.exists()) {
      return await target.exists() && await target.length() == expectedLength;
    }
    try {
      final len = await part.length();
      if (len < expectedLength) return false;
      if (len > expectedLength) {
        final raf = await part.open(mode: FileMode.writeOnlyAppend);
        try {
          await raf.truncate(expectedLength);
          await raf.flush();
        } finally {
          await raf.close();
        }
      }
      for (var attempt = 0; attempt < 6; attempt++) {
        try {
          await part.rename(target.path);
          return true;
        } on FileSystemException {
          if (await target.exists() && await target.length() == expectedLength) {
            try {
              if (await part.exists()) await part.delete();
            } catch (_) {}
            return true;
          }
          if (attempt == 5) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 12));
        }
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  /// 在无活跃写入器的前提下，检查所有 `0..chunkCount-1` 分片是否均已完整落盘；
  /// 若是，则原子合并并提升为 `<cacheDir>/<cacheKey><ext>` 完整文件并删除 `.part` 目录。
  ///
  /// Checks if all `0..chunkCount-1` `.chk` files are complete with zero active writers,
  /// and if so atomically promotes them into `<cacheDir>/<cacheKey><ext>`.
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [hasActiveWriter]：检查是否存在活跃写入任务的回调。Active-writer check callback.
  ///
  /// 返回值 / Returns：提升成功（或已存在完整文件）返回 `true`，尚未完成返回 `false`。
  /// `true` if promoted (or already complete); `false` otherwise.
  Future<bool> tryPromoteIfComplete({
    required String cacheDir,
    required String cacheKey,
    required bool Function(String key) hasActiveWriter,
  }) async {
    return withKeyLock(cacheKey, () async {
      if (hasActiveWriter(cacheKey)) return false;

      final existingComplete = await findCompleteFileInDir(cacheDir, cacheKey);
      final partDir = partDirectory(cacheDir, cacheKey);
      if (existingComplete != null) {
        if (await partDir.exists()) {
          try {
            await partDir.delete(recursive: true);
          } catch (_) {}
        }
        return true;
      }

      if (!await partDir.exists()) return false;
      final meta = await CacheEntryMetadata.readFrom(partDir);
      if (meta == null || meta.totalLength <= 0 || meta.chunkCount <= 0) return false;

      for (var i = 0; i < meta.chunkCount; i++) {
        if (!await isChunkComplete(partDir, i, meta)) {
          return false;
        }
      }

      final targetPath = '$cacheDir/$cacheKey${meta.ext}';

      // Single-chunk O(1) atomic rename fast path.
      if (meta.chunkCount == 1) {
        try {
          await chunkFile(partDir, 0).rename(targetPath);
          try {
            await partDir.delete(recursive: true);
          } catch (_) {}
          return true;
        } catch (_) {
          return false;
        }
      }

      // Multi-chunk streaming concatenation into `<key><ext>.promoting.tmp.<id>` -> atomic rename.
      final tmpFile = File('$targetPath.promoting.tmp.${DateTime.now().microsecondsSinceEpoch}');
      final sink = tmpFile.openWrite(mode: FileMode.writeOnly);
      try {
        for (var i = 0; i < meta.chunkCount; i++) {
          await sink.addStream(chunkFile(partDir, i).openRead());
        }
        await sink.flush();
        await sink.close();

        final promotedLen = await tmpFile.length();
        if (promotedLen != meta.totalLength) {
          throw StateError(
            'Promoted file length mismatch: expected ${meta.totalLength}, got $promotedLen',
          );
        }
        await tmpFile.rename(targetPath);
        try {
          await partDir.delete(recursive: true);
        } catch (_) {}
        return true;
      } catch (_) {
        try {
          await sink.close();
        } catch (_) {}
        try {
          if (await tmpFile.exists()) {
            await tmpFile.delete();
          }
        } catch (_) {}
        return false;
      }
    });
  }

  /// 查询指定 [cacheKey] 的详细磁盘缓存状态快照（只读，不刷新 LRU 时间戳）。
  ///
  /// Inspects the current on-disk cache status for [cacheKey] without mutating LRU timestamps.
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  /// - [maxCacheAge]：可选缓存 TTL 有效期。Optional cache TTL.
  /// - [isDownloading]：当前是否存在针对该键的活跃下载任务。Whether actively downloading.
  /// - [isPinned]：可选固定状态查询回调。Optional pin-check callback.
  ///
  /// 返回值 / Returns：包含状态、已缓存字节、分片数与修改时间的 [VideoCacheStatus]。
  /// Detailed [VideoCacheStatus] snapshot.
  Future<VideoCacheStatus> getCacheStatus({
    required String cacheDir,
    required String cacheKey,
    Duration? maxCacheAge,
    bool isDownloading = false,
    bool Function(String key)? isPinned,
  }) async {
    final complete = await findCompleteFileInDir(
      cacheDir,
      cacheKey,
      maxCacheAge: maxCacheAge,
      isPinned: isPinned,
    );
    if (complete != null) {
      final stat = await complete.stat();
      return VideoCacheStatus(
        cacheKey: cacheKey,
        state: VideoCacheState.complete,
        cachedBytes: stat.size,
        totalBytes: stat.size,
        completedSegments: 1,
        totalSegments: 1,
        progress: 1.0,
        lastModifiedAt: stat.modified,
      );
    }

    final partDir = partDirectory(cacheDir, cacheKey);
    if (!await partDir.exists()) {
      return VideoCacheStatus(
        cacheKey: cacheKey,
        state: isDownloading ? VideoCacheState.downloading : VideoCacheState.notCached,
        cachedBytes: 0,
        totalBytes: null,
        completedSegments: 0,
        totalSegments: null,
        progress: 0.0,
        lastModifiedAt: null,
      );
    }

    final meta = await CacheEntryMetadata.readFrom(partDir);
    if (meta == null) {
      return VideoCacheStatus(
        cacheKey: cacheKey,
        state: isDownloading ? VideoCacheState.downloading : VideoCacheState.notCached,
        cachedBytes: 0,
        totalBytes: null,
        completedSegments: 0,
        totalSegments: null,
        progress: 0.0,
        lastModifiedAt: null,
      );
    }

    var cachedBytes = 0;
    var completedSegments = 0;
    final totalSegments = meta.chunkCount > 0 ? meta.chunkCount : null;
    final totalBytes = meta.totalLength > 0 ? meta.totalLength : null;

    if (meta.chunkCount > 0) {
      for (var i = 0; i < meta.chunkCount; i++) {
        if (await isChunkComplete(partDir, i, meta)) {
          completedSegments++;
          cachedBytes += meta.expectedChunkLength(i);
        } else {
          cachedBytes += await existingChunkBytes(partDir, i, meta);
        }
      }
    }

    // Also account for non-segmented sparse `*.slice` files written by the small-file proxy path.
    var sliceBytes = 0;
    try {
      await for (final entity in partDir.list(followLinks: false)) {
        if (entity is! File) continue;
        final name = CacheEvictionManager.basename(entity.path);
        if (!name.endsWith('.slice')) continue;
        try {
          final len = await entity.length();
          if (len > 0) sliceBytes += len;
        } catch (_) {}
      }
    } catch (_) {}
    if (sliceBytes > 0) {
      cachedBytes += sliceBytes;
      if (totalBytes != null && totalBytes > 0 && cachedBytes > totalBytes) {
        cachedBytes = totalBytes;
      }
    }

    final stat = await partDir.stat();
    final state = isDownloading
        ? VideoCacheState.downloading
        : (cachedBytes > 0 ? VideoCacheState.partial : VideoCacheState.notCached);
    final progress = VideoCacheStatus.computeProgress(
      state: state,
      cachedBytes: cachedBytes,
      totalBytes: totalBytes,
    );

    return VideoCacheStatus(
      cacheKey: cacheKey,
      state: state,
      cachedBytes: cachedBytes,
      totalBytes: totalBytes,
      completedSegments: completedSegments,
      totalSegments: totalSegments,
      progress: progress,
      lastModifiedAt: stat.modified,
    );
  }

  /// 在每键锁保护下删除 [cacheKey] 对应的全部完整文件、分片目录及临时文件。
  ///
  /// Removes all complete files, `.part` directories, and temporary artifacts for [cacheKey].
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Cache root directory path.
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  Future<void> removeCacheByKey(String cacheDir, String cacheKey) async {
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return;
    await withKeyLock(cacheKey, () async {
      try {
        await for (final entity in dir.list(followLinks: false)) {
          final name = CacheEvictionManager.basename(entity.path);
          if (name == '$cacheKey.part' || name.startsWith('$cacheKey.')) {
            try {
              await entity.delete(recursive: true);
            } catch (_) {}
          }
        }
      } on FileSystemException catch (_) {}
    });
  }
}
