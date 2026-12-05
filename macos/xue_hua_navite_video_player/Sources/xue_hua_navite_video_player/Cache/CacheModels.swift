import Foundation

/// 统一跨平台磁盘分片缓存元数据模型（Schema v2，与 Dart 及 Android Kotlin 协议完全一致）。
///
/// Unified cross-platform on-disk segmented cache metadata model (Schema v2,
/// compatible across Dart, Android Kotlin, iOS, and macOS).
struct MediaCacheEntryMeta: Codable, Sendable {
    /// 当前磁盘分片协议版本号（固定为 `2`）。Current schema version (`2`).
    static let currentSchemaVersion: Int = 2

    /// 协议版本号（`2`）。Schema version (`2`).
    let schemaVersion: Int
    /// 原始远程媒体 URL。Original remote media URL.
    let url: String
    /// 媒体总字节数（未知时为 `-1`）。Total byte length (`-1` if unknown).
    let totalLength: Int64
    /// 固定分片大小（字节）。Fixed chunk size in bytes.
    let chunkSize: Int64
    /// 总分片数量。Total number of chunks.
    let chunkCount: Int
    /// 媒体 MIME Content-Type。Media MIME Content-Type.
    let contentType: String
    /// 规范化容器扩展名（带 `.` 前缀）。Canonical extension with leading dot.
    let ext: String
    /// 可选上游 `ETag` 响应头。Optional upstream `ETag` header.
    let etag: String?
    /// 可选上游 `Last-Modified` 响应头。Optional upstream `Last-Modified` header.
    let lastModified: String?
    /// 上游是否支持 `Range` 字节范围请求。Whether upstream supports byte ranges.
    let supportsRange: Bool
    /// 首次创建时间戳（Unix 毫秒）。Creation timestamp in epoch ms.
    let createdAtMs: Int64
    /// 最近更新时间戳（Unix 毫秒）。Last update timestamp in epoch ms.
    let updatedAtMs: Int64

    /// 根据总长度与分片大小计算总分片数。
    ///
    /// Computes total chunk count from `totalLength` and `chunkSize`.
    ///
    /// - Parameters:
    ///   - totalLength: 媒体总字节数。Total byte length.
    ///   - chunkSize: 固定分片字节数。Fixed chunk size in bytes.
    /// - Returns: 总分片数（未知长度时返回 `0`）。Total chunk count (`0` if unknown).
    static func computeChunkCount(totalLength: Int64, chunkSize: Int64) -> Int {
        guard totalLength > 0, chunkSize > 0 else { return 0 }
        return Int((totalLength + chunkSize - 1) / chunkSize)
    }

    /// 计算分片 `chunkIndex` 的全局起始字节偏移量（包含）。
    ///
    /// Computes the inclusive global start byte offset for `chunkIndex`.
    ///
    /// - Parameter chunkIndex: 从 0 开始的分片索引。Zero-based chunk index.
    /// - Returns: 全局起始字节偏移量。Global inclusive start offset.
    func chunkStartOffset(_ chunkIndex: Int) -> Int64 {
        Int64(chunkIndex) * chunkSize
    }

    /// 计算分片 `chunkIndex` 的全局结束字节偏移量（不包含）。
    ///
    /// Computes the exclusive global end byte offset for `chunkIndex`.
    ///
    /// - Parameter chunkIndex: 从 0 开始的分片索引。Zero-based chunk index.
    /// - Returns: 全局结束字节偏移量。Global exclusive end offset.
    func chunkEndExclusive(_ chunkIndex: Int) -> Int64 {
        if totalLength <= 0 {
            return Int64(chunkIndex + 1) * chunkSize
        }
        return min(totalLength, Int64(chunkIndex + 1) * chunkSize)
    }

    /// 计算分片 `chunkIndex` 的期望精确字节长度。
    ///
    /// Computes the exact expected byte length for `chunkIndex`.
    ///
    /// - Parameter chunkIndex: 从 0 开始的分片索引。Zero-based chunk index.
    /// - Returns: 期望精确字节长度（越界时返回 `0`）。Expected byte length (`0` if out of bounds).
    func expectedChunkLength(_ chunkIndex: Int) -> Int64 {
        guard chunkIndex >= 0, totalLength > 0 else { return 0 }
        let start = chunkStartOffset(chunkIndex)
        guard start < totalLength else { return 0 }
        return chunkEndExclusive(chunkIndex) - start
    }

    /// 检查新观测到的上游校验头或总长度是否与当前元数据冲突。
    ///
    /// Checks whether newly observed upstream validators or length conflict with this metadata.
    ///
    /// - Parameters:
    ///   - newEtag: 上游新返回的 `ETag`。Newly observed `ETag`.
    ///   - newLastModified: 上游新返回的 `Last-Modified`。Newly observed `Last-Modified`.
    ///   - newTotalLength: 上游新返回的总长度。Newly observed total length.
    /// - Returns: 存在版本或长度冲突时返回 `true`，否则返回 `false`。`true` if mismatch detected.
    func conflictsWith(
        newEtag: String? = nil,
        newLastModified: String? = nil,
        newTotalLength: Int64? = nil
    ) -> Bool {
        if let nt = newTotalLength, nt > 0, totalLength > 0, nt != totalLength {
            return true
        }
        if let ne = newEtag, !ne.isEmpty, let oe = etag, !oe.isEmpty, ne != oe {
            return true
        }
        if let nl = newLastModified, !nl.isEmpty, let ol = lastModified, !ol.isEmpty, nl != ol {
            return true
        }
        return false
    }

    /// 从分片目录 `partDir` 读取 `meta.json`；若不存在、损坏或协议版本非 `2` 则返回 `nil`。
    ///
    /// Reads `meta.json` from `partDir`, returning `nil` if missing, corrupt, or non-v2.
    ///
    /// - Parameter partDir: 分片目录 URL。Segment directory URL.
    /// - Returns: 有效的 `MediaCacheEntryMeta` 或 `nil`。Valid metadata or `nil`.
    static func read(from partDir: URL) -> MediaCacheEntryMeta? {
        let fileURL = partDir.appendingPathComponent("meta.json")
        guard let data = try? Data(contentsOf: fileURL),
              let meta = try? JSONDecoder().decode(MediaCacheEntryMeta.self, from: data),
              meta.schemaVersion == currentSchemaVersion,
              meta.chunkSize > 0
        else {
            return nil
        }
        return meta
    }

    /// 通过临时文件写入并原子替换的方式将当前元数据持久化到 `partDir/meta.json`。
    ///
    /// Atomically persists this metadata to `partDir/meta.json` via temp-file replacement.
    ///
    /// - Parameter partDir: 目标分片目录 URL。Target segment directory URL.
    func write(to partDir: URL) {
        let fm = FileManager.default
        try? fm.createDirectory(at: partDir, withIntermediateDirectories: true, attributes: nil)
        let targetURL = partDir.appendingPathComponent("meta.json")
        let tmpURL = partDir.appendingPathComponent("meta.json.tmp.\(UUID().uuidString)")
        guard let data = try? JSONEncoder().encode(self) else { return }
        do {
            try data.write(to: tmpURL, options: .atomic)
            if fm.fileExists(atPath: targetURL.path) {
                _ = try fm.replaceItemAt(targetURL, withItemAt: tmpURL)
            } else {
                try fm.moveItem(at: tmpURL, to: targetURL)
            }
        } catch {
            try? fm.removeItem(at: tmpURL)
        }
    }
}
