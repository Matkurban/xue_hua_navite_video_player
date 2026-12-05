import Foundation

/// 线程安全的缓存键引用计数固定注册表（修复多会话/探测重叠 pin/unpin 提前解锁问题）。
///
/// Lock-protected reference-counted pin registry protecting actively playing or
/// probed cache keys from LRU eviction, TTL cleanup, and cache clearing.
final class CachePinRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    /// 对指定 `cacheKey` 递增一次活跃引用计数。
    ///
    /// Increments the active pin reference count for `cacheKey`.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 递增后的当前引用计数；空键返回 `0`。Updated pin count (`0` if empty).
    @discardableResult
    func pin(_ cacheKey: String) -> Int {
        guard !cacheKey.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let next = (counts[cacheKey] ?? 0) + 1
        counts[cacheKey] = next
        return next
    }

    /// 对指定 `cacheKey` 递减一次活跃引用计数；归零后自动移除保护。
    ///
    /// Decrements the active pin reference count for `cacheKey`, removing it when zero.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 递减后的剩余引用计数（`>= 0`）。Remaining pin count (`>= 0`).
    @discardableResult
    func unpin(_ cacheKey: String) -> Int {
        guard !cacheKey.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        let current = counts[cacheKey] ?? 0
        if current <= 1 {
            counts.removeValue(forKey: cacheKey)
            return 0
        }
        let next = current - 1
        counts[cacheKey] = next
        return next
    }

    /// 判断 `cacheKey` 当前是否处于固定保护状态。
    ///
    /// Returns `true` if `cacheKey` currently holds one or more active pins.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 已固定返回 `true`，否则返回 `false`。`true` if pinned; `false` otherwise.
    func isPinned(_ cacheKey: String) -> Bool {
        guard !cacheKey.isEmpty else { return false }
        lock.lock()
        defer { lock.unlock() }
        return (counts[cacheKey] ?? 0) > 0
    }

    /// 获取 `cacheKey` 当前的引用计数值。
    ///
    /// Returns the current pin reference count for `cacheKey`.
    ///
    /// - Parameter cacheKey: 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
    /// - Returns: 当前引用计数（未固定时为 `0`）。Current pin count (`0` if unpinned).
    func pinCount(_ cacheKey: String) -> Int {
        guard !cacheKey.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        return counts[cacheKey] ?? 0
    }

    /// 清空全部引用计数记录。
    ///
    /// Clears all pin counts.
    func clear() {
        lock.lock()
        defer { lock.unlock() }
        counts.removeAll()
    }
}
