package com.kurban.xue_hua_navite_video_player.cache

import com.kurban.xue_hua_navite_video_player.CacheStatusData
import com.kurban.xue_hua_navite_video_player.NativeCacheState
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import kotlin.math.min

/**
 * Android 固定分片磁盘存储层（统一 Schema v2 协议）。
 *
 * 管理 `<cacheKey><ext>` 完整文件与 `<cacheKey>.part/` 分片目录（`<i>.chk` / `<i>.chk.part`），
 * 提供每键互斥锁、旧版 `.seg` 自动迁移、原子提升合并与无副作用只读状态查询。
 *
 * Android fixed-chunk on-disk storage layer (Schema v2) managing complete cached
 * files, `.part/` chunk directories, per-key mutexes, atomic promotion, and read-only status queries.
 */
internal class ChunkedDiskStore {
    private val keyLocks = ConcurrentHashMap<String, ReentrantLock>()

    /**
     * 在 [cacheKey] 专属的 [ReentrantLock] 保护下执行临界区操作 [action]。
     *
     * Executes [action] under a per-key [ReentrantLock] to serialize promotion, reset, and removal.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param action 受锁保护的回调闭包。Critical-section callback.
     * @return [action] 的执行返回值。Return value of [action].
     */
    fun <T> withKeyLock(cacheKey: String, action: () -> T): T {
        val lock = keyLocks.computeIfAbsent(cacheKey) { ReentrantLock() }
        return lock.withLock(action)
    }

    /**
     * 查找 [cacheDir] 中 [cacheKey] 对应的 100% 完整媒体文件（严格过滤临时与分片产物）。
     *
     * 只读查询，不修改文件最后修改时间（不破坏 LRU）；若超出 [maxCacheAgeMs] 且未固定则自动清理。
     *
     * Finds a complete non-empty cached media file for [cacheKey] in [cacheDir],
     * strictly ignoring `.tmp`, `.promoting`, `.part`, and `.json` files.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param maxCacheAgeMs 可选 TTL 有效期（毫秒）。Optional cache TTL in ms.
     * @param isPinned 判断该键是否被固定的回调。Callback checking pin state.
     * @return 命中的完整缓存 [File]，未命中或过期返回 `null`。Complete cached [File] or `null`.
     */
    fun findCompleteFile(
        cacheDir: File,
        cacheKey: String,
        maxCacheAgeMs: Long? = null,
        isPinned: (String) -> Boolean = { false },
    ): File? {
        if (!cacheDir.isDirectory) return null
        for (ext in HttpRangeUtils.KNOWN_MEDIA_EXTENSIONS) {
            val candidate = File(cacheDir, "$cacheKey$ext")
            if (candidate.isFile) {
                validateCompleteCandidate(
                    candidate,
                    cacheKey,
                    maxCacheAgeMs,
                    isPinned
                )?.let { return it }
            }
        }
        val prefix = "$cacheKey."
        val children = cacheDir.listFiles() ?: return null
        for (child in children) {
            if (!child.isFile) continue
            val name = child.name
            if (!name.startsWith(prefix)) continue
            if (isNonCompleteArtifact(name)) continue
            validateCompleteCandidate(child, cacheKey, maxCacheAgeMs, isPinned)?.let { return it }
        }
        return null
    }

    private fun validateCompleteCandidate(
        file: File,
        cacheKey: String,
        maxCacheAgeMs: Long?,
        isPinned: (String) -> Boolean,
    ): File? {
        if (file.length() <= 0L) return null
        if (maxCacheAgeMs != null &&
            CacheEvictionManager.isExpired(file.lastModified(), maxCacheAgeMs) &&
            !isPinned(cacheKey)
        ) {
            file.delete()
            return null
        }
        return file
    }

    /**
     * 刷新完整缓存文件的修改时间以更新 LRU 热度。
     *
     * Updates the last-modified timestamp of [file] to refresh its LRU position.
     *
     * @param file 目标完整缓存文件。Target complete cached file.
     */
    fun touchFileBestEffort(file: File) {
        try {
            file.setLastModified(System.currentTimeMillis())
        } catch (_: Throwable) {
        }
    }

    /**
     * 获取 [cacheKey] 对应的 `.part` 分片目录引用。
     *
     * Returns the `.part` directory reference for [cacheKey] under [cacheDir].
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 分片目录 [File]。Segment directory [File].
     */
    fun partDir(cacheDir: File, cacheKey: String): File = File(cacheDir, "$cacheKey.part")

    /**
     * 返回已完成分片文件路径（`<i>.chk`）。
     *
     * Returns the completed chunk file (`<i>.chk`) for [chunkIndex].
     *
     * @param partDir 分片目录。Segment directory.
     * @param chunkIndex 分片索引。Zero-based chunk index.
     * @return 已完成分片 [File]。Completed chunk [File].
     */
    fun chunkFile(partDir: File, chunkIndex: Int): File = File(partDir, "$chunkIndex.chk")

    /**
     * 返回下载中分片临时文件路径（`<i>.chk.part`）。
     *
     * Returns the in-progress chunk file (`<i>.chk.part`) for [chunkIndex].
     *
     * @param partDir 分片目录。Segment directory.
     * @param chunkIndex 分片索引。Zero-based chunk index.
     * @return 下载中分片 [File]。In-progress chunk [File].
     */
    fun chunkPartFile(partDir: File, chunkIndex: Int): File = File(partDir, "$chunkIndex.chk.part")

    /**
     * 确保 `<cacheKey>.part` 目录符合 Schema v2 规范；检测到旧版 `.seg` 或非 v2 元数据时自动清理重建。
     *
     * Ensures `<cacheKey>.part` conforms to Schema v2, cleaning and recreating any
     * legacy `.seg` or non-v2 directory automatically.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 准备就绪的 Schema v2 分片目录。Ready Schema v2 segment directory.
     */
    fun ensureV2PartDir(cacheDir: File, cacheKey: String): File {
        return withKeyLock(cacheKey) {
            val dir = partDir(cacheDir, cacheKey)
            if (dir.exists()) {
                var needsReset = false
                val metaFile = File(dir, "meta.json")
                if (metaFile.exists() && CacheEntryMeta.readFrom(dir) == null) {
                    needsReset = true
                }
                if (!needsReset) {
                    val files = dir.listFiles() ?: emptyArray()
                    if (files.any { it.name.endsWith(".seg") }) {
                        needsReset = true
                    }
                }
                if (needsReset) {
                    CacheEvictionManager.deleteRecursivelySafe(dir)
                }
            }
            if (!dir.exists()) {
                dir.mkdirs()
            }
            dir
        }
    }

    /**
     * 在每键锁保护下删除并重建 `<cacheKey>.part` 目录（用于内容校验不一致重置）。
     *
     * Deletes and recreates `<cacheKey>.part` under the per-key lock.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun resetPartDir(cacheDir: File, cacheKey: String) {
        withKeyLock(cacheKey) {
            val dir = partDir(cacheDir, cacheKey)
            if (dir.exists()) {
                CacheEvictionManager.deleteRecursivelySafe(dir)
            }
            dir.mkdirs()
        }
    }

    /**
     * 检查分片 [chunkIndex] 是否已完整落盘为 `<i>.chk` 且长度精确匹配。
     *
     * Checks whether [chunkIndex] is completely persisted as `<i>.chk` with exact length.
     *
     * @param partDir 分片目录。Segment directory.
     * @param chunkIndex 分片索引。Zero-based chunk index.
     * @param meta 条目元数据。Entry Schema v2 metadata.
     * @return 完整匹配返回 `true`，否则返回 `false`。`true` if complete and verified.
     */
    fun isChunkComplete(partDir: File, chunkIndex: Int, meta: CacheEntryMeta): Boolean {
        val expected = meta.expectedChunkLength(chunkIndex)
        if (expected <= 0L) return false
        val file = chunkFile(partDir, chunkIndex)
        return file.isFile && file.length() == expected
    }

    /**
     * 返回分片 [chunkIndex] 当前已落盘的有效字节数。
     *
     * Returns the number of valid bytes currently persisted for [chunkIndex].
     *
     * @param partDir 分片目录。Segment directory.
     * @param chunkIndex 分片索引。Zero-based chunk index.
     * @param meta 条目元数据。Entry Schema v2 metadata.
     * @return 已落盘字节数（`0..expectedLength`）。Persisted byte count.
     */
    fun existingChunkBytes(partDir: File, chunkIndex: Int, meta: CacheEntryMeta): Long {
        val expected = meta.expectedChunkLength(chunkIndex)
        if (expected <= 0L) return 0L
        val complete = chunkFile(partDir, chunkIndex)
        if (complete.isFile && complete.length() == expected) return expected
        val part = chunkPartFile(partDir, chunkIndex)
        if (part.isFile) {
            return min(part.length().coerceAtLeast(0L), expected)
        }
        return 0L
    }

    /**
     * 校验 `<i>.chk.part` 长度并原子重命名为 `<i>.chk`。
     *
     * Validates `<i>.chk.part` length against [expectedLength] and atomically renames it to `<i>.chk`.
     *
     * @param partDir 分片目录。Segment directory.
     * @param chunkIndex 分片索引。Zero-based chunk index.
     * @param expectedLength 期望精确字节长度。Exact expected byte length.
     * @return 重命名成功返回 `true`，否则返回 `false`。`true` if finalized atomically.
     */
    fun finalizeChunk(partDir: File, chunkIndex: Int, expectedLength: Long): Boolean {
        val part = chunkPartFile(partDir, chunkIndex)
        if (!part.isFile) return false
        val len = part.length()
        if (len < expectedLength) return false
        if (len > expectedLength) {
            try {
                RandomAccessFile(part, "rw").use { raf ->
                    raf.setLength(expectedLength)
                    raf.fd.sync()
                }
            } catch (_: Throwable) {
                return false
            }
        }
        val target = chunkFile(partDir, chunkIndex)
        if (target.exists()) target.delete()
        return part.renameTo(target)
    }

    /**
     * 在无活跃写入器的前提下检查全部 `0..chunkCount-1` 分片是否就绪，并原子提升为完整文件。
     *
     * Promotes all completed chunks into `<cacheDir>/<cacheKey><ext>` atomically
     * once every chunk `0..chunkCount-1` is verified and no active writers remain.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param hasActiveWriter 判断是否存在活跃写入器的回调。Active-writer check callback.
     * @return 提升成功或已为完整文件返回 `true`，否则返回 `false`。`true` if complete/promoted.
     */
    fun tryPromoteIfComplete(
        cacheDir: File,
        cacheKey: String,
        hasActiveWriter: (String) -> Boolean,
    ): Boolean {
        return withKeyLock(cacheKey) {
            if (hasActiveWriter(cacheKey)) return@withKeyLock false
            val pDir = partDir(cacheDir, cacheKey)

            if (findCompleteFile(cacheDir, cacheKey) != null) {
                if (pDir.exists()) CacheEvictionManager.deleteRecursivelySafe(pDir)
                return@withKeyLock true
            }
            if (!pDir.isDirectory) return@withKeyLock false

            val meta = CacheEntryMeta.readFrom(pDir) ?: return@withKeyLock false
            if (meta.totalLength <= 0L || meta.chunkCount <= 0) return@withKeyLock false

            for (i in 0 until meta.chunkCount) {
                if (!isChunkComplete(pDir, i, meta)) {
                    return@withKeyLock false
                }
            }

            val targetFile = File(cacheDir, "$cacheKey${meta.ext}")
            if (meta.chunkCount == 1) {
                val ok = chunkFile(pDir, 0).renameTo(targetFile)
                if (ok) {
                    CacheEvictionManager.deleteRecursivelySafe(pDir)
                }
                return@withKeyLock ok
            }

            val tmpFile = File(cacheDir, "$cacheKey${meta.ext}.promoting.tmp.${System.nanoTime()}")
            try {
                val buf = ByteArray(64 * 1024)
                FileOutputStream(tmpFile).use { fos ->
                    for (i in 0 until meta.chunkCount) {
                        FileInputStream(chunkFile(pDir, i)).use { fis ->
                            while (true) {
                                val read = fis.read(buf)
                                if (read <= 0) break
                                fos.write(buf, 0, read)
                            }
                        }
                    }
                    fos.flush()
                    fos.fd.sync()
                }
                if (tmpFile.length() != meta.totalLength) {
                    tmpFile.delete()
                    return@withKeyLock false
                }
                if (targetFile.exists()) targetFile.delete()
                val renamed = tmpFile.renameTo(targetFile)
                if (renamed) {
                    CacheEvictionManager.deleteRecursivelySafe(pDir)
                } else {
                    tmpFile.delete()
                }
                renamed
            } catch (_: Throwable) {
                tmpFile.delete()
                false
            }
        }
    }

    /**
     * 查询指定 [cacheKey] 的详细磁盘缓存状态快照（只读，不修改 LRU 时间戳）。
     *
     * Queries a read-only [CacheStatusData] snapshot for [cacheKey].
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param maxCacheAgeMs 可选 TTL 有效期（毫秒）。Optional cache TTL in ms.
     * @param isDownloading 当前是否正在下载该键。Whether actively downloading.
     * @param isPinned 检查该键是否被固定的回调。Pin-check callback.
     * @return 包含状态、已缓存字节、总字节与分片数的 [CacheStatusData]。[CacheStatusData] snapshot.
     */
    fun getCacheStatus(
        cacheDir: File,
        cacheKey: String,
        maxCacheAgeMs: Long?,
        isDownloading: Boolean,
        isPinned: (String) -> Boolean,
    ): CacheStatusData {
        val complete = findCompleteFile(cacheDir, cacheKey, maxCacheAgeMs, isPinned)
        if (complete != null) {
            val size = complete.length()
            return CacheStatusData(
                cacheKey = cacheKey,
                state = NativeCacheState.COMPLETE,
                cachedBytes = size,
                totalBytes = size,
                completedSegments = 1L,
                totalSegments = 1L,
                lastModifiedMs = complete.lastModified(),
            )
        }

        val pDir = partDir(cacheDir, cacheKey)
        val meta = if (pDir.isDirectory) CacheEntryMeta.readFrom(pDir) else null
        if (meta == null) {
            return CacheStatusData(
                cacheKey = cacheKey,
                state = if (isDownloading) NativeCacheState.DOWNLOADING else NativeCacheState.NOT_CACHED,
                cachedBytes = 0L,
                totalBytes = null,
                completedSegments = 0L,
                totalSegments = null,
                lastModifiedMs = null,
            )
        }

        var cachedBytes = 0L
        var completedSegments = 0L
        for (i in 0 until meta.chunkCount) {
            if (isChunkComplete(pDir, i, meta)) {
                completedSegments++
                cachedBytes += meta.expectedChunkLength(i)
            } else {
                cachedBytes += existingChunkBytes(pDir, i, meta)
            }
        }

        val state = when {
            isDownloading -> NativeCacheState.DOWNLOADING
            cachedBytes > 0L -> NativeCacheState.PARTIAL
            else -> NativeCacheState.NOT_CACHED
        }
        return CacheStatusData(
            cacheKey = cacheKey,
            state = state,
            cachedBytes = cachedBytes,
            totalBytes = meta.totalLength.takeIf { it > 0L },
            completedSegments = completedSegments,
            totalSegments = meta.chunkCount.takeIf { it > 0 }?.toLong(),
            lastModifiedMs = pDir.lastModified().takeIf { it > 0L },
        )
    }

    /**
     * 在每键锁保护下删除 [cacheKey] 对应的全部完整文件、分片目录及临时产物。
     *
     * Removes all complete files, `.part` directories, and temporary artifacts for [cacheKey].
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun removeCacheByKey(cacheDir: File, cacheKey: String) {
        if (!cacheDir.isDirectory) return
        withKeyLock(cacheKey) {
            val children = cacheDir.listFiles() ?: return@withKeyLock
            for (child in children) {
                val name = child.name
                if (name == "$cacheKey.part" || name.startsWith("$cacheKey.")) {
                    CacheEvictionManager.deleteRecursivelySafe(child)
                }
            }
        }
    }

    /**
     * 伴生对象：定义非完整文件后缀过滤规则。
     *
     * Companion object providing non-complete artifact filtering helpers.
     */
    companion object {
        /**
         * 判断文件名是否包含非完整缓存标识（`.tmp`、`.promoting`、`.part`、`.json`）。
         *
         * Returns `true` if [name] contains `.tmp`, `.promoting`, `.part`, or `.json`.
         *
         * @param name 文件名。File basename.
         * @return 属于非完整缓存文件返回 `true`，否则返回 `false`。`true` if non-complete artifact.
         */
        fun isNonCompleteArtifact(name: String): Boolean {
            return name.contains(".tmp") ||
                    name.contains(".promoting") ||
                    name.contains(".part") ||
                    name.contains(".json")
        }
    }
}
