package com.kurban.xue_hua_navite_video_player.cache

import java.io.File

/**
 * Android 磁盘缓存淘汰与治理器：负责孤儿临时文件回收、TTL 过期清理与基于最近修改时间的 LRU 淘汰。
 *
 * Android disk cache governance manager responsible for orphan temp-file GC,
 * TTL expiration cleanup, and LRU capacity eviction.
 *
 * @property pinRegistry 线程安全的引用计数固定注册表。Thread-safe reference-counted pin registry.
 */
internal class CacheEvictionManager(
    internal val pinRegistry: CachePinRegistry,
) {
    private data class EvictCandidate(
        val key: String,
        val file: File,
        val byteSize: Long,
        val lastModifiedMs: Long,
    )

    /**
     * 清理 [cacheDir] 下所有超过 `config.maxCacheAgeMs` 且未被固定或正在写入的过期条目。
     *
     * Purges all non-pinned, non-active cached entries in [cacheDir] older than `config.maxCacheAgeMs`.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param config 当前生效缓存配置。Active [CacheConfig].
     * @param hasActiveWriter 判断指定缓存键是否存在活跃写入任务的回调。Active-writer check callback.
     * @return 本次清理释放的总字节数。Total freed disk space in bytes.
     */
    fun clearExpiredCache(
        cacheDir: File,
        config: CacheConfig,
        hasActiveWriter: (String) -> Boolean,
    ): Long {
        val maxAgeMs = config.maxCacheAgeMs ?: return 0L
        if (!cacheDir.isDirectory) return 0L

        val nowMs = System.currentTimeMillis()
        var freedBytes = 0L
        val children = cacheDir.listFiles() ?: return 0L

        for (child in children) {
            val name = child.name
            if (name == "exo_simple_cache" || isTempArtifactName(name)) continue
            val key = extractKeyFromEntryName(name) ?: continue
            if (pinRegistry.isPinned(key) || hasActiveWriter(key)) continue
            if (!isExpired(child.lastModified(), maxAgeMs, nowMs)) continue

            val size = computeSize(child)
            if (deleteRecursivelySafe(child)) {
                freedBytes += size
            }
        }
        return freedBytes
    }

    /**
     * 执行孤儿临时文件回收、TTL 过期清理及基于 LRU 的容量上限淘汰。
     *
     * Runs orphan temp-file GC, TTL expiration cleanup, and LRU capacity eviction
     * until usage falls within `config.maxCacheBytes`.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param config 当前生效缓存配置。Active [CacheConfig].
     * @param hasActiveWriter 判断指定缓存键是否存在活跃写入任务的回调。Active-writer check callback.
     */
    fun evictIfNeeded(
        cacheDir: File,
        config: CacheConfig,
        hasActiveWriter: (String) -> Boolean,
    ) {
        if (!cacheDir.isDirectory) return
        val nowMs = System.currentTimeMillis()
        val maxBytes = config.maxCacheBytes
        val maxAgeMs = config.maxCacheAgeMs
        val candidates = ArrayList<EvictCandidate>()
        var totalBytes = 0L

        val children = cacheDir.listFiles() ?: return
        for (child in children) {
            val name = child.name
            if (name == "exo_simple_cache") continue

            if (isTempArtifactName(name)) {
                val tmpKey = extractKeyFromEntryName(name)
                if ((tmpKey == null || !hasActiveWriter(tmpKey)) &&
                    nowMs - child.lastModified() > ORPHAN_TEMP_GRACE_MS
                ) {
                    deleteRecursivelySafe(child)
                }
                continue
            }

            val key = extractKeyFromEntryName(name) ?: continue
            val size = computeSize(child)
            val modMs = child.lastModified()

            if (maxAgeMs != null &&
                isExpired(modMs, maxAgeMs, nowMs) &&
                !pinRegistry.isPinned(key) &&
                !hasActiveWriter(key)
            ) {
                deleteRecursivelySafe(child)
                continue
            }

            totalBytes += size
            candidates.add(EvictCandidate(key, child, size, modMs))
        }

        if (totalBytes <= maxBytes) return

        candidates.sortBy { it.lastModifiedMs }
        for (item in candidates) {
            if (totalBytes <= maxBytes) break
            if (pinRegistry.isPinned(item.key)) continue
            if (hasActiveWriter(item.key)) continue
            if (deleteRecursivelySafe(item.file)) {
                totalBytes -= item.byteSize
            }
        }
    }

    /**
     * 伴生对象：提供临时文件判断、TTL 判定与目录大小统计等静态工具。
     *
     * Companion object providing temp-artifact filtering, TTL checks, and size utilities.
     */
    companion object {
        private const val ORPHAN_TEMP_GRACE_MS: Long = 30_000L

        /**
         * 判断文件名是否属于写入/提升阶段的临时产物（包含 `.tmp` 或 `.promoting`）。
         *
         * Returns `true` if [name] contains `.tmp` or `.promoting`.
         *
         * @param name 文件或目录名称。File or directory basename.
         * @return 为临时产物返回 `true`，否则返回 `false`。`true` if temporary artifact.
         */
        fun isTempArtifactName(name: String): Boolean {
            return name.contains(".tmp") || name.contains(".promoting")
        }

        /**
         * 判断条目修改时间是否已超过指定 TTL 有效期。
         *
         * Returns `true` if [lastModifiedMs] exceeds [maxCacheAgeMs] relative to [nowMs].
         *
         * @param lastModifiedMs 条目最后修改时间戳（毫秒）。Last modified timestamp in ms.
         * @param maxCacheAgeMs 最大缓存存活时长（毫秒）。Maximum cache TTL in ms.
         * @param nowMs 当前基准时间戳（毫秒）。Current reference timestamp in ms.
         * @return 已过期返回 `true`，否则返回 `false`。`true` if expired.
         */
        fun isExpired(
            lastModifiedMs: Long,
            maxCacheAgeMs: Long?,
            nowMs: Long = System.currentTimeMillis(),
        ): Boolean {
            if (maxCacheAgeMs == null || maxCacheAgeMs <= 0L) return false
            return nowMs - lastModifiedMs > maxCacheAgeMs
        }

        /**
         * 从文件或 `.part` 目录名中提取 40 位 SHA-1 缓存键。
         *
         * Extracts the SHA-1 cache key prefix from a file or `.part` directory [name].
         *
         * @param name 文件或目录名称。Entry basename.
         * @return 提取出的缓存键，无法识别返回 `null`。Extracted cache key or `null`.
         */
        fun extractKeyFromEntryName(name: String): String? {
            if (name.endsWith(".part")) {
                return name.removeSuffix(".part").takeIf { it.isNotEmpty() }
            }
            val dot = name.indexOf('.')
            return if (dot > 0) name.substring(0, dot) else null
        }

        /**
         * 递归计算文件或目录占用的磁盘总字节数（自动跳过 `exo_simple_cache` 子目录）。
         *
         * Recursively computes total byte size of [file] (skipping `exo_simple_cache`).
         *
         * @param file 目标文件或目录。Target file or directory.
         * @return 占用的总字节数。Total byte size.
         */
        fun computeSize(file: File): Long {
            if (!file.exists()) return 0L
            if (file.isFile) return file.length().coerceAtLeast(0L)
            var sum = 0L
            val children = file.listFiles() ?: return 0L
            for (child in children) {
                if (child.name == "exo_simple_cache") continue
                sum += computeSize(child)
            }
            return sum
        }

        /**
         * 安全地递归删除文件或目录，吞掉底层 I/O 异常。
         *
         * Safely deletes [file] recursively without throwing I/O exceptions.
         *
         * @param file 待删除的文件或目录。Target file or directory.
         * @return 删除成功返回 `true`，否则返回 `false`。`true` if deleted cleanly.
         */
        fun deleteRecursivelySafe(file: File): Boolean {
            return try {
                file.deleteRecursively()
            } catch (_: Throwable) {
                false
            }
        }
    }
}
