import 'dart:io';

import '../../data/models/video_cache_config.dart';

/// 缓存条目引用计数固定注册表（解决多会话/探测并发 pin/unpin 过早释放问题）。
///
/// Reference-counted pin registry protecting actively used cache keys from LRU
/// eviction and cache clearing even when multiple sessions or probes overlap.
class CachePinRegistry {
  final Map<String, int> _counts = <String, int>{};

  /// 对指定 [cacheKey] 增加一次活跃引用计数。
  ///
  /// Increments the active reference pin count for [cacheKey].
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：递增后的当前引用计数。Updated pin reference count.
  int pin(String cacheKey) {
    final next = (_counts[cacheKey] ?? 0) + 1;
    _counts[cacheKey] = next;
    return next;
  }

  /// 对指定 [cacheKey] 减少一次活跃引用计数；归零后自动移除保护。
  ///
  /// Decrements the active reference pin count for [cacheKey], removing the
  /// entry once the count reaches zero.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：递减后的剩余引用计数（`>= 0`）。Remaining pin count (`>= 0`).
  int unpin(String cacheKey) {
    final current = _counts[cacheKey] ?? 0;
    if (current <= 1) {
      _counts.remove(cacheKey);
      return 0;
    }
    final next = current - 1;
    _counts[cacheKey] = next;
    return next;
  }

  /// 判断 [cacheKey] 当前是否处于活跃固定保护状态。
  ///
  /// Returns `true` if [cacheKey] currently has at least one active pin.
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：引用计数大于 0 时返回 `true`，否则返回 `false`。
  /// `true` if pinned; `false` otherwise.
  bool isPinned(String cacheKey) => (_counts[cacheKey] ?? 0) > 0;

  /// 获取 [cacheKey] 当前的引用计数。
  ///
  /// Returns the current reference pin count for [cacheKey].
  ///
  /// - [cacheKey]：40 位 SHA-1 缓存键。40-character SHA-1 cache key.
  ///
  /// 返回值 / Returns：当前引用计数值（未固定时为 `0`）。Current pin count (`0` when unpinned).
  int pinCount(String cacheKey) => _counts[cacheKey] ?? 0;

  /// 清空全部引用计数记录（仅用于引擎销毁或测试重置）。
  ///
  /// Clears all pin counts (intended for engine disposal or test reset).
  void clear() => _counts.clear();
}

class _EvictCandidate {
  final String key;
  final FileSystemEntity entity;
  final int byteSize;
  final DateTime lastModified;

  const _EvictCandidate({
    required this.key,
    required this.entity,
    required this.byteSize,
    required this.lastModified,
  });
}

/// 磁盘缓存容量治理器：负责孤儿临时文件回收、TTL 过期清理与 LRU 容量淘汰。
///
/// Disk cache governance manager responsible for orphan temporary-file GC,
/// TTL expiration cleanup, and LRU capacity eviction.
class CacheEvictionManager {
  /// 引用计数固定注册表。
  ///
  /// Reference-counted pin registry shared with the cache engine.
  final CachePinRegistry pinRegistry;

  /// 创建磁盘缓存治理器实例。
  ///
  /// Creates a [CacheEvictionManager] backed by [pinRegistry].
  ///
  /// - [pinRegistry]：缓存键引用计数固定注册表。Reference-counted pin registry.
  const CacheEvictionManager({required this.pinRegistry});

  /// 判断指定临时文件名是否为提升/写入过程中遗留的临时文件。
  ///
  /// Returns `true` if [name] represents a temporary or promoting artifact.
  ///
  /// - [name]：文件或目录名称。File or directory basename.
  ///
  /// 返回值 / Returns：包含 `.tmp` 或 `.promoting` 时返回 `true`。
  /// `true` if the name contains `.tmp` or `.promoting`.
  static bool isTempArtifactName(String name) {
    return name.contains('.tmp') || name.contains('.promoting');
  }

  /// 判断条目的最近修改时间 [lastModified] 是否已超过配置的 TTL [maxCacheAge]。
  ///
  /// Returns `true` if [lastModified] exceeds [maxCacheAge] relative to [now].
  ///
  /// - [lastModified]：条目最近修改时间。Entry last modification timestamp.
  /// - [maxCacheAge]：可选最大缓存存活时长。Optional maximum cache TTL.
  /// - [now]：可选当前基准时间（默认 `DateTime.now()`）。Optional reference time.
  ///
  /// 返回值 / Returns：已过期返回 `true`，未过期或未配置 TTL 返回 `false`。
  /// `true` if expired; `false` otherwise.
  static bool isExpired(DateTime lastModified, Duration? maxCacheAge, {DateTime? now}) {
    if (maxCacheAge == null) return false;
    final reference = now ?? DateTime.now();
    return reference.difference(lastModified) > maxCacheAge;
  }

  /// 清理缓存目录中所有已超过 `config.maxCacheAge` 且未被固定/活跃写入的过期条目。
  ///
  /// Purges all non-pinned, non-active cached entries older than `config.maxCacheAge`.
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Absolute path to the cache root directory.
  /// - [config]：当前全局缓存配置。Active [VideoCacheConfig].
  /// - [hasActiveWriter]：检查指定缓存键是否存在活跃写入任务的回调。Callback checking active writers.
  ///
  /// 返回值 / Returns：本次清理共释放的磁盘字节总数。Total freed disk space in bytes.
  Future<int> clearExpiredCache(
    String cacheDir,
    VideoCacheConfig config, {
    required bool Function(String cacheKey) hasActiveWriter,
  }) async {
    final maxAge = config.maxCacheAge;
    if (maxAge == null) return 0;

    final dir = Directory(cacheDir);
    if (!await dir.exists()) return 0;

    final now = DateTime.now();
    var freedBytes = 0;

    try {
      await for (final entity in dir.list(followLinks: false)) {
        final name = basename(entity.path);
        if (isTempArtifactName(name)) continue;

        final key = extractKeyFromEntryName(name);
        if (key == null) continue;
        if (pinRegistry.isPinned(key) || hasActiveWriter(key)) continue;

        try {
          final stat = await entity.stat();
          if (!isExpired(stat.modified, maxAge, now: now)) continue;
          final size = entity is Directory ? await directoryByteSize(entity) : stat.size;
          await entity.delete(recursive: true);
          freedBytes += size;
        } catch (_) {}
      }
    } on FileSystemException catch (_) {}

    return freedBytes;
  }

  /// 执行孤儿临时文件回收、TTL 过期清理与基于最近修改时间的 LRU 容量淘汰。
  ///
  /// Runs orphan temp-file GC, TTL expiration cleanup, and LRU capacity eviction
  /// until disk usage falls within `config.maxCacheBytes`.
  ///
  /// - [cacheDir]：缓存根目录绝对路径。Absolute path to the cache root directory.
  /// - [config]：当前全局缓存配置。Active [VideoCacheConfig].
  /// - [hasActiveWriter]：检查指定缓存键是否存在活跃写入任务的回调。Callback checking active writers.
  Future<void> evictIfNeeded(
    String cacheDir,
    VideoCacheConfig config, {
    required bool Function(String cacheKey) hasActiveWriter,
  }) async {
    final dir = Directory(cacheDir);
    if (!await dir.exists()) return;

    final now = DateTime.now();
    final maxBytes = config.maxCacheBytes;
    final maxAge = config.maxCacheAge;
    final candidates = <_EvictCandidate>[];
    var totalBytes = 0;

    try {
      await for (final entity in dir.list(followLinks: false)) {
        final name = basename(entity.path);

        // Garbage-collect orphaned temp/promoting files that have no active writer.
        if (isTempArtifactName(name)) {
          final tmpKey = extractKeyFromEntryName(name);
          if (tmpKey == null || !hasActiveWriter(tmpKey)) {
            try {
              final stat = await entity.stat();
              if (now.difference(stat.modified) > const Duration(seconds: 30)) {
                await entity.delete(recursive: true);
              }
            } catch (_) {}
          }
          continue;
        }

        final key = extractKeyFromEntryName(name);
        if (key == null) continue;

        try {
          if (entity is File) {
            final stat = await entity.stat();
            if (maxAge != null &&
                isExpired(stat.modified, maxAge, now: now) &&
                !pinRegistry.isPinned(key) &&
                !hasActiveWriter(key)) {
              await entity.delete();
              continue;
            }
            totalBytes += stat.size;
            candidates.add(
              _EvictCandidate(
                key: key,
                entity: entity,
                byteSize: stat.size,
                lastModified: stat.modified,
              ),
            );
          } else if (entity is Directory && name.endsWith('.part')) {
            final stat = await entity.stat();
            final size = await directoryByteSize(entity);
            if (maxAge != null &&
                isExpired(stat.modified, maxAge, now: now) &&
                !pinRegistry.isPinned(key) &&
                !hasActiveWriter(key)) {
              await entity.delete(recursive: true);
              continue;
            }
            totalBytes += size;
            candidates.add(
              _EvictCandidate(
                key: key,
                entity: entity,
                byteSize: size,
                lastModified: stat.modified,
              ),
            );
          }
        } catch (_) {}
      }
    } on FileSystemException catch (_) {}

    if (totalBytes <= maxBytes) return;

    candidates.sort((a, b) => a.lastModified.compareTo(b.lastModified));
    for (final item in candidates) {
      if (totalBytes <= maxBytes) break;
      if (pinRegistry.isPinned(item.key)) continue;
      if (hasActiveWriter(item.key)) continue;
      try {
        await item.entity.delete(recursive: true);
        totalBytes -= item.byteSize;
      } catch (_) {}
    }
  }

  /// 递归计算目录 [dir] 内所有文件占用的磁盘字节总和。
  ///
  /// Recursively computes the total byte size of all files under [dir].
  ///
  /// - [dir]：待统计的目标目录。Target directory to measure.
  ///
  /// 返回值 / Returns：目录内所有文件的总字节数。Total byte size of files inside [dir].
  static Future<int> directoryByteSize(Directory dir) async {
    var sum = 0;
    try {
      await for (final entity in dir.list(recursive: true, followLinks: false)) {
        if (entity is File) {
          try {
            sum += await entity.length();
          } catch (_) {}
        }
      }
    } catch (_) {}
    return sum;
  }

  /// 从缓存文件名或分片目录名 [name] 中提取 40 位 SHA-1 缓存键。
  ///
  /// Extracts the SHA-1 cache key prefix from a cache entry filename or `.part` directory [name].
  ///
  /// - [name]：文件或目录名称。Entry basename.
  ///
  /// 返回值 / Returns：提取出的缓存键；无法匹配时返回 `null`。Extracted cache key, or `null`.
  static String? extractKeyFromEntryName(String name) {
    if (name.endsWith('.part')) {
      return name.substring(0, name.length - '.part'.length);
    }
    final dot = name.indexOf('.');
    if (dot > 0) {
      return name.substring(0, dot);
    }
    return null;
  }

  /// 从完整文件路径 [path] 中提取末级文件或目录名称。
  ///
  /// Extracts the final path component (basename) from [path].
  ///
  /// - [path]：完整路径字符串。Full filesystem path.
  ///
  /// 返回值 / Returns：末级文件名或目录名。Basename component.
  static String basename(String path) {
    final normalized = path.replaceAll('\\', '/');
    final slash = normalized.lastIndexOf('/');
    return slash >= 0 ? normalized.substring(slash + 1) : normalized;
  }
}
