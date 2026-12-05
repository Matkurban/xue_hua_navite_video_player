import Foundation

/// Apple 磁盘缓存治理与淘汰管理器：负责孤儿临时文件回收、TTL 过期清理与基于最近修改时间的 LRU 淘汰。
///
/// Apple disk cache governance manager responsible for orphan temp-file GC,
/// TTL expiration cleanup, and LRU capacity eviction.
final class CacheEvictionManager: @unchecked Sendable {
    private static let orphanTempGraceSeconds: TimeInterval = 30.0

    private struct EvictCandidate {
        let key: String
        let url: URL
        let byteSize: Int64
        let lastModified: Date
    }

    /// 线程安全的引用计数固定注册表。
    ///
    /// Thread-safe reference-counted pin registry.
    let pinRegistry: CachePinRegistry

    /// 创建缓存治理与淘汰管理器实例。
    ///
    /// Creates a `CacheEvictionManager` backed by `pinRegistry`.
    ///
    /// - Parameter pinRegistry: 引用计数固定注册表。Reference-counted pin registry.
    init(pinRegistry: CachePinRegistry) {
        self.pinRegistry = pinRegistry
    }

    /// 判断文件名是否属于写入或提升阶段的临时产物（包含 `.tmp` 或 `.promoting`）。
    ///
    /// Returns `true` if `name` contains `.tmp` or `.promoting`.
    ///
    /// - Parameter name: 文件或目录名称。Entry basename.
    /// - Returns: 为临时产物返回 `true`，否则返回 `false`。`true` if temporary artifact.
    static func isTempArtifactName(_ name: String) -> Bool {
        name.contains(".tmp") || name.contains(".promoting")
    }

    /// 判断修改时间 `lastModified` 是否已超过指定 TTL（毫秒）。
    ///
    /// Returns `true` if `lastModified` exceeds `maxCacheAgeMs` relative to `now`.
    ///
    /// - Parameters:
    ///   - lastModified: 条目最后修改日期。Entry last modification date.
    ///   - maxCacheAgeMs: 最大缓存存活时长（毫秒）。Maximum TTL in ms.
    ///   - now: 当前基准日期，默认 `Date()`。Reference date.
    /// - Returns: 已过期返回 `true`，否则返回 `false`。`true` if expired.
    static func isExpired(_ lastModified: Date, maxCacheAgeMs: Int64?, now: Date = Date()) -> Bool {
        guard let maxMs = maxCacheAgeMs, maxMs > 0 else { return false }
        return now.timeIntervalSince(lastModified) * 1000.0 > Double(maxMs)
    }

    /// 从完整文件名或 `.part` 目录名中提取 40 位 SHA-1 缓存键。
    ///
    /// Extracts the SHA-1 cache key prefix from a file or `.part` directory `name`.
    ///
    /// - Parameter name: 文件或目录名称。Entry basename.
    /// - Returns: 提取出的缓存键，无法识别返回 `nil`。Extracted cache key or `nil`.
    static func extractKey(fromEntryName name: String) -> String? {
        if name.hasSuffix(".part") {
            let key = String(name.dropLast(".part".count))
            return key.isEmpty ? nil : key
        }
        if let dot = name.firstIndex(of: "."), dot > name.startIndex {
            return String(name[..<dot])
        }
        return nil
    }

    /// 递归计算文件或目录占用的磁盘总字节数。
    ///
    /// Recursively computes total byte size of `url`.
    ///
    /// - Parameter url: 目标文件或目录 URL。Target file or directory URL.
    /// - Returns: 磁盘占用总字节数。Total byte size.
    static func computeSize(of url: URL) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        }
        var total: Int64 = 0
        if let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let fileURL as URL in enumerator {
                if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                   values.isRegularFile == true,
                   let size = values.fileSize
                {
                    total += Int64(size)
                }
            }
        }
        return total
    }

    /// 清理 `cacheDir` 下所有超过 `config.maxCacheAgeMs` 且未被固定/活跃写入的过期缓存，返回释放总字节数。
    ///
    /// Purges all non-pinned, non-active cached entries older than `config.maxCacheAgeMs`.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - config: 当前生效缓存配置。Active `CacheConfig`.
    ///   - hasActiveWriter: 检查指定缓存键是否存在活跃写入任务的回调。Active-writer check callback.
    /// - Returns: 本次清理释放的总字节数。Total freed bytes.
    func clearExpiredCache(
        in cacheDir: URL,
        config: CacheConfig,
        hasActiveWriter: (String) -> Bool
    ) -> Int64 {
        guard let maxAgeMs = config.maxCacheAgeMs, maxAgeMs > 0 else { return 0 }
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        let now = Date()
        var freedBytes: Int64 = 0

        for itemURL in items {
            let name = itemURL.lastPathComponent
            if Self.isTempArtifactName(name) { continue }
            guard let key = Self.extractKey(fromEntryName: name) else { continue }
            if pinRegistry.isPinned(key) || hasActiveWriter(key) { continue }

            let modDate = (try? itemURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast
            guard Self.isExpired(modDate, maxCacheAgeMs: maxAgeMs, now: now) else { continue }

            let size = Self.computeSize(of: itemURL)
            if (try? fm.removeItem(at: itemURL)) != nil {
                freedBytes += size
            }
        }
        return freedBytes
    }

    /// 执行孤儿临时文件回收、TTL 过期清理及基于最近修改时间的 LRU 容量淘汰。
    ///
    /// Runs orphan temp-file GC, TTL cleanup, and LRU capacity eviction until total
    /// size falls within `config.maxCacheBytes`.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - config: 当前生效缓存配置。Active `CacheConfig`.
    ///   - hasActiveWriter: 检查指定缓存键是否存在活跃写入任务的回调。Active-writer check callback.
    func evictIfNeeded(
        in cacheDir: URL,
        config: CacheConfig,
        hasActiveWriter: (String) -> Bool
    ) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let now = Date()
        var candidates: [EvictCandidate] = []
        var totalBytes: Int64 = 0

        for itemURL in items {
            let name = itemURL.lastPathComponent
            let modDate = (try? itemURL.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate ?? .distantPast

            // Bug #1 fix: garbage-collect stale temp/promoting artifacts.
            if Self.isTempArtifactName(name) {
                let tmpKey = Self.extractKey(fromEntryName: name)
                if (tmpKey == nil || !hasActiveWriter(tmpKey!))
                    && now.timeIntervalSince(modDate) > Self.orphanTempGraceSeconds
                {
                    try? fm.removeItem(at: itemURL)
                }
                continue
            }

            guard let key = Self.extractKey(fromEntryName: name) else { continue }
            let size = Self.computeSize(of: itemURL)

            if let maxAgeMs = config.maxCacheAgeMs,
               Self.isExpired(modDate, maxCacheAgeMs: maxAgeMs, now: now),
               !pinRegistry.isPinned(key),
               !hasActiveWriter(key)
            {
                try? fm.removeItem(at: itemURL)
                continue
            }

            totalBytes += size
            candidates.append(
                EvictCandidate(key: key, url: itemURL, byteSize: size, lastModified: modDate)
            )
        }

        guard totalBytes > config.maxCacheBytes else { return }

        candidates.sort { $0.lastModified < $1.lastModified }
        for item in candidates {
            if totalBytes <= config.maxCacheBytes { break }
            if pinRegistry.isPinned(item.key) || hasActiveWriter(item.key) { continue }
            if (try? fm.removeItem(at: item.url)) != nil {
                totalBytes -= item.byteSize
            }
        }
    }
}
