package com.kurban.xue_hua_navite_video_player.cache

import com.kurban.xue_hua_navite_video_player.CacheProgressData
import com.kurban.xue_hua_navite_video_player.NativeCacheState
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import java.net.HttpURLConnection
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.CountDownLatch
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.withLock
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference
import kotlin.math.max
import kotlin.math.min

/**
 * Android 原生多线程分片下载调度器（驱动渐进式视频在线播放预取与后台预缓存队列）。
 *
 * 核心能力：
 * - 基于线程池并发下载固定分片（默认 3 线程），支持分片内断点续传与实时尾部可读唤醒；
 * - 在线播放游标优先调度 + 前瞻并发预取 + Seek 抢占取消过期预取；
 * - 全局 `maxConcurrentPrecacheTasks` 预加载并发队列 + 节流 `CacheProgressData` 进度推送；
 * - 瞬时错误指数退避重试与 `ETag` / `Last-Modified` / `Content-Length` 内容一致性自动重建。
 *
 * Android native multi-threaded segmented download scheduler driving progressive
 * playback prefetch and background precache queues with cursor priority, seek
 * preemption, live tail-read wakeups, integrity validation, and throttled progress reporting.
 *
 * @property store Schema v2 固定分片磁盘存储层。Schema v2 disk store.
 * @property eviction LRU/TTL 缓存淘汰管理器。LRU/TTL eviction manager.
 * @property configProvider 返回当前生效 [CacheConfig] 的回调。Config provider callback.
 * @property onProgress 可选实时预加载进度回调。Optional real-time progress callback.
 */
/**
 * 上游媒体内容校验（`ETag` / `Last-Modified` / `Content-Length`）冲突异常。
 *
 * Exception thrown when upstream content validators change mid-download.
 */
internal class ContentIntegrityMismatchException(message: String) : IOException(message)

internal class SegmentedDownloadScheduler(
    private val store: ChunkedDiskStore,
    private val eviction: CacheEvictionManager,
    private val configProvider: () -> CacheConfig,
    @Volatile var onProgress: ((CacheProgressData) -> Unit)? = null,
) {

    /**
     * 单个分片的活跃下载任务句柄（支持多读取器等待实时写入唤醒与取消）。
     *
     * Active chunk download task supporting live-tail wakeup notifications and cancellation.
     */
    internal class ActiveChunkTask(
        val cacheKey: String,
        val chunkIndex: Int,
        val expectedLength: Long,
        val isPrefetch: Boolean,
        val isPrecacheOwned: Boolean = false,
    ) {
        private val waitLock = ReentrantLock()
        private val updatedCondition = waitLock.newCondition()
        @Volatile
        var writtenBytes: Long = 0L
        @Volatile
        var isDone: Boolean = false
        @Volatile
        var isCancelled: Boolean = false
        @Volatile
        var isFailed: Boolean = false
        @Volatile
        var error: Throwable? = null
        @Volatile
        var connection: HttpURLConnection? = null
        @Volatile
        var future: Future<*>? = null

        /** 唤醒所有等待当前分片新写入字节的读取线程。Wakes all readers waiting on newly flushed bytes. */
        fun notifyWaiters() {
            waitLock.withLock {
                updatedCondition.signalAll()
            }
        }

        /** 挂起等待分片状态或写入字节更新。Blocks until bytes advance or the task completes. */
        fun waitForUpdate(timeoutMs: Long = 2_000L) {
            waitLock.withLock {
                if (!isDone) {
                    try {
                        updatedCondition.await(timeoutMs, TimeUnit.MILLISECONDS)
                    } catch (_: InterruptedException) {
                        Thread.currentThread().interrupt()
                    }
                }
            }
        }

        /** 取消下载并强制断开底层 HTTP 连接。Cancels the chunk download and disconnects HTTP. */
        fun cancel() {
            isCancelled = true
            try {
                connection?.disconnect()
            } catch (_: Throwable) {
            }
            connection = null
            future?.cancel(true)
            isDone = true
            notifyWaiters()
        }
    }

    private class PrecacheJob(
        val url: String,
        val cacheKey: String,
        val cacheDir: File,
        val headers: Map<String, String>?,
        @Volatile var preloadBytes: Long?,
        @Volatile var maxSingleFileBytesOverride: Long?,
        @Volatile var maxCacheBytesOverride: Long?,
        initialOnDone: () -> Unit,
    ) {
        val cancelled = AtomicBoolean(false)
        val activeWorkers = AtomicInteger(0)
        val singleConnections: ConcurrentHashMap.KeySetView<HttpURLConnection, Boolean?> = ConcurrentHashMap.newKeySet()
        private val callbackLock = Any()
        private val completionCallbacks = mutableListOf(initialOnDone)
        private var callbacksCompleted = false

        fun addCompletionCallback(cb: () -> Unit): Boolean {
            synchronized(callbackLock) {
                if (callbacksCompleted) return false
                completionCallbacks.add(cb)
                return true
            }
        }

        fun completeCallbacks() {
            val listeners: List<() -> Unit>
            synchronized(callbackLock) {
                if (callbacksCompleted) return
                callbacksCompleted = true
                listeners = completionCallbacks.toList()
                completionCallbacks.clear()
            }
            for (cb in listeners) {
                try {
                    cb()
                } catch (_: Throwable) {
                }
            }
        }

        fun cancel() {
            cancelled.set(true)
            for (conn in singleConnections) {
                try {
                    conn.disconnect()
                } catch (_: Throwable) {
                }
            }
            singleConnections.clear()
        }
    }

    private val workerPool: ExecutorService = Executors.newCachedThreadPool { r ->
        Thread(r, "xh-video-cache-worker").apply { isDaemon = true }
    }
    private val activeChunks = ConcurrentHashMap<String, ConcurrentHashMap<Int, ActiveChunkTask>>()
    private val playbackWindows = ConcurrentHashMap<String, Pair<Int, Int>>()
    private val activePrecaches = ConcurrentHashMap<String, PrecacheJob>()
    private val pendingPrecaches = ArrayDeque<PrecacheJob>()
    private val queueLock = Any()

    /**
     * 检查指定 [cacheKey] 当前是否存在活跃的分片写入或预加载任务。
     *
     * Returns `true` if [cacheKey] currently has any active chunk or precache writer.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 存在活跃写入返回 `true`，否则返回 `false`。`true` if active writer exists.
     */
    fun hasActiveWriter(cacheKey: String): Boolean {
        val map = activeChunks[cacheKey]
        return !map.isNullOrEmpty() || activePrecaches.containsKey(cacheKey)
    }

    /**
     * 仅检查指定 [cacheKey] 是否存在活跃分片写入任务（不含外层预加载协调器）。
     *
     * Returns `true` if any chunk worker is currently writing for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @return 存在活跃分片写入返回 `true`。`true` if chunk writer is active.
     */
    fun hasActiveChunkWriter(cacheKey: String): Boolean {
        val map = activeChunks[cacheKey]
        return !map.isNullOrEmpty()
    }

    /**
     * 通过 `GET Range: bytes=0-0` 探测上游媒体元数据，并在内容一致性冲突时自动重置 `.part` 目录。
     *
     * Probes upstream metadata via `GET Range: bytes=0-0` and automatically resets `.part/`
     * if `ETag`, `Last-Modified`, or `totalLength` changed.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param url 远程媒体 URL。Remote media URL.
     * @param headers 可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
     * @param maxSingleFileBytesOverride 可选单文件上限覆盖值。Optional single-file cap override.
     * @return 解析成功的 [CacheEntryMeta]，探测失败返回已有缓存元数据或 `null`。Resolved metadata or `null`.
     */
    fun probeMetadata(
        cacheDir: File,
        cacheKey: String,
        url: String,
        headers: Map<String, String>? = null,
        maxSingleFileBytesOverride: Long? = null,
    ): CacheEntryMeta? {
        val config = configProvider()
        val effectiveSingleCap = maxSingleFileBytesOverride ?: config.maxSingleFileBytes
        val partDir = store.ensureV2PartDir(cacheDir, cacheKey)
        val existing = CacheEntryMeta.readFrom(partDir)
        val mergedHeaders = HttpRangeUtils.mergeHeaders(config.defaultHeaders, headers)

        var conn: HttpURLConnection? = null
        return try {
            conn = HttpRangeUtils.openConnectionFollowingRedirects(
                url = url,
                headers = mergedHeaders,
                rangeHeader = "bytes=0-0",
                connectTimeoutMs = config.connectTimeoutMs,
                readTimeoutMs = config.readTimeoutMs,
            )
            val code = conn.responseCode
            if (code != HttpURLConnection.HTTP_PARTIAL && code != HttpURLConnection.HTTP_OK) {
                return existing
            }

            val parsedCr = HttpRangeUtils.parseContentRange(conn.getHeaderField("Content-Range"))
            var totalLength = parsedCr?.totalLength ?: -1L
            if (totalLength <= 0L && code == HttpURLConnection.HTTP_OK) {
                val cl = conn.contentLengthLong
                if (cl > 0L) totalLength = cl
            }
            val acceptRanges = (conn.getHeaderField("Accept-Ranges") ?: "").lowercase()
            val supportsRange =
                code == HttpURLConnection.HTTP_PARTIAL || acceptRanges.contains("bytes")
            val rawCt = conn.contentType
            val contentType = if (!rawCt.isNullOrBlank()) {
                rawCt.substringBefore(';').trim()
            } else {
                existing?.contentType ?: "video/mp4"
            }
            val ext = HttpRangeUtils.inferExtension(url, contentType)
            val etag = conn.getHeaderField("ETag")
            val lastModified = conn.getHeaderField("Last-Modified")

            if (code == HttpURLConnection.HTTP_PARTIAL) {
                try {
                    conn.inputStream.use { it.read() }
                } catch (_: Throwable) {
                }
            }

            val now = System.currentTimeMillis()
            val chunkSize = existing?.chunkSize ?: config.segmentSizeBytes

            if (existing != null &&
                config.validateContentIntegrity &&
                existing.conflictsWith(
                    newEtag = etag,
                    newLastModified = lastModified,
                    newTotalLength = totalLength.takeIf { it > 0L },
                )
            ) {
                cancelChunkWorkers(cacheKey)
                store.resetPartDir(cacheDir, cacheKey)
                val fresh = CacheEntryMeta(
                    url = url,
                    totalLength = totalLength,
                    chunkSize = config.segmentSizeBytes,
                    chunkCount = CacheEntryMeta.computeChunkCount(
                        totalLength,
                        config.segmentSizeBytes
                    ),
                    contentType = contentType,
                    ext = ext,
                    etag = etag,
                    lastModified = lastModified,
                    supportsRange = supportsRange,
                    createdAtMs = now,
                    updatedAtMs = now,
                )
                if (totalLength in 1L..effectiveSingleCap) {
                    CacheEntryMeta.writeTo(partDir, fresh)
                }
                return fresh
            }

            val meta = CacheEntryMeta(
                url = url,
                totalLength = totalLength,
                chunkSize = chunkSize,
                chunkCount = CacheEntryMeta.computeChunkCount(totalLength, chunkSize),
                contentType = contentType,
                ext = ext,
                etag = etag ?: existing?.etag,
                lastModified = lastModified ?: existing?.lastModified,
                supportsRange = supportsRange,
                createdAtMs = existing?.createdAtMs ?: now,
                updatedAtMs = now,
            )
            if (totalLength in 1L..effectiveSingleCap) {
                CacheEntryMeta.writeTo(partDir, meta)
            }
            meta
        } catch (_: Throwable) {
            existing
        } finally {
            try {
                conn?.disconnect()
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * 为在线播放游标 [cursorByte] 调度当前分片（最高优先级）及前瞻并发预取窗口，并支持 Seek 抢占。
     *
     * Schedules the active playback chunk at [cursorByte] with urgent priority plus
     * lookahead chunks up to `concurrentDownloadThreads`, cancelling stale prefetches on seek.
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param url 远程媒体 URL。Remote media URL.
     * @param headers 可选单源 HTTP 请求头。Optional per-source HTTP headers.
     * @param meta 条目元数据。Entry Schema v2 metadata.
     * @param cursorByte 当前播放读取字节游标。Current playback read cursor in bytes.
     */
    fun schedulePlaybackWindow(
        cacheDir: File,
        cacheKey: String,
        url: String,
        headers: Map<String, String>?,
        meta: CacheEntryMeta,
        cursorByte: Long,
    ) {
        if (meta.totalLength <= 0L || meta.chunkCount <= 0) return
        val config = configProvider()
        val cursorChunk = (cursorByte / meta.chunkSize).toInt().coerceIn(0, meta.chunkCount - 1)
        val useSegmented = HttpRangeUtils.shouldUseSegmentedDownload(
            config = config,
            totalLength = meta.totalLength,
            supportsRange = meta.supportsRange,
        )
        val maxThreads = if (useSegmented) config.concurrentDownloadThreads else 1
        val lookahead = if (useSegmented) config.prefetchAheadSegments else 0
        val windowEnd = min(meta.chunkCount - 1, cursorChunk + lookahead)

        val prevWindow = playbackWindows[cacheKey]
        val isTailMoovProbe = cursorChunk == meta.chunkCount - 1 && meta.chunkCount > 2
        if (prevWindow != null && !isTailMoovProbe) {
            if (cursorChunk < prevWindow.first || cursorChunk > prevWindow.second) {
                val map = activeChunks[cacheKey]
                if (map != null) {
                    for ((idx, task) in map.entries.toList()) {
                        if (task.isPrefetch && !task.isPrecacheOwned && (idx !in cursorChunk..windowEnd)) {
                            task.cancel()
                            map.remove(idx, task)
                        }
                    }
                }
            }
        }
        if (!isTailMoovProbe) {
            playbackWindows[cacheKey] = Pair(cursorChunk, windowEnd)
        }

        val partDir = store.partDir(cacheDir, cacheKey)
        if (!store.isChunkComplete(partDir, cursorChunk, meta)) {
            ensureChunkScheduled(
                cacheDir,
                cacheKey,
                url,
                headers,
                meta,
                cursorChunk,
                isPrefetch = false
            )
        }

        for (idx in (cursorChunk + 1)..windowEnd) {
            if (store.isChunkComplete(partDir, idx, meta)) continue
            val activeCount = activeChunks[cacheKey]?.size ?: 0
            if (activeCount >= maxThreads) break
            ensureChunkScheduled(cacheDir, cacheKey, url, headers, meta, idx, isPrefetch = true)
        }
    }

    /**
     * 阻塞等待分片 [chunkIndex] 中出现超过 [localOffset] 的可读字节（支持下载中实时尾部读取）。
     *
     * Blocks until chunk [chunkIndex] has readable bytes past [localOffset] (from
     * completed `<i>.chk` or live tail of `<i>.chk.part`).
     *
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param url 远程媒体 URL。Remote media URL.
     * @param headers 可选单源 HTTP 请求头。Optional per-source HTTP headers.
     * @param meta 条目元数据。Entry Schema v2 metadata.
     * @param chunkIndex 目标分片索引。Target chunk index.
     * @param localOffset 分片内待读取起始偏移。Local byte offset inside the chunk.
     * @return `(file, availableBytes)` 对；失败或被取消返回 `null`。`(file, availableBytes)` or `null`.
     */
    fun waitForChunkData(
        cacheDir: File,
        cacheKey: String,
        url: String,
        headers: Map<String, String>?,
        meta: CacheEntryMeta,
        chunkIndex: Int,
        localOffset: Long,
    ): Pair<File, Long>? {
        val partDir = store.partDir(cacheDir, cacheKey)
        val expectedLen = meta.expectedChunkLength(chunkIndex)
        if (expectedLen <= 0L || localOffset >= expectedLen) return null

        while (!Thread.currentThread().isInterrupted) {
            val complete = store.chunkFile(partDir, chunkIndex)
            if (complete.isFile && complete.length() == expectedLen) {
                return Pair(complete, expectedLen)
            }
            val part = store.chunkPartFile(partDir, chunkIndex)
            if (part.isFile) {
                val len = min(part.length(), expectedLen)
                if (len > localOffset) {
                    return Pair(part, len)
                }
            }

            val task = activeChunks[cacheKey]?.get(chunkIndex)
                ?: ensureChunkScheduled(
                    cacheDir,
                    cacheKey,
                    url,
                    headers,
                    meta,
                    chunkIndex,
                    isPrefetch = false
                )
                ?: run {
                    if (complete.isFile && complete.length() > localOffset) {
                        return Pair(complete, complete.length())
                    }
                    return null
                }

            if (task.isDone) {
                (task.error as? ContentIntegrityMismatchException)?.let { throw it }
                if (complete.isFile && complete.length() > localOffset) {
                    return Pair(complete, complete.length())
                }
                if (part.isFile && part.length() > localOffset) {
                    return Pair(part, min(part.length(), expectedLen))
                }
                return null
            }

            task.waitForUpdate()
            (task.error as? ContentIntegrityMismatchException)?.let { throw it }
            if (task.isDone && (task.isFailed || task.isCancelled)) {
                if (complete.isFile && complete.length() > localOffset) {
                    return Pair(complete, complete.length())
                }
                if (part.isFile && part.length() > localOffset) {
                    return Pair(part, min(part.length(), expectedLen))
                }
                return null
            }
        }
        return null
    }

    private fun ensureChunkScheduled(
        cacheDir: File,
        cacheKey: String,
        url: String,
        headers: Map<String, String>?,
        meta: CacheEntryMeta,
        chunkIndex: Int,
        isPrefetch: Boolean,
    ): ActiveChunkTask? {
        val expectedLen = meta.expectedChunkLength(chunkIndex)
        if (expectedLen <= 0L) return null
        val keyMap = activeChunks.computeIfAbsent(cacheKey) { ConcurrentHashMap() }
        keyMap[chunkIndex]?.let { return it }

        val task = ActiveChunkTask(cacheKey, chunkIndex, expectedLen, isPrefetch)
        val existing = keyMap.putIfAbsent(chunkIndex, task)
        if (existing != null) return existing

        task.future = workerPool.submit {
            try {
                runChunkWorker(task, cacheDir, url, headers, meta, null, null)
            } finally {
                keyMap.remove(chunkIndex, task)
                if (keyMap.isEmpty()) {
                    activeChunks.remove(cacheKey, keyMap)
                }
                if (task.error is ContentIntegrityMismatchException) {
                    playbackWindows.remove(cacheKey)
                    activeChunks.remove(cacheKey)?.values?.forEach { it.cancel() }
                    store.resetPartDir(cacheDir, cacheKey)
                    task.isDone = true
                    task.notifyWaiters()
                } else {
                    task.isDone = true
                    task.notifyWaiters()
                }
                if (task.error !is ContentIntegrityMismatchException && !task.isCancelled && !task.isFailed) {
                    val window = playbackWindows[cacheKey]
                    if (window != null) {
                        val cfg = configProvider()
                        val useSeg = HttpRangeUtils.shouldUseSegmentedDownload(
                            config = cfg,
                            totalLength = meta.totalLength,
                            supportsRange = meta.supportsRange,
                        )
                        val maxThreads = if (useSeg) cfg.concurrentDownloadThreads else 1
                        val pDir = store.partDir(cacheDir, cacheKey)
                        for (idx in window.first..window.second) {
                            if (store.isChunkComplete(pDir, idx, meta)) continue
                            if (activeChunks[cacheKey]?.containsKey(idx) == true) continue
                            val activeCount = activeChunks[cacheKey]?.size ?: 0
                            if (activeCount >= maxThreads) break
                            ensureChunkScheduled(
                                cacheDir,
                                cacheKey,
                                url,
                                headers,
                                meta,
                                idx,
                                isPrefetch = true
                            )
                        }
                    }
                    if (!hasActiveWriter(cacheKey)) {
                        if (store.tryPromoteIfComplete(cacheDir, cacheKey, ::hasActiveWriter)) {
                            eviction.evictIfNeeded(cacheDir, configProvider(), ::hasActiveWriter)
                        }
                    }
                }
            }
        }
        return task
    }

    private fun runChunkWorker(
        task: ActiveChunkTask,
        cacheDir: File,
        url: String,
        headers: Map<String, String>?,
        meta: CacheEntryMeta,
        maxBytesToWrite: Long?,
        onBytesWritten: ((Int) -> Unit)?,
    ): Boolean {
        val config = configProvider()
        val partDir = store.partDir(cacheDir, task.cacheKey)
        if (!partDir.exists()) partDir.mkdirs()

        if (store.isChunkComplete(partDir, task.chunkIndex, meta)) {
            task.writtenBytes = task.expectedLength
            return true
        }

        val chunkStart = meta.chunkStartOffset(task.chunkIndex)
        val effectiveTargetLen = if (maxBytesToWrite != null) {
            min(task.expectedLength, maxBytesToWrite)
        } else {
            task.expectedLength
        }
        val mergedHeaders = HttpRangeUtils.mergeHeaders(config.defaultHeaders, headers)
        var attempt = 0

        while (!task.isCancelled && !Thread.currentThread().isInterrupted) {
            val partFile = store.chunkPartFile(partDir, task.chunkIndex)
            val resumeOffset = if (partFile.isFile) partFile.length().coerceAtLeast(0L) else 0L
            if (resumeOffset >= effectiveTargetLen) {
                task.writtenBytes = resumeOffset
                return effectiveTargetLen != task.expectedLength || store.finalizeChunk(partDir, task.chunkIndex, task.expectedLength)
            }

            val rangeStart = chunkStart + resumeOffset
            val rangeEndInclusive = chunkStart + effectiveTargetLen - 1L
            var conn: HttpURLConnection? = null
            var advancedThisAttempt = 0L

            try {
                conn = HttpRangeUtils.openConnectionFollowingRedirects(
                    url = url,
                    headers = mergedHeaders,
                    rangeHeader = "bytes=$rangeStart-$rangeEndInclusive",
                    connectTimeoutMs = config.connectTimeoutMs,
                    readTimeoutMs = config.readTimeoutMs,
                )
                task.connection = conn
                if (task.isCancelled) return false

                val code = conn.responseCode
                if (code != HttpURLConnection.HTTP_PARTIAL && code != HttpURLConnection.HTTP_OK) {
                    if (HttpRangeUtils.isRetryableStatusCode(code) && attempt < config.maxRetryCount) {
                        attempt++
                        sleepBackoff(config.retryBaseDelayMs, attempt)
                        continue
                    }
                    task.isFailed = true
                    task.error = IOException("HTTP $code for chunk ${task.chunkIndex}")
                    return false
                }

                if (config.validateContentIntegrity) {
                    val respEtag = conn.getHeaderField("ETag")
                    val respLm = conn.getHeaderField("Last-Modified")
                    val parsedCr =
                        HttpRangeUtils.parseContentRange(conn.getHeaderField("Content-Range"))
                    val respTotal = parsedCr?.totalLength?.takeIf { it > 0L }
                        ?: if (code == HttpURLConnection.HTTP_OK && conn.contentLengthLong > 0L) {
                            conn.contentLengthLong
                        } else {
                            null
                        }
                    if (meta.conflictsWith(respEtag, respLm, respTotal)) {
                        throw ContentIntegrityMismatchException("Upstream ETag/Last-Modified/length changed")
                    }
                }

                var skipLeading = 0L
                if (code == HttpURLConnection.HTTP_PARTIAL) {
                    val parsedCr =
                        HttpRangeUtils.parseContentRange(conn.getHeaderField("Content-Range"))
                    if (parsedCr != null && parsedCr.start != rangeStart) {
                        if (parsedCr.start < rangeStart) {
                            skipLeading = rangeStart - parsedCr.start
                        } else {
                            task.isFailed = true
                            task.error =
                                IOException("Content-Range start mismatch: ${parsedCr.start} != $rangeStart")
                            return false
                        }
                    }
                } else {
                    skipLeading = rangeStart
                }

                var written = resumeOffset
                var sinceFlush = 0L
                val buf = ByteArray(32 * 1024)
                RandomAccessFile(partFile, "rw").use { raf ->
                    raf.seek(resumeOffset)
                    conn.inputStream.use { input ->
                        while (!task.isCancelled && written < effectiveTargetLen) {
                            val read = input.read(buf)
                            if (read <= 0) break
                            var off = 0
                            var count = read
                            if (skipLeading > 0L) {
                                if (count.toLong() <= skipLeading) {
                                    skipLeading -= count.toLong()
                                    continue
                                }
                                off = skipLeading.toInt()
                                count -= off
                                skipLeading = 0L
                            }
                            val remaining = effectiveTargetLen - written
                            if (remaining <= 0L) break
                            val toWrite = min(count.toLong(), remaining).toInt()
                            if (toWrite <= 0) continue

                            raf.write(buf, off, toWrite)
                            written += toWrite.toLong()
                            advancedThisAttempt += toWrite.toLong()
                            sinceFlush += toWrite.toLong()
                            task.writtenBytes = written
                            onBytesWritten?.invoke(toWrite)

                            if (sinceFlush >= 64 * 1024 || written >= effectiveTargetLen) {
                                sinceFlush = 0L
                                task.notifyWaiters()
                            }
                        }
                    }
                    raf.fd.sync()
                }
                task.notifyWaiters()

                if (task.isCancelled) return false
                if (written >= effectiveTargetLen) {
                    return effectiveTargetLen != task.expectedLength || store.finalizeChunk(partDir, task.chunkIndex, task.expectedLength)
                }
                if (advancedThisAttempt > 0L) continue
                if (attempt < config.maxRetryCount) {
                    attempt++
                    sleepBackoff(config.retryBaseDelayMs, attempt)
                    continue
                }
                task.isFailed = true
                task.error = IOException("Upstream closed early with 0 bytes")
                return false
            } catch (e: ContentIntegrityMismatchException) {
                task.isFailed = true
                task.error = e
                return false
            } catch (t: Throwable) {
                if (task.isCancelled) return false
                if (HttpRangeUtils.isRetryableError(t) && attempt < config.maxRetryCount) {
                    attempt++
                    sleepBackoff(config.retryBaseDelayMs, attempt)
                    continue
                }
                task.isFailed = true
                task.error = t
                return false
            } finally {
                if (task.connection === conn) {
                    task.connection = null
                }
                try {
                    conn?.disconnect()
                } catch (_: Throwable) {
                }
            }
        }
        return false
    }

    /**
     * 将后台预加载任务加入并发队列（受 `maxConcurrentPrecacheTasks` 管控并推送进度）。
     *
     * Enqueues a background precache job honoring `maxConcurrentPrecacheTasks` and emitting progress.
     *
     * @param url 目标网络媒体 URL。Target network media URL.
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     * @param cacheDir 缓存根目录。Cache root directory.
     * @param headers 可选自定义 HTTP 请求头。Optional custom HTTP headers.
     * @param preloadBytes 可选预加载字节数上限。Optional byte limit.
     * @param maxSingleFileBytesOverride 可选单文件上限覆盖值。Optional single-file limit override.
     * @param maxCacheBytesOverride 可选总容量上限覆盖值。Optional total cache limit override.
     * @param onDone 任务结束/取消回调。Completion callback.
     */
    fun enqueuePrecache(
        url: String,
        cacheKey: String,
        cacheDir: File,
        headers: Map<String, String>?,
        preloadBytes: Long?,
        maxSingleFileBytesOverride: Long? = null,
        maxCacheBytesOverride: Long? = null,
        onDone: () -> Unit,
    ) {
        val config = configProvider()
        val complete = store.findCompleteFile(
            cacheDir = cacheDir,
            cacheKey = cacheKey,
            maxCacheAgeMs = config.maxCacheAgeMs,
            isPinned = eviction.pinRegistry::isPinned,
        )
        if (complete != null) {
            val len = complete.length()
            emitProgress(
                CacheProgressData(
                    url = url,
                    cacheKey = cacheKey,
                    state = NativeCacheState.COMPLETE,
                    cachedBytes = len,
                    totalBytes = len,
                    completedSegments = 1L,
                    totalSegments = 1L,
                    activeThreads = 0L,
                    bytesPerSecond = 0.0,
                )
            )
            onDone()
            return
        }

        val normalizedPreload = if (preloadBytes != null && preloadBytes > 0L) preloadBytes else null
        synchronized(queueLock) {
            val activeExisting = activePrecaches[cacheKey]
            if (activeExisting != null &&
                !activeExisting.cancelled.get() &&
                preloadCoversRequest(activeExisting.preloadBytes, normalizedPreload)
            ) {
                if (activeExisting.addCompletionCallback(onDone)) {
                    return
                }
            }

            val pendingExisting = pendingPrecaches.firstOrNull {
                it.cacheKey == cacheKey && !it.cancelled.get()
            }
            if (pendingExisting != null) {
                if (!preloadCoversRequest(pendingExisting.preloadBytes, normalizedPreload)) {
                    pendingExisting.preloadBytes =
                        mergePreloadBytes(pendingExisting.preloadBytes, normalizedPreload)
                }
                if (maxSingleFileBytesOverride != null) {
                    pendingExisting.maxSingleFileBytesOverride = maxSingleFileBytesOverride
                }
                if (maxCacheBytesOverride != null) {
                    pendingExisting.maxCacheBytesOverride = maxCacheBytesOverride
                }
                if (pendingExisting.addCompletionCallback(onDone)) {
                    return
                }
            }

            val job = PrecacheJob(
                url = url,
                cacheKey = cacheKey,
                cacheDir = cacheDir,
                headers = headers,
                preloadBytes = normalizedPreload,
                maxSingleFileBytesOverride = maxSingleFileBytesOverride,
                maxCacheBytesOverride = maxCacheBytesOverride,
                initialOnDone = onDone,
            )
            pendingPrecaches.addLast(job)
        }
        pumpPrecacheQueue()
    }

    private fun preloadCoversRequest(existingPreload: Long?, requestedPreload: Long?): Boolean {
        val existingCap = if (existingPreload != null && existingPreload > 0L) existingPreload else null
        val requestedCap = if (requestedPreload != null && requestedPreload > 0L) requestedPreload else null
        if (existingCap == null) return true
        if (requestedCap == null) return false
        return existingCap >= requestedCap
    }

    private fun mergePreloadBytes(a: Long?, b: Long?): Long? {
        val capA = if (a != null && a > 0L) a else null
        val capB = if (b != null && b > 0L) b else null
        if (capA == null || capB == null) return null
        return maxOf(capA, capB)
    }

    private fun pumpPrecacheQueue() {
        val maxConcurrent = configProvider().maxConcurrentPrecacheTasks
        val cancelledJobs = mutableListOf<PrecacheJob>()
        val jobsToStart = mutableListOf<PrecacheJob>()
        synchronized(queueLock) {
            val cancelIter = pendingPrecaches.iterator()
            while (cancelIter.hasNext()) {
                val item = cancelIter.next()
                if (item.cancelled.get()) {
                    cancelIter.remove()
                    cancelledJobs.add(item)
                }
            }
            while (activePrecaches.size < maxConcurrent && pendingPrecaches.isNotEmpty()) {
                var chosen: PrecacheJob? = null
                val iter = pendingPrecaches.iterator()
                while (iter.hasNext()) {
                    val candidate = iter.next()
                    if (!activePrecaches.containsKey(candidate.cacheKey)) {
                        chosen = candidate
                        iter.remove()
                        break
                    }
                }
                if (chosen == null) break
                activePrecaches[chosen.cacheKey] = chosen
                jobsToStart.add(chosen)
            }
        }
        for (cancelled in cancelledJobs) {
            cancelled.completeCallbacks()
        }
        for (job in jobsToStart) {
            workerPool.execute {
                try {
                    executePrecacheJob(job)
                } finally {
                    synchronized(queueLock) {
                        activePrecaches.remove(job.cacheKey, job)
                    }
                    job.completeCallbacks()
                    pumpPrecacheQueue()
                }
            }
        }
    }

    private fun executePrecacheJob(job: PrecacheJob) {
        val baseConfig = configProvider()
        val effectiveSingleCap = job.maxSingleFileBytesOverride?.takeIf { it > 0L }
            ?: baseConfig.maxSingleFileBytes
        val effectiveMaxCache = job.maxCacheBytesOverride?.takeIf { it > 0L }
            ?: baseConfig.maxCacheBytes
        val effectiveConfig = baseConfig.copy(
            maxSingleFileBytes = effectiveSingleCap,
            maxCacheBytes = effectiveMaxCache,
        )

        var integrityRetries = 0
        while (!job.cancelled.get() && integrityRetries <= 1) {
            val meta = probeMetadata(
                cacheDir = job.cacheDir,
                cacheKey = job.cacheKey,
                url = job.url,
                headers = job.headers,
                maxSingleFileBytesOverride = effectiveSingleCap,
            )
            if (job.cancelled.get()) return
            if (meta == null) {
                emitProgress(
                    CacheProgressData(
                        url = job.url,
                        cacheKey = job.cacheKey,
                        state = NativeCacheState.NOT_CACHED,
                        cachedBytes = 0L,
                        totalBytes = null,
                        completedSegments = 0L,
                        totalSegments = null,
                        activeThreads = 0L,
                        bytesPerSecond = 0.0,
                        errorMessage = "Failed to probe upstream metadata",
                    )
                )
                return
            }

            if (meta.totalLength > effectiveSingleCap) return
            if (meta.totalLength <= 0L) {
                executeSingleConnectionPrecache(job, meta, effectiveConfig)
                return
            }

            val preloadLimit = job.preloadBytes
            val effectiveEnd = if (preloadLimit != null && preloadLimit > 0L) {
                min(preloadLimit, meta.totalLength)
            } else {
                meta.totalLength
            }
            val partDir = store.ensureV2PartDir(job.cacheDir, job.cacheKey)
            val targetChunkCount = CacheEntryMeta.computeChunkCount(effectiveEnd, meta.chunkSize)
            val useSegmented = HttpRangeUtils.shouldUseSegmentedDownload(
                config = effectiveConfig,
                totalLength = meta.totalLength,
                supportsRange = meta.supportsRange,
                effectiveSpanBytes = effectiveEnd,
            ) && targetChunkCount > 1

            if (!useSegmented && !meta.supportsRange) {
                executeSingleConnectionPrecache(job, meta, effectiveConfig)
                return
            }

            val maxThreads = if (useSegmented) effectiveConfig.concurrentDownloadThreads else 1
            val missingChunks = ArrayList<Int>()
            val cachedBytes = AtomicLong(0L)
            val completedSegments = AtomicInteger(0)

            for (i in 0 until targetChunkCount) {
                val expected = meta.expectedChunkLength(i)
                val limit =
                    if (i == targetChunkCount - 1 && effectiveEnd < meta.chunkEndExclusive(i)) {
                        effectiveEnd - meta.chunkStartOffset(i)
                    } else {
                        expected
                    }
                if (store.isChunkComplete(partDir, i, meta)) {
                    completedSegments.incrementAndGet()
                    cachedBytes.addAndGet(expected)
                } else {
                    val existing = store.existingChunkBytes(partDir, i, meta)
                    cachedBytes.addAndGet(min(existing, limit))
                    if (existing < limit) {
                        missingChunks.add(i)
                    }
                }
            }

            val startedAtMs = System.currentTimeMillis()
            val downloadedSinceStart = AtomicLong(0L)
            val lastEmitMs = AtomicLong(0L)

            fun maybeEmit(
                state: NativeCacheState,
                force: Boolean = false,
                errorMsg: String? = null
            ) {
                val now = System.currentTimeMillis()
                if (!force && now - lastEmitMs.get() < 150L) return
                lastEmitMs.set(now)
                val elapsedSec = max(0.05, (now - startedAtMs) / 1000.0)
                val speed = if (state == NativeCacheState.DOWNLOADING) {
                    downloadedSinceStart.get() / elapsedSec
                } else {
                    0.0
                }
                emitProgress(
                    CacheProgressData(
                        url = job.url,
                        cacheKey = job.cacheKey,
                        state = state,
                        cachedBytes = min(cachedBytes.get(), meta.totalLength),
                        totalBytes = meta.totalLength,
                        completedSegments = completedSegments.get().toLong(),
                        totalSegments = meta.chunkCount.toLong(),
                        activeThreads = job.activeWorkers.get().toLong(),
                        bytesPerSecond = speed,
                        errorMessage = errorMsg,
                    )
                )
            }

            maybeEmit(NativeCacheState.DOWNLOADING, force = true)

            val cursor = AtomicInteger(0)
            val integrityMismatch = AtomicBoolean(false)
            val failureMsg = AtomicReference<String?>(null)
            val workerCount = min(maxThreads, max(1, missingChunks.size))
            val latch = CountDownLatch(workerCount)

            for (w in 0 until workerCount) {
                workerPool.execute {
                    try {
                        while (!job.cancelled.get() && !integrityMismatch.get()) {
                            val pos = cursor.getAndIncrement()
                            if (pos >= missingChunks.size) break
                            val chunkIdx = missingChunks[pos]
                            val expected = meta.expectedChunkLength(chunkIdx)
                            val limit = if (chunkIdx == targetChunkCount - 1 &&
                                effectiveEnd < meta.chunkEndExclusive(chunkIdx)
                            ) {
                                effectiveEnd - meta.chunkStartOffset(chunkIdx)
                            } else {
                                expected
                            }

                            val keyMap =
                                activeChunks.computeIfAbsent(job.cacheKey) { ConcurrentHashMap() }
                            val existingTask = keyMap[chunkIdx]
                            if (existingTask != null) {
                                val bytesBefore = store.existingChunkBytes(partDir, chunkIdx, meta)
                                while (!existingTask.isDone && !job.cancelled.get()) {
                                    existingTask.waitForUpdate()
                                }
                                val bytesAfter = store.existingChunkBytes(partDir, chunkIdx, meta)
                                val delta =
                                    max(0L, min(bytesAfter, limit) - min(bytesBefore, limit))
                                if (delta > 0L) {
                                    cachedBytes.addAndGet(delta)
                                    downloadedSinceStart.addAndGet(delta)
                                }
                                if (store.isChunkComplete(partDir, chunkIdx, meta)) {
                                    completedSegments.incrementAndGet()
                                }
                                maybeEmit(NativeCacheState.DOWNLOADING, force = true)
                                continue
                            }

                            val task = ActiveChunkTask(
                                job.cacheKey,
                                chunkIdx,
                                expected,
                                isPrefetch = true,
                                isPrecacheOwned = true
                            )
                            if (keyMap.putIfAbsent(chunkIdx, task) != null) continue
                            job.activeWorkers.incrementAndGet()
                            try {
                                val ok = runChunkWorker(
                                    task = task,
                                    cacheDir = job.cacheDir,
                                    url = job.url,
                                    headers = job.headers,
                                    meta = meta,
                                    maxBytesToWrite = if (limit < expected) limit else null,
                                    onBytesWritten = { delta ->
                                        cachedBytes.addAndGet(delta.toLong())
                                        downloadedSinceStart.addAndGet(delta.toLong())
                                        maybeEmit(NativeCacheState.DOWNLOADING)
                                    },
                                )
                                if (ok) {
                                    if (limit == expected) completedSegments.incrementAndGet()
                                    maybeEmit(NativeCacheState.DOWNLOADING, force = true)
                                } else if (task.error is ContentIntegrityMismatchException) {
                                    integrityMismatch.set(true)
                                } else if (!job.cancelled.get() && task.error != null) {
                                    failureMsg.compareAndSet(null, task.error?.message)
                                }
                            } finally {
                                job.activeWorkers.decrementAndGet()
                                keyMap.remove(chunkIdx, task)
                                if (keyMap.isEmpty()) activeChunks.remove(job.cacheKey, keyMap)
                                task.isDone = true
                                task.notifyWaiters()
                            }
                        }
                    } finally {
                        latch.countDown()
                    }
                }
            }

            try {
                latch.await()
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }

            if (integrityMismatch.get() && !job.cancelled.get()) {
                integrityRetries++
                cancelChunkWorkers(job.cacheKey)
                store.resetPartDir(job.cacheDir, job.cacheKey)
                continue
            }

            if (job.cancelled.get()) {
                val st =
                    if (cachedBytes.get() > 0L) NativeCacheState.PARTIAL else NativeCacheState.NOT_CACHED
                maybeEmit(st, force = true)
                return
            }

            var promoted = false
            val finalError = failureMsg.get()
            if (effectiveEnd >= meta.totalLength && finalError == null) {
                promoted =
                    store.tryPromoteIfComplete(job.cacheDir, job.cacheKey, ::hasActiveChunkWriter)
            }
            eviction.evictIfNeeded(job.cacheDir, effectiveConfig, ::hasActiveChunkWriter)
            val finalState = when {
                promoted -> NativeCacheState.COMPLETE
                cachedBytes.get() > 0L -> NativeCacheState.PARTIAL
                else -> NativeCacheState.NOT_CACHED
            }
            maybeEmit(finalState, force = true, errorMsg = finalError)
            return
        }
    }

    private fun executeSingleConnectionPrecache(
        job: PrecacheJob,
        meta: CacheEntryMeta,
        config: CacheConfig,
    ) {
        val partDir = store.ensureV2PartDir(job.cacheDir, job.cacheKey)
        val singleFile = store.chunkPartFile(partDir, 0)
        val mergedHeaders = HttpRangeUtils.mergeHeaders(config.defaultHeaders, job.headers)
        job.activeWorkers.incrementAndGet()
        val startedAtMs = System.currentTimeMillis()
        var written = 0L
        var attempt = 0
        var lastErrorMsg: String?

        try {
            while (!job.cancelled.get()) {
                var conn: HttpURLConnection? = null
                var exceededLimit = false
                written = 0L
                try {
                    conn = HttpRangeUtils.openConnectionFollowingRedirects(
                        url = job.url,
                        headers = mergedHeaders,
                        rangeHeader = null,
                        connectTimeoutMs = config.connectTimeoutMs,
                        readTimeoutMs = config.readTimeoutMs,
                    )
                    job.singleConnections.add(conn)
                    val code = conn.responseCode
                    if (code != HttpURLConnection.HTTP_OK && code != HttpURLConnection.HTTP_PARTIAL) {
                        lastErrorMsg = "HTTP $code"
                        if (HttpRangeUtils.isRetryableStatusCode(code) && attempt < config.maxRetryCount) {
                            attempt++
                            sleepBackoff(config.retryBaseDelayMs, attempt)
                            continue
                        }
                        eviction.evictIfNeeded(job.cacheDir, config, ::hasActiveChunkWriter)
                        emitProgress(
                            CacheProgressData(
                                url = job.url,
                                cacheKey = job.cacheKey,
                                state = NativeCacheState.NOT_CACHED,
                                cachedBytes = 0L,
                                totalBytes = meta.totalLength.takeIf { it > 0L },
                                completedSegments = 0L,
                                totalSegments = if (meta.totalLength > 0L) 1L else null,
                                activeThreads = 0L,
                                bytesPerSecond = 0.0,
                                errorMessage = lastErrorMsg,
                            )
                        )
                        return
                    }

                    val preloadLimit = job.preloadBytes
                    val effectiveCap = if (preloadLimit != null && preloadLimit > 0L) {
                        min(preloadLimit, config.maxSingleFileBytes)
                    } else {
                        config.maxSingleFileBytes
                    }
                    val buf = ByteArray(32 * 1024)
                    var lastEmit = 0L

                    RandomAccessFile(singleFile, "rw").use { raf ->
                        raf.setLength(0L)
                        conn.inputStream.use { input ->
                            while (!job.cancelled.get()) {
                                val read = input.read(buf)
                                if (read <= 0) break
                                if (written + read > config.maxSingleFileBytes) {
                                    exceededLimit = true
                                    break
                                }
                                val remaining = effectiveCap - written
                                if (remaining <= 0L) break
                                val toWrite = min(read.toLong(), remaining).toInt()
                                raf.write(buf, 0, toWrite)
                                written += toWrite.toLong()

                                val now = System.currentTimeMillis()
                                if (now - lastEmit >= 150L) {
                                    lastEmit = now
                                    val elapsedSec = max(0.05, (now - startedAtMs) / 1000.0)
                                    emitProgress(
                                        CacheProgressData(
                                            url = job.url,
                                            cacheKey = job.cacheKey,
                                            state = NativeCacheState.DOWNLOADING,
                                            cachedBytes = written,
                                            totalBytes = meta.totalLength.takeIf { it > 0L },
                                            completedSegments = 0L,
                                            totalSegments = if (meta.totalLength > 0L) 1L else null,
                                            activeThreads = 1L,
                                            bytesPerSecond = written / elapsedSec,
                                        )
                                    )
                                }
                                if (preloadLimit != null && preloadLimit > 0L && written >= preloadLimit) {
                                    break
                                }
                            }
                        }
                        raf.fd.sync()
                    }

                    if (exceededLimit) {
                        store.removeCacheByKey(job.cacheDir, job.cacheKey)
                        emitProgress(
                            CacheProgressData(
                                url = job.url,
                                cacheKey = job.cacheKey,
                                state = NativeCacheState.NOT_CACHED,
                                cachedBytes = 0L,
                                totalBytes = meta.totalLength.takeIf { it > 0L },
                                completedSegments = 0L,
                                totalSegments = if (meta.totalLength > 0L) 1L else null,
                                activeThreads = 0L,
                                bytesPerSecond = 0.0,
                            )
                        )
                        return
                    }

                    if (!job.cancelled.get() &&
                        (preloadLimit == null || preloadLimit <= 0L) &&
                        written > 0L &&
                        (meta.totalLength <= 0L || written >= meta.totalLength)
                    ) {
                        val finalMeta = meta.copy(
                            totalLength = written,
                            chunkSize = written,
                            chunkCount = 1,
                            updatedAtMs = System.currentTimeMillis(),
                        )
                        CacheEntryMeta.writeTo(partDir, finalMeta)
                        store.finalizeChunk(partDir, 0, written)
                        store.tryPromoteIfComplete(
                            job.cacheDir,
                            job.cacheKey,
                            ::hasActiveChunkWriter
                        )
                        eviction.evictIfNeeded(job.cacheDir, config, ::hasActiveChunkWriter)
                        emitProgress(
                            CacheProgressData(
                                url = job.url,
                                cacheKey = job.cacheKey,
                                state = NativeCacheState.COMPLETE,
                                cachedBytes = written,
                                totalBytes = written,
                                completedSegments = 1L,
                                totalSegments = 1L,
                                activeThreads = 0L,
                                bytesPerSecond = 0.0,
                            )
                        )
                        return
                    }

                    eviction.evictIfNeeded(job.cacheDir, config, ::hasActiveChunkWriter)
                    emitProgress(
                        CacheProgressData(
                            url = job.url,
                            cacheKey = job.cacheKey,
                            state = if (written > 0L) NativeCacheState.PARTIAL else NativeCacheState.NOT_CACHED,
                            cachedBytes = written,
                            totalBytes = meta.totalLength.takeIf { it > 0L },
                            completedSegments = 0L,
                            totalSegments = if (meta.totalLength > 0L) 1L else null,
                            activeThreads = 0L,
                            bytesPerSecond = 0.0,
                        )
                    )
                    return
                } catch (t: Throwable) {
                    lastErrorMsg = t.message ?: t.javaClass.simpleName
                    if (!job.cancelled.get() && HttpRangeUtils.isRetryableError(t) && attempt < config.maxRetryCount) {
                        attempt++
                        sleepBackoff(config.retryBaseDelayMs, attempt)
                        continue
                    }
                    eviction.evictIfNeeded(job.cacheDir, config, ::hasActiveChunkWriter)
                    emitProgress(
                        CacheProgressData(
                            url = job.url,
                            cacheKey = job.cacheKey,
                            state = if (written > 0L) NativeCacheState.PARTIAL else NativeCacheState.NOT_CACHED,
                            cachedBytes = written,
                            totalBytes = meta.totalLength.takeIf { it > 0L },
                            completedSegments = 0L,
                            totalSegments = if (meta.totalLength > 0L) 1L else null,
                            activeThreads = 0L,
                            bytesPerSecond = 0.0,
                            errorMessage = if (job.cancelled.get()) null else lastErrorMsg,
                        )
                    )
                    return
                } finally {
                    if (conn != null) {
                        job.singleConnections.remove(conn)
                        try {
                            conn.disconnect()
                        } catch (_: Throwable) {
                        }
                    }
                }
            }
            eviction.evictIfNeeded(job.cacheDir, config, ::hasActiveChunkWriter)
            emitProgress(
                CacheProgressData(
                    url = job.url,
                    cacheKey = job.cacheKey,
                    state = if (written > 0L) NativeCacheState.PARTIAL else NativeCacheState.NOT_CACHED,
                    cachedBytes = written,
                    totalBytes = meta.totalLength.takeIf { it > 0L },
                    completedSegments = 0L,
                    totalSegments = if (meta.totalLength > 0L) 1L else null,
                    activeThreads = 0L,
                    bytesPerSecond = 0.0,
                )
            )
        } finally {
            job.activeWorkers.decrementAndGet()
        }
    }

    /**
     * 仅取消指定 [cacheKey] 正在运行的分片工作线程（不取消外层协调中的预加载任务）。
     *
     * Cancels active chunk workers for [cacheKey] without cancelling the coordinating precache job.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun cancelChunkWorkers(cacheKey: String) {
        playbackWindows.remove(cacheKey)
        activeChunks.remove(cacheKey)?.values?.forEach { it.cancel() }
    }

    /**
     * 仅取消指定 [cacheKey] 归属在线播放的前瞻分片（`!isPrecacheOwned`），绝不影响独立后台预加载。
     *
     * Cancels only playback-owned (`!isPrecacheOwned`) chunks for [cacheKey], leaving standalone precaches intact.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun cancelPlaybackPrefetches(cacheKey: String) {
        playbackWindows.remove(cacheKey)
        val map = activeChunks[cacheKey] ?: return
        for ((idx, task) in map.entries.toList()) {
            if (!task.isPrecacheOwned) {
                if (map.remove(idx, task)) {
                    task.cancel()
                }
            }
        }
        if (map.isEmpty()) {
            activeChunks.remove(cacheKey, map)
        }
    }

    /**
     * 仅取消指定 [cacheKey] 的排队/活跃预加载任务及 `isPrecacheOwned == true` 分片（不中断在线播放）。
     *
     * Cancels only precache jobs and `isPrecacheOwned` chunk workers for [cacheKey],
     * preserving active playback chunks.
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun cancelPrecacheTasks(cacheKey: String) {
        val map = activeChunks[cacheKey]
        if (map != null) {
            for ((idx, task) in map.entries.toList()) {
                if (task.isPrecacheOwned) {
                    if (map.remove(idx, task)) {
                        task.cancel()
                    }
                }
            }
            if (map.isEmpty()) {
                activeChunks.remove(cacheKey, map)
            }
        }
        val activeJob: PrecacheJob?
        val removedPending = mutableListOf<PrecacheJob>()
        synchronized(queueLock) {
            activeJob = activePrecaches[cacheKey]
            val iter = pendingPrecaches.iterator()
            while (iter.hasNext()) {
                val job = iter.next()
                if (job.cacheKey == cacheKey) {
                    job.cancel()
                    iter.remove()
                    removedPending.add(job)
                }
            }
        }
        activeJob?.cancel()
        for (job in removedPending) {
            job.completeCallbacks()
        }
    }

    /**
     * 取消指定 [cacheKey] 对应的全部进行中分片任务及预加载任务（用于删除缓存与销毁）。
     *
     * Cancels all active chunk workers and pending/active precache jobs for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    fun cancelKeyTasks(cacheKey: String) {
        playbackWindows.remove(cacheKey)
        activeChunks.remove(cacheKey)?.values?.forEach { it.cancel() }
        val activeJob: PrecacheJob?
        val removedPending = mutableListOf<PrecacheJob>()
        synchronized(queueLock) {
            activeJob = activePrecaches[cacheKey]
            val iter = pendingPrecaches.iterator()
            while (iter.hasNext()) {
                val job = iter.next()
                if (job.cacheKey == cacheKey) {
                    job.cancel()
                    iter.remove()
                    removedPending.add(job)
                }
            }
        }
        activeJob?.cancel()
        for (job in removedPending) {
            job.completeCallbacks()
        }
    }

    /**
     * 取消全部活跃与排队中的预加载任务（仅取消 `isPrecacheOwned == true` 分片，保留正在播放的分片）。
     *
     * Cancels all active and queued background precache tasks and `isPrecacheOwned` chunks,
     * preserving active playback chunks.
     */
    fun cancelAllPrecaches() {
        val drainedPending: List<PrecacheJob>
        val activeSnapshot: List<Map.Entry<String, PrecacheJob>>
        synchronized(queueLock) {
            drainedPending = pendingPrecaches.toList()
            pendingPrecaches.clear()
            activeSnapshot = activePrecaches.entries.toList()
        }
        for (job in drainedPending) {
            job.cancel()
            job.completeCallbacks()
        }
        for ((key, job) in activeSnapshot) {
            job.cancel()
            val map = activeChunks[key]
            if (map != null) {
                for ((idx, task) in map.entries.toList()) {
                    if (task.isPrecacheOwned) {
                        if (map.remove(idx, task)) {
                            task.cancel()
                        }
                    }
                }
                if (map.isEmpty()) {
                    activeChunks.remove(key, map)
                }
            }
        }
    }

    private fun sleepBackoff(baseDelayMs: Long, attempt: Int) {
        val delay = HttpRangeUtils.computeBackoffDelayMs(baseDelayMs, attempt)
        if (delay > 0L) {
            try {
                Thread.sleep(delay)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
            }
        }
    }

    private fun emitProgress(data: CacheProgressData) {
        try {
            onProgress?.invoke(data)
        } catch (_: Throwable) {
        }
    }
}
