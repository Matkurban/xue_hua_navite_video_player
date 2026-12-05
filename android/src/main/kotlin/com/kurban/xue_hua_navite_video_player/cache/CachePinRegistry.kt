package com.kurban.xue_hua_navite_video_player.cache

import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * 线程安全的缓存键引用计数固定注册表（修复多线程/探测重叠 pin/unpin 提前解锁问题）。
 *
 * Thread-safe reference-counted pin registry protecting actively playing or probed
 * cache keys from LRU eviction, TTL cleanup, and cache clearing.
 */
internal class CachePinRegistry {
    private val counts = ConcurrentHashMap<String, AtomicInteger>()

    /**
     * 对指定 [cacheKey] 递增一次活跃引用计数。
     *
     * Increments the active reference pin count for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 递增后的当前引用计数；若 [cacheKey] 为空则返回 `0`。Updated pin count (`0` if blank).
     */
    fun pin(cacheKey: String?): Int {
        if (cacheKey.isNullOrBlank()) return 0
        var result = 0
        counts.compute(cacheKey) { _, existing ->
            val counter = existing ?: AtomicInteger(0)
            result = counter.incrementAndGet()
            counter
        }
        return result
    }

    /**
     * 对指定 [cacheKey] 递减一次活跃引用计数；归零后自动移除保护。
     *
     * Decrements the active reference pin count for [cacheKey], removing the entry when zero.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 递减后的剩余引用计数（`>= 0`）。Remaining pin count (`>= 0`).
     */
    fun unpin(cacheKey: String?): Int {
        if (cacheKey.isNullOrBlank()) return 0
        var result = 0
        counts.computeIfPresent(cacheKey) { _, counter ->
            val next = counter.decrementAndGet()
            if (next <= 0) {
                result = 0
                null
            } else {
                result = next
                counter
            }
        }
        return result
    }

    /**
     * 判断 [cacheKey] 当前是否处于固定保护状态。
     *
     * Returns `true` if [cacheKey] currently holds one or more active pins.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 已固定返回 `true`，否则返回 `false`。`true` if pinned; `false` otherwise.
     */
    fun isPinned(cacheKey: String?): Boolean {
        if (cacheKey.isNullOrBlank()) return false
        return (counts[cacheKey]?.get() ?: 0) > 0
    }

    /**
     * 获取 [cacheKey] 当前的引用计数值。
     *
     * Returns the current reference pin count for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 当前引用计数（未固定时为 `0`）。Current pin count (`0` if unpinned).
     */
    fun pinCount(cacheKey: String?): Int {
        if (cacheKey.isNullOrBlank()) return 0
        return counts[cacheKey]?.get() ?: 0
    }

    /**
     * 清空全部引用计数记录（仅供测试重置使用）。
     *
     * Clears all pin counts (for test teardown).
     */
    fun clear() {
        counts.clear()
    }
}
