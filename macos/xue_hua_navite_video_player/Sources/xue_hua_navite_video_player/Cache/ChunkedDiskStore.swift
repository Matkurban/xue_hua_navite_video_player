import Foundation

/// Apple 端固定分片磁盘存储层（统一 Schema v2 协议）。
///
/// 管理 `<cacheKey><ext>` 完整文件与 `<cacheKey>.part/` 分片目录（`<i>.chk` / `<i>.chk.part`），
/// 提供每键串行互斥锁、旧版 `.seg` 自动迁移、原子提升合并及不修改 LRU 时间戳的只读状态查询。
///
/// Apple fixed-chunk on-disk storage layer (Schema v2) managing complete cached
/// files, `.part/` chunk directories, per-key locks, legacy `.seg` migration,
/// atomic promotion, and read-only status inspection.
final class ChunkedDiskStore: @unchecked Sendable {
    private let locksGuard = NSLock()
    private var keyLocks: [String: NSRecursiveLock] = [:]

    /// 在 `cacheKey` 专属的递归互斥锁保护下执行临界区操作 `action`。
    ///
    /// Executes `action` under a per-key lock to serialize promotion, reset, and deletion.
    ///
    /// - Parameters:
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - action: 受锁保护的闭包。Critical-section closure.
    /// - Returns: `action` 的执行返回值。Return value of `action`.
    func withKeyLock<T>(_ cacheKey: String, _ action: () -> T) -> T {
        let lock: NSRecursiveLock = {
            locksGuard.lock()
            defer { locksGuard.unlock() }
            if let existing = keyLocks[cacheKey] {
                return existing
            }
            let created = NSRecursiveLock()
            keyLocks[cacheKey] = created
            return created
        }()
        lock.lock()
        defer { lock.unlock() }
        return action()
    }

    /// 查找 `cacheDir` 中 `cacheKey` 对应的 100% 完整媒体文件（严格过滤 `.tmp`/`.promoting`/`.part`/`.json`）。
    ///
    /// 只读查询，绝不修改文件 `modificationDate`（修复 v2.9.1 `isCached` 破坏 LRU 的问题）；
    /// 若配置了 `maxCacheAgeMs` 且已过期且未固定，自动删除并返回 `nil`。
    ///
    /// Finds a complete non-empty cached media file for `cacheKey` without mutating LRU timestamps.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - maxCacheAgeMs: 可选 TTL 有效期（毫秒）。Optional TTL in ms.
    ///   - isPinned: 检查是否被固定的回调。Pin-check callback.
    /// - Returns: 命中的完整文件 URL，未命中或已过期返回 `nil`。Complete file URL or `nil`.
    func findCompleteFile(
        in cacheDir: URL,
        cacheKey: String,
        maxCacheAgeMs: Int64? = nil,
        isPinned: (String) -> Bool = { _ in false }
    ) -> URL? {
        let fm = FileManager.default
        for ext in HttpRangeUtils.knownMediaExtensions {
            let candidate = cacheDir.appendingPathComponent("\(cacheKey)\(ext)")
            if fm.fileExists(atPath: candidate.path),
               let valid = validateCompleteCandidate(
                   candidate,
                   cacheKey: cacheKey,
                   maxCacheAgeMs: maxCacheAgeMs,
                   isPinned: isPinned
               )
            {
                return valid
            }
        }

        guard let items = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let prefix = "\(cacheKey)."
        for item in items {
            let name = item.lastPathComponent
            guard name.hasPrefix(prefix) else { continue }
            // Bug #1 fix: strictly reject any `.tmp`, `.promoting`, `.part`, `.json` artifact.
            if Self.isNonCompleteArtifact(name) { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: item.path, isDirectory: &isDir), !isDir.boolValue else {
                continue
            }
            if let valid = validateCompleteCandidate(
                item,
                cacheKey: cacheKey,
                maxCacheAgeMs: maxCacheAgeMs,
                isPinned: isPinned
            ) {
                return valid
            }
        }
        return nil
    }

    private func validateCompleteCandidate(
        _ url: URL,
        cacheKey: String,
        maxCacheAgeMs: Int64?,
        isPinned: (String) -> Bool
    ) -> URL? {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size > 0
        else {
            return nil
        }
        if let maxAgeMs = maxCacheAgeMs,
           let modDate = attrs[.modificationDate] as? Date,
           CacheEvictionManager.isExpired(modDate, maxCacheAgeMs: maxAgeMs),
           !isPinned(cacheKey)
        {
            try? fm.removeItem(at: url)
            return nil
        }
        return url
    }

    /// 刷新完整缓存文件的修改时间以更新 LRU 热度。
    ///
    /// Updates the modification timestamp of `url` to refresh its LRU recency.
    ///
    /// - Parameter url: 目标完整缓存文件 URL。Target complete file URL.
    func touchFileBestEffort(_ url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    /// 返回 `cacheKey` 对应的 `.part` 分片目录 URL。
    ///
    /// Returns the `.part` directory URL for `cacheKey` under `cacheDir`.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 分片目录 URL。Segment directory URL.
    func partDir(in cacheDir: URL, cacheKey: String) -> URL {
        cacheDir.appendingPathComponent("\(cacheKey).part", isDirectory: true)
    }

    /// 返回已完成分片文件 URL（`<i>.chk`）。
    ///
    /// Returns the completed chunk file URL (`<i>.chk`) for `chunkIndex`.
    ///
    /// - Parameters:
    ///   - partDir: 分片目录 URL。Segment directory URL.
    ///   - chunkIndex: 从 0 开始的分片索引。Zero-based chunk index.
    /// - Returns: 已完成分片文件 URL。Completed chunk file URL.
    func chunkFile(in partDir: URL, chunkIndex: Int) -> URL {
        partDir.appendingPathComponent("\(chunkIndex).chk")
    }

    /// 返回下载中分片临时文件 URL（`<i>.chk.part`）。
    ///
    /// Returns the in-progress partial chunk file URL (`<i>.chk.part`) for `chunkIndex`.
    ///
    /// - Parameters:
    ///   - partDir: 分片目录 URL。Segment directory URL.
    ///   - chunkIndex: 从 0 开始的分片索引。Zero-based chunk index.
    /// - Returns: 下载中分片文件 URL。In-progress chunk file URL.
    func chunkPartFile(in partDir: URL, chunkIndex: Int) -> URL {
        partDir.appendingPathComponent("\(chunkIndex).chk.part")
    }

    /// 确保 `<cacheKey>.part` 目录符合 Schema v2 规范；检测到旧版 `.seg` 或非 v2 元数据时自动清理重建。
    ///
    /// Ensures `<cacheKey>.part` conforms to Schema v2, deleting and recreating any
    /// legacy v2.x `.seg` or non-v2 directory cleanly.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 就绪的 Schema v2 分片目录 URL。Ready Schema v2 segment directory URL.
    @discardableResult
    func ensureV2PartDir(in cacheDir: URL, cacheKey: String) -> URL {
        withKeyLock(cacheKey) {
            let fm = FileManager.default
            let dir = partDir(in: cacheDir, cacheKey: cacheKey)
            if fm.fileExists(atPath: dir.path) {
                var needsReset = false
                let metaFile = dir.appendingPathComponent("meta.json")
                if fm.fileExists(atPath: metaFile.path) && MediaCacheEntryMeta.read(from: dir) == nil {
                    needsReset = true
                }
                if !needsReset, let items = try? fm.contentsOfDirectory(atPath: dir.path) {
                    if items.contains(where: { $0.hasSuffix(".seg") }) {
                        needsReset = true
                    }
                }
                if needsReset {
                    try? fm.removeItem(at: dir)
                }
            }
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
            return dir
        }
    }

    /// 在每键锁保护下删除并重建 `<cacheKey>.part` 目录（用于内容校验不一致重置）。
    ///
    /// Deletes and recreates `<cacheKey>.part` under the per-key lock.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func resetPartDir(in cacheDir: URL, cacheKey: String) {
        withKeyLock(cacheKey) {
            let fm = FileManager.default
            let dir = partDir(in: cacheDir, cacheKey: cacheKey)
            if fm.fileExists(atPath: dir.path) {
                try? fm.removeItem(at: dir)
            }
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: nil)
        }
    }

    /// 检查分片 `chunkIndex` 是否已完整落盘为 `<i>.chk` 且字节长度精确匹配。
    ///
    /// Checks whether `chunkIndex` exists as a complete `<i>.chk` file with exact expected length.
    ///
    /// - Parameters:
    ///   - partDir: 分片目录 URL。Segment directory URL.
    ///   - chunkIndex: 分片索引。Zero-based chunk index.
    ///   - meta: 条目 Schema v2 元数据。Entry Schema v2 metadata.
    /// - Returns: 完整匹配返回 `true`，否则返回 `false`。`true` if complete and verified.
    func isChunkComplete(in partDir: URL, chunkIndex: Int, meta: MediaCacheEntryMeta) -> Bool {
        let expected = meta.expectedChunkLength(chunkIndex)
        guard expected > 0 else { return false }
        let file = chunkFile(in: partDir, chunkIndex: chunkIndex)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let len = (attrs[.size] as? NSNumber)?.int64Value
        else {
            return false
        }
        return len == expected
    }

    /// 返回分片 `chunkIndex` 当前已落盘的有效字节数。
    ///
    /// Returns the number of valid bytes currently persisted for `chunkIndex`.
    ///
    /// - Parameters:
    ///   - partDir: 分片目录 URL。Segment directory URL.
    ///   - chunkIndex: 分片索引。Zero-based chunk index.
    ///   - meta: 条目 Schema v2 元数据。Entry Schema v2 metadata.
    /// - Returns: 已落盘字节数（`0..expectedLength`）。Persisted byte count.
    func existingChunkBytes(in partDir: URL, chunkIndex: Int, meta: MediaCacheEntryMeta) -> Int64 {
        let expected = meta.expectedChunkLength(chunkIndex)
        guard expected > 0 else { return 0 }
        let complete = chunkFile(in: partDir, chunkIndex: chunkIndex)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: complete.path),
           let len = (attrs[.size] as? NSNumber)?.int64Value,
           len == expected
        {
            return expected
        }
        let part = chunkPartFile(in: partDir, chunkIndex: chunkIndex)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: part.path),
           let len = (attrs[.size] as? NSNumber)?.int64Value
        {
            return min(max(0, len), expected)
        }
        return 0
    }

    /// 校验 `<i>.chk.part` 精确长度后原子重命名为 `<i>.chk`。
    ///
    /// Validates `<i>.chk.part` against `expectedLength` and atomically renames it to `<i>.chk`.
    ///
    /// - Parameters:
    ///   - partDir: 分片目录 URL。Segment directory URL.
    ///   - chunkIndex: 分片索引。Zero-based chunk index.
    ///   - expectedLength: 期望精确字节长度。Exact expected byte length.
    /// - Returns: 重命名成功返回 `true`，否则返回 `false`。`true` if finalized atomically.
    @discardableResult
    func finalizeChunk(in partDir: URL, chunkIndex: Int, expectedLength: Int64) -> Bool {
        let fm = FileManager.default
        let part = chunkPartFile(in: partDir, chunkIndex: chunkIndex)
        guard let attrs = try? fm.attributesOfItem(atPath: part.path),
              let len = (attrs[.size] as? NSNumber)?.int64Value,
              len >= expectedLength
        else {
            return false
        }
        if len > expectedLength {
            if let handle = try? FileHandle(forUpdating: part) {
                try? handle.compatTruncate(atOffset: UInt64(expectedLength))
                handle.compatSynchronize()
                handle.compatClose()
            } else {
                return false
            }
        }
        let target = chunkFile(in: partDir, chunkIndex: chunkIndex)
        do {
            if fm.fileExists(atPath: target.path) {
                _ = try fm.replaceItemAt(target, withItemAt: part)
            } else {
                try fm.moveItem(at: part, to: target)
            }
            return true
        } catch {
            return false
        }
    }

    /// 在每键锁保护下且无活跃写入器时，检查全部 `0..chunkCount-1` 分片是否就绪并原子提升为完整文件。
    ///
    /// Promotes all completed chunks into `<cacheDir>/<cacheKey><ext>` atomically
    /// via `<cacheKey><ext>.promoting.tmp.<id>` once every chunk is verified and no active writers remain.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - hasActiveWriter: 检查是否存在活跃写入器的回调。Active-writer check callback.
    /// - Returns: 提升成功或已存在完整文件返回 `true`，否则返回 `false`。`true` if promoted/complete.
    @discardableResult
    func tryPromoteIfComplete(
        in cacheDir: URL,
        cacheKey: String,
        hasActiveWriter: (String) -> Bool
    ) -> Bool {
        withKeyLock(cacheKey) {
            if hasActiveWriter(cacheKey) { return false }
            let fm = FileManager.default
            let pDir = partDir(in: cacheDir, cacheKey: cacheKey)

            if findCompleteFile(in: cacheDir, cacheKey: cacheKey) != nil {
                try? fm.removeItem(at: pDir)
                return true
            }
            guard fm.fileExists(atPath: pDir.path),
                  let meta = MediaCacheEntryMeta.read(from: pDir),
                  meta.totalLength > 0,
                  meta.chunkCount > 0
            else {
                return false
            }

            for i in 0..<meta.chunkCount {
                if !isChunkComplete(in: pDir, chunkIndex: i, meta: meta) {
                    return false
                }
            }

            let targetURL = cacheDir.appendingPathComponent("\(cacheKey)\(meta.ext)")
            if meta.chunkCount == 1 {
                let firstChunk = chunkFile(in: pDir, chunkIndex: 0)
                do {
                    if fm.fileExists(atPath: targetURL.path) {
                        _ = try fm.replaceItemAt(targetURL, withItemAt: firstChunk)
                    } else {
                        try fm.moveItem(at: firstChunk, to: targetURL)
                    }
                    try? fm.removeItem(at: pDir)
                    return true
                } catch {
                    return false
                }
            }

            // Bug #1 fix: use `.promoting.tmp.<uuid>` naming so incomplete files are never matched.
            let tmpURL = cacheDir.appendingPathComponent(
                "\(cacheKey)\(meta.ext).promoting.tmp.\(UUID().uuidString)"
            )
            fm.createFile(atPath: tmpURL.path, contents: nil, attributes: nil)
            guard let outHandle = try? FileHandle(forWritingTo: tmpURL) else {
                try? fm.removeItem(at: tmpURL)
                return false
            }
            var writeFailed = false
            for i in 0..<meta.chunkCount {
                let cURL = chunkFile(in: pDir, chunkIndex: i)
                guard let inHandle = try? FileHandle(forReadingFrom: cURL) else {
                    writeFailed = true
                    break
                }
                while true {
                    let chunkData = (try? inHandle.compatRead(upToCount: 64 * 1024)) ?? Data()
                    if chunkData.isEmpty { break }
                    do {
                        try outHandle.compatWrite(chunkData)
                    } catch {
                        writeFailed = true
                        break
                    }
                }
                inHandle.compatClose()
                if writeFailed { break }
            }
            outHandle.compatSynchronize()
            outHandle.compatClose()

            if writeFailed {
                try? fm.removeItem(at: tmpURL)
                return false
            }

            let promotedSize = (try? fm.attributesOfItem(atPath: tmpURL.path)[.size] as? NSNumber)?
                .int64Value ?? -1
            if promotedSize != meta.totalLength {
                try? fm.removeItem(at: tmpURL)
                return false
            }

            do {
                if fm.fileExists(atPath: targetURL.path) {
                    _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
                } else {
                    try fm.moveItem(at: tmpURL, to: targetURL)
                }
                try? fm.removeItem(at: pDir)
                return true
            } catch {
                try? fm.removeItem(at: tmpURL)
                return false
            }
        }
    }

    /// 查询指定 `cacheKey` 的详细磁盘缓存状态快照（只读，不修改 LRU 时间戳）。
    ///
    /// Queries a read-only `CacheStatusData` snapshot for `cacheKey`.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    ///   - maxCacheAgeMs: 可选 TTL 有效期（毫秒）。Optional cache TTL in ms.
    ///   - isDownloading: 当前是否正在活跃下载。Whether actively downloading.
    ///   - isPinned: 检查是否被固定的回调。Pin-check callback.
    /// - Returns: 包含状态、已缓存字节、总字节与分片数的 `CacheStatusData`。Detailed status snapshot.
    func getCacheStatus(
        in cacheDir: URL,
        cacheKey: String,
        maxCacheAgeMs: Int64?,
        isDownloading: Bool,
        isPinned: (String) -> Bool
    ) -> CacheStatusData {
        if let complete = findCompleteFile(
            in: cacheDir,
            cacheKey: cacheKey,
            maxCacheAgeMs: maxCacheAgeMs,
            isPinned: isPinned
        ) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: complete.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let modMs = (attrs?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970 * 1000.0) }
            return CacheStatusData(
                cacheKey: cacheKey,
                state: .complete,
                cachedBytes: size,
                totalBytes: size,
                completedSegments: 1,
                totalSegments: 1,
                lastModifiedMs: modMs
            )
        }

        let pDir = partDir(in: cacheDir, cacheKey: cacheKey)
        guard let meta = MediaCacheEntryMeta.read(from: pDir) else {
            return CacheStatusData(
                cacheKey: cacheKey,
                state: isDownloading ? .downloading : .notCached,
                cachedBytes: 0,
                totalBytes: nil,
                completedSegments: 0,
                totalSegments: nil,
                lastModifiedMs: nil
            )
        }

        var cachedBytes: Int64 = 0
        var completedSegments: Int64 = 0
        for i in 0..<meta.chunkCount {
            if isChunkComplete(in: pDir, chunkIndex: i, meta: meta) {
                completedSegments += 1
                cachedBytes += meta.expectedChunkLength(i)
            } else {
                cachedBytes += existingChunkBytes(in: pDir, chunkIndex: i, meta: meta)
            }
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: pDir.path)
        let modMs = (attrs?[.modificationDate] as? Date).map { Int64($0.timeIntervalSince1970 * 1000.0) }
        let state: NativeCacheState = isDownloading ? .downloading : (cachedBytes > 0 ? .partial : .notCached)
        return CacheStatusData(
            cacheKey: cacheKey,
            state: state,
            cachedBytes: cachedBytes,
            totalBytes: meta.totalLength > 0 ? meta.totalLength : nil,
            completedSegments: completedSegments,
            totalSegments: meta.chunkCount > 0 ? Int64(meta.chunkCount) : nil,
            lastModifiedMs: modMs
        )
    }

    /// 在每键锁保护下删除 `cacheKey` 对应的全部完整文件、分片目录与临时产物。
    ///
    /// Removes all complete files, `.part` directories, and temporary artifacts for `cacheKey`.
    ///
    /// - Parameters:
    ///   - cacheDir: 缓存根目录 URL。Cache root directory URL.
    ///   - cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    func removeCache(in cacheDir: URL, cacheKey: String) {
        withKeyLock(cacheKey) {
            let fm = FileManager.default
            guard let items = try? fm.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) else {
                return
            }
            for item in items {
                let name = item.lastPathComponent
                if name == "\(cacheKey).part" || name.hasPrefix("\(cacheKey).") {
                    try? fm.removeItem(at: item)
                }
            }
        }
    }

    /// 判断文件名是否包含非完整缓存标识（`.tmp`、`.promoting`、`.part`、`.json`）。
    ///
    /// Returns `true` if `name` contains `.tmp`, `.promoting`, `.part`, or `.json`.
    ///
    /// - Parameter name: 文件名。File basename.
    /// - Returns: 属于非完整文件返回 `true`，否则返回 `false`。`true` if non-complete artifact.
    static func isNonCompleteArtifact(_ name: String) -> Bool {
        name.contains(".tmp") || name.contains(".promoting") || name.contains(".part") || name.contains(".json")
    }
}
