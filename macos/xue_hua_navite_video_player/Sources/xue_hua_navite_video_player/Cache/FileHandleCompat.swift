import Foundation

/// 兼容 iOS 13.0+ 与 macOS 10.15+ 的 `FileHandle` 安全封装扩展。
///
/// Compatibility wrappers around `FileHandle` operations supporting both
/// iOS 13.0+ and macOS 10.15+ without deprecation warnings or availability crashes.
extension FileHandle {
    /// 安全定位至指定字节偏移量。
    ///
    /// Safely seeks the file handle to `offset`.
    ///
    /// - Parameter offset: 目标字节偏移量。Target byte offset.
    func compatSeek(toOffset offset: UInt64) throws {
        if #available(iOS 13.0, macOS 10.15, *) {
            try seek(toOffset: offset)
        } else {
            seek(toFileOffset: offset)
        }
    }

    /// 安全定位至文件末尾并返回当前文件长度。
    ///
    /// Safely seeks to end-of-file and returns the resulting byte offset.
    ///
    /// - Returns: 文件当前总字节长度。Current file length in bytes.
    @discardableResult
    func compatSeekToEnd() throws -> UInt64 {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            return try seekToEnd()
        } else {
            return seekToEndOfFile()
        }
    }

    /// 安全读取最多 `count` 字节数据。
    ///
    /// Safely reads up to `count` bytes from the current file offset.
    ///
    /// - Parameter count: 最大读取字节数。Maximum bytes to read.
    /// - Returns: 读取到的 `Data`（到达 EOF 时返回空 `Data`）。Read `Data` (empty on EOF).
    func compatRead(upToCount count: Int) throws -> Data {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            return try read(upToCount: count) ?? Data()
        } else {
            return readData(ofLength: count)
        }
    }

    /// 安全写入字节数据至当前偏移位置。
    ///
    /// Safely writes `data` at the current file offset.
    ///
    /// - Parameter data: 待写入的字节数据。Bytes to write.
    func compatWrite(_ data: Data) throws {
        if #available(iOS 13.4, macOS 10.15.4, *) {
            try write(contentsOf: data)
        } else {
            write(data)
        }
    }

    /// 安全截断文件至指定长度 `offset`。
    ///
    /// Safely truncates the file to `offset` bytes.
    ///
    /// - Parameter offset: 目标截断字节长度。Target byte length.
    func compatTruncate(atOffset offset: UInt64) throws {
        if #available(iOS 13.0, macOS 10.15, *) {
            try truncate(atOffset: offset)
        } else {
            truncateFile(atOffset: offset)
        }
    }

    /// 安全刷新文件缓冲区至磁盘。
    ///
    /// Safely synchronizes buffered writes to disk.
    func compatSynchronize() {
        if #available(iOS 13.0, macOS 10.15, *) {
            try? synchronize()
        } else {
            synchronizeFile()
        }
    }

    /// 安全关闭文件句柄。
    ///
    /// Safely closes the file handle.
    func compatClose() {
        if #available(iOS 13.0, macOS 10.15, *) {
            try? close()
        } else {
            closeFile()
        }
    }
}
