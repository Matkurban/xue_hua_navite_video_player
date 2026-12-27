package com.kurban.xue_hua_navite_video_player

import com.kurban.xue_hua_navite_video_player.cache.CacheConfig
import com.kurban.xue_hua_navite_video_player.cache.CacheEvictionManager
import com.kurban.xue_hua_navite_video_player.cache.CachePinRegistry
import com.kurban.xue_hua_navite_video_player.cache.ChunkedDiskStore
import com.kurban.xue_hua_navite_video_player.cache.HttpRangeUtils
import com.kurban.xue_hua_navite_video_player.cache.SegmentedDownloadScheduler
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.test.AfterTest
import kotlin.test.BeforeTest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

/**
 * Android 原生多线程分片缓存引擎单元测试：覆盖引用计数 Pin、临时文件过滤、
 * ETag 完整性校验、TTL 过期清理以及多线程分片并发下载与原子晋升。
 *
 * Unit tests for Android's multi-threaded segmented cache engine covering
 * reference-counted pinning, temp-file filtering, ETag integrity validation,
 * TTL expiration, and concurrent segmented download + atomic promotion.
 */
internal class SegmentedCacheTest {
    private lateinit var tempDir: File
    private lateinit var pinRegistry: CachePinRegistry
    private lateinit var store: ChunkedDiskStore
    private lateinit var eviction: CacheEvictionManager

    @BeforeTest
    fun setUp() {
        tempDir = Files.createTempDirectory("android_seg_cache_test_").toFile()
        pinRegistry = CachePinRegistry()
        store = ChunkedDiskStore()
        eviction = CacheEvictionManager(pinRegistry)
    }

    @AfterTest
    fun tearDown() {
        tempDir.deleteRecursively()
    }

    @Test
    fun pinRegistryUsesReferenceCounting() {
        val key = "a".repeat(40)
        assertFalse(pinRegistry.isPinned(key))
        pinRegistry.pin(key)
        pinRegistry.pin(key)
        assertTrue(pinRegistry.isPinned(key))
        pinRegistry.unpin(key)
        assertTrue(pinRegistry.isPinned(key), "Second pin should remain active after first unpin")
        pinRegistry.unpin(key)
        assertFalse(pinRegistry.isPinned(key), "Key should be unpinned once count reaches zero")
    }

    @Test
    fun findCompleteFileIgnoresPromotingTempFiles() {
        val key = "b".repeat(40)
        val tmpFile = File(tempDir, "$key.mp4.promoting.tmp.12345")
        tmpFile.writeBytes(ByteArray(128) { 1 })
        val legacyTmp = File(tempDir, "$key.mp4.tmp.99999")
        legacyTmp.writeBytes(ByteArray(128) { 2 })

        assertNull(
            store.findCompleteFile(tempDir, key),
            "Temp files must never be matched as complete videos"
        )

        val realFile = File(tempDir, "$key.mp4")
        realFile.writeBytes(ByteArray(256) { 3 })
        val found = store.findCompleteFile(tempDir, key)
        assertNotNull(found)
        assertEquals(realFile.name, found.name)
    }

    @Test
    fun segmentedSchedulerDownloadsConcurrentlyAndPromotesAtomically() {
        val payload = ByteArray(120 * 1024) { i -> ((i * 31 + 7) and 0xFF).toByte() }
        val inFlight = AtomicInteger(0)
        val maxConcurrent = AtomicInteger(0)
        val running = AtomicBoolean(true)
        val serverSocket = ServerSocket(0, 32, InetAddress.getByName("127.0.0.1"))
        val pool = Executors.newCachedThreadPool()
        val acceptThread = Thread {
            while (running.get()) {
                val socket = try {
                    serverSocket.accept()
                } catch (_: Throwable) {
                    break
                }
                pool.execute {
                    val cur = inFlight.incrementAndGet()
                    maxConcurrent.accumulateAndGet(cur, Math::max)
                    try {
                        socket.use { s ->
                            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                            val requestLine = reader.readLine() ?: return@execute
                            val method = requestLine.substringBefore(' ')
                            var rangeHeader: String? = null
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                if (line.startsWith("Range:", ignoreCase = true)) {
                                    rangeHeader = line.substringAfter(':').trim()
                                }
                            }
                            Thread.sleep(40)
                            val out = s.getOutputStream()
                            if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                                val parts = rangeHeader.removePrefix("bytes=").split("-")
                                val start = parts[0].toInt()
                                val end = if (parts.size > 1 && parts[1].isNotEmpty()) {
                                    parts[1].toInt().coerceAtMost(payload.size - 1)
                                } else {
                                    payload.size - 1
                                }
                                val len = end - start + 1
                                val headers = buildString {
                                    append("HTTP/1.1 206 Partial Content\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-v1\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Range: bytes $start-$end/${payload.size}\r\n")
                                    append("Content-Length: $len\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") {
                                    out.write(payload, start, len)
                                }
                            } else {
                                val headers = buildString {
                                    append("HTTP/1.1 200 OK\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-v1\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Length: ${payload.size}\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") {
                                    out.write(payload)
                                }
                            }
                            out.flush()
                        }
                    } catch (_: Throwable) {
                    } finally {
                        inFlight.decrementAndGet()
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            val url = "http://127.0.0.1:${serverSocket.localPort}/video.mp4"
            val key = HttpRangeUtils.sha1Hex(url)
            val config = CacheConfig(
                enabled = true,
                maxCacheBytes = 10 * 1024 * 1024L,
                maxSingleFileBytes = 5 * 1024 * 1024L,
                enableSegmentedDownload = true,
                concurrentDownloadThreads = 3,
                segmentSizeBytes = 16L * 1024L,
                minSegmentedFileSizeBytes = 32L * 1024L,
                prefetchAheadSegments = 3,
                maxCacheAgeMs = 60_000L,
            )
            val scheduler = SegmentedDownloadScheduler(
                store = store,
                eviction = eviction,
                configProvider = { config },
            )
            val doneLatch = CountDownLatch(1)
            scheduler.enqueuePrecache(
                url = url,
                cacheKey = key,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = null,
                onDone = { doneLatch.countDown() },
            )
            assertTrue(doneLatch.await(15, TimeUnit.SECONDS), "Precache timed out")

            assertTrue(
                maxConcurrent.get() >= 2,
                "Expected >= 2 concurrent segment requests, got ${maxConcurrent.get()}"
            )
            val complete = store.findCompleteFile(tempDir, key)
            assertNotNull(complete, "Expected complete promoted file")
            assertContentEquals(payload, complete.readBytes())

            val status = store.getCacheStatus(
                cacheDir = tempDir,
                cacheKey = key,
                maxCacheAgeMs = config.maxCacheAgeMs,
                isDownloading = false,
                isPinned = pinRegistry::isPinned,
            )
            assertEquals(NativeCacheState.COMPLETE, status.state)
            assertEquals(payload.size.toLong(), status.cachedBytes)

            complete.setLastModified(System.currentTimeMillis() - 120_000L)
            val freed = eviction.clearExpiredCache(
                cacheDir = tempDir,
                config = config,
                hasActiveWriter = { false },
            )
            assertEquals(payload.size.toLong(), freed)
            assertNull(store.findCompleteFile(tempDir, key))
        } finally {
            running.set(false)
            try {
                serverSocket.close()
            } catch (_: Throwable) {
            }
            pool.shutdownNow()
            acceptThread.join(1000)
        }
    }

    @Test
    fun etagChangeResetsStalePartialCacheAndRedownloadsCleanly() {
        val payloadV1 = ByteArray(64 * 1024) { i -> ((i * 13 + 3) and 0xFF).toByte() }
        val payloadV2 = ByteArray(64 * 1024) { i -> ((i * 29 + 91) and 0xFF).toByte() }
        val currentVersion = AtomicInteger(1)
        val running = AtomicBoolean(true)
        val serverSocket = ServerSocket(0, 32, InetAddress.getByName("127.0.0.1"))
        val pool = Executors.newCachedThreadPool()
        val acceptThread = Thread {
            while (running.get()) {
                val socket = try {
                    serverSocket.accept()
                } catch (_: Throwable) {
                    break
                }
                pool.execute {
                    try {
                        socket.use { s ->
                            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                            val requestLine = reader.readLine() ?: return@execute
                            val method = requestLine.substringBefore(' ')
                            var rangeHeader: String? = null
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                if (line.startsWith("Range:", ignoreCase = true)) {
                                    rangeHeader = line.substringAfter(':').trim()
                                }
                            }
                            val ver = currentVersion.get()
                            val payload = if (ver == 1) payloadV1 else payloadV2
                            val etag = if (ver == 1) "\"etag-v1\"" else "\"etag-v2\""
                            val out = s.getOutputStream()
                            if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                                val parts = rangeHeader.removePrefix("bytes=").split("-")
                                val start = parts[0].toInt()
                                val end = if (parts.size > 1 && parts[1].isNotEmpty()) {
                                    parts[1].toInt().coerceAtMost(payload.size - 1)
                                } else {
                                    payload.size - 1
                                }
                                val len = end - start + 1
                                val headers = buildString {
                                    append("HTTP/1.1 206 Partial Content\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: $etag\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Range: bytes $start-$end/${payload.size}\r\n")
                                    append("Content-Length: $len\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") out.write(payload, start, len)
                            } else {
                                val headers = buildString {
                                    append("HTTP/1.1 200 OK\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: $etag\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Length: ${payload.size}\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") out.write(payload)
                            }
                            out.flush()
                        }
                    } catch (_: Throwable) {
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            val url = "http://127.0.0.1:${serverSocket.localPort}/rotating.mp4"
            val key = HttpRangeUtils.sha1Hex(url)
            val config = CacheConfig(
                enabled = true,
                maxCacheBytes = 10 * 1024 * 1024L,
                maxSingleFileBytes = 5 * 1024 * 1024L,
                enableSegmentedDownload = true,
                concurrentDownloadThreads = 2,
                segmentSizeBytes = 16L * 1024L,
                minSegmentedFileSizeBytes = 32L * 1024L,
                validateContentIntegrity = true,
            )
            val scheduler = SegmentedDownloadScheduler(
                store = store,
                eviction = eviction,
                configProvider = { config },
            )

            val latch1 = CountDownLatch(1)
            scheduler.enqueuePrecache(
                url = url,
                cacheKey = key,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = 16L * 1024L,
                onDone = { latch1.countDown() },
            )
            assertTrue(latch1.await(10, TimeUnit.SECONDS))
            assertNull(store.findCompleteFile(tempDir, key))
            assertTrue(store.chunkFile(store.partDir(tempDir, key), 0).exists())

            currentVersion.set(2)
            val latch2 = CountDownLatch(1)
            scheduler.enqueuePrecache(
                url = url,
                cacheKey = key,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = null,
                onDone = { latch2.countDown() },
            )
            assertTrue(latch2.await(15, TimeUnit.SECONDS))

            val complete = store.findCompleteFile(tempDir, key)
            assertNotNull(complete, "Expected complete file after ETag reset & redownload")
            assertContentEquals(payloadV2, complete.readBytes())
        } finally {
            running.set(false)
            try {
                serverSocket.close()
            } catch (_: Throwable) {
            }
            pool.shutdownNow()
            acceptThread.join(1000)
        }
    }

    @Test
    fun resumesIntraChunkPartFileFromExistingOffset() {
        val payload = ByteArray(64 * 1024) { i -> ((i * 19 + 5) and 0xFF).toByte() }
        val requestedRanges = java.util.Collections.synchronizedList(mutableListOf<String>())
        val running = AtomicBoolean(true)
        val serverSocket = ServerSocket(0, 32, InetAddress.getByName("127.0.0.1"))
        val pool = Executors.newCachedThreadPool()
        val acceptThread = Thread {
            while (running.get()) {
                val socket = try {
                    serverSocket.accept()
                } catch (_: Throwable) {
                    break
                }
                pool.execute {
                    try {
                        socket.use { s ->
                            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                            val requestLine = reader.readLine() ?: return@execute
                            val method = requestLine.substringBefore(' ')
                            var rangeHeader: String? = null
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                if (line.startsWith("Range:", ignoreCase = true)) {
                                    rangeHeader = line.substringAfter(':').trim()
                                    requestedRanges.add(rangeHeader)
                                }
                            }
                            val out = s.getOutputStream()
                            if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                                val parts = rangeHeader.removePrefix("bytes=").split("-")
                                val start = parts[0].toInt()
                                val end = if (parts.size > 1 && parts[1].isNotEmpty()) {
                                    parts[1].toInt().coerceAtMost(payload.size - 1)
                                } else {
                                    payload.size - 1
                                }
                                val len = end - start + 1
                                val headers = buildString {
                                    append("HTTP/1.1 206 Partial Content\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-resume\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Range: bytes $start-$end/${payload.size}\r\n")
                                    append("Content-Length: $len\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") out.write(payload, start, len)
                            } else {
                                val headers = buildString {
                                    append("HTTP/1.1 200 OK\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-resume\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Length: ${payload.size}\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") out.write(payload)
                            }
                            out.flush()
                        }
                    } catch (_: Throwable) {
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            val url = "http://127.0.0.1:${serverSocket.localPort}/resume.mp4"
            val key = HttpRangeUtils.sha1Hex(url)
            val chunkSize = 16L * 1024L
            val config = CacheConfig(
                enabled = true,
                maxCacheBytes = 10 * 1024 * 1024L,
                maxSingleFileBytes = 5 * 1024 * 1024L,
                enableSegmentedDownload = true,
                concurrentDownloadThreads = 2,
                segmentSizeBytes = chunkSize,
                minSegmentedFileSizeBytes = 32L * 1024L,
                validateContentIntegrity = true,
            )

            val partDir = store.ensureV2PartDir(tempDir, key)
            val nowMs = System.currentTimeMillis()
            com.kurban.xue_hua_navite_video_player.cache.CacheEntryMeta.writeTo(
                partDir,
                com.kurban.xue_hua_navite_video_player.cache.CacheEntryMeta(
                    url = url,
                    totalLength = payload.size.toLong(),
                    chunkSize = chunkSize,
                    chunkCount = 4,
                    contentType = "video/mp4",
                    ext = ".mp4",
                    etag = "\"etag-resume\"",
                    lastModified = null,
                    supportsRange = true,
                    createdAtMs = nowMs,
                    updatedAtMs = nowMs,
                ),
            )
            val part0 = store.chunkPartFile(partDir, 0)
            part0.parentFile?.mkdirs()
            part0.writeBytes(payload.copyOfRange(0, 8192))

            val scheduler = SegmentedDownloadScheduler(
                store = store,
                eviction = eviction,
                configProvider = { config },
            )
            val latch = CountDownLatch(1)
            scheduler.enqueuePrecache(
                url = url,
                cacheKey = key,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = null,
                onDone = { latch.countDown() },
            )
            assertTrue(latch.await(15, TimeUnit.SECONDS))

            assertTrue(
                requestedRanges.any { it.startsWith("bytes=8192-16383") },
                "Expected chunk 0 to resume from offset 8192, saw: $requestedRanges",
            )
            val complete = store.findCompleteFile(tempDir, key)
            assertNotNull(complete)
            assertContentEquals(payload, complete.readBytes())
        } finally {
            running.set(false)
            try {
                serverSocket.close()
            } catch (_: Throwable) {
            }
            pool.shutdownNow()
            acceptThread.join(1000)
        }
    }

    @Test
    fun lruEvictionRespectsRefCountedPinAndTtlExpiration() {
        val keyA = "1".repeat(40)
        val keyB = "2".repeat(40)
        val keyC = "3".repeat(40)
        val fileA = File(tempDir, "$keyA.mp4").apply { writeBytes(ByteArray(20 * 1024) { 1 }) }
        val fileB = File(tempDir, "$keyB.mp4").apply { writeBytes(ByteArray(20 * 1024) { 2 }) }
        val fileC = File(tempDir, "$keyC.mp4").apply { writeBytes(ByteArray(20 * 1024) { 3 }) }

        val now = System.currentTimeMillis()
        fileA.setLastModified(now - 60_000L)
        fileB.setLastModified(now - 30_000L)
        fileC.setLastModified(now)

        pinRegistry.pin(keyA)
        pinRegistry.pin(keyA)
        pinRegistry.unpin(keyA)

        val config = CacheConfig(
            enabled = true,
            maxCacheBytes = 45 * 1024L,
            maxSingleFileBytes = 30 * 1024L,
            maxCacheAgeMs = 15_000L,
        )
        eviction.evictIfNeeded(tempDir, config, hasActiveWriter = { false })

        assertTrue(fileA.exists(), "Pinned entry A must survive LRU eviction")
        assertFalse(fileB.exists(), "Unpinned older entry B must be evicted")
        assertTrue(fileC.exists(), "Newest entry C must remain")

        assertEquals(0L, eviction.clearExpiredCache(tempDir, config, hasActiveWriter = { false }))
        assertTrue(fileA.exists())

        pinRegistry.unpin(keyA)
        val freed = eviction.clearExpiredCache(tempDir, config, hasActiveWriter = { false })
        assertEquals(20 * 1024L, freed)
        assertFalse(fileA.exists())
        assertTrue(fileC.exists())
    }

    @Test
    fun cancelPrecacheAndCancelPlaybackPrefetchesRemainIsolated() {
        val payload = ByteArray(96 * 1024) { i -> ((i * 23 + 11) and 0xFF).toByte() }
        val running = AtomicBoolean(true)
        val serverSocket = ServerSocket(0, 32, InetAddress.getByName("127.0.0.1"))
        val pool = Executors.newCachedThreadPool()
        val acceptThread = Thread {
            while (running.get()) {
                val socket = try {
                    serverSocket.accept()
                } catch (_: Throwable) {
                    break
                }
                pool.execute {
                    try {
                        socket.use { s ->
                            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                            val requestLine = reader.readLine() ?: return@execute
                            val method = requestLine.substringBefore(' ')
                            var rangeHeader: String? = null
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                if (line.startsWith("Range:", ignoreCase = true)) {
                                    rangeHeader = line.substringAfter(':').trim()
                                }
                            }
                            val out = s.getOutputStream()
                            if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                                val parts = rangeHeader.removePrefix("bytes=").split("-")
                                val start = parts[0].toInt()
                                val end = if (parts.size > 1 && parts[1].isNotEmpty()) {
                                    parts[1].toInt().coerceAtMost(payload.size - 1)
                                } else {
                                    payload.size - 1
                                }
                                val len = end - start + 1
                                val headers = buildString {
                                    append("HTTP/1.1 206 Partial Content\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-iso\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Range: bytes $start-$end/${payload.size}\r\n")
                                    append("Content-Length: $len\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") {
                                    var pos = start
                                    while (pos <= end) {
                                        val step = (pos + 4096).coerceAtMost(end + 1)
                                        out.write(payload, pos, step - pos)
                                        out.flush()
                                        pos = step
                                        Thread.sleep(15)
                                    }
                                }
                            } else {
                                val headers = buildString {
                                    append("HTTP/1.1 200 OK\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-iso\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Length: ${payload.size}\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") out.write(payload)
                                out.flush()
                            }
                        }
                    } catch (_: Throwable) {
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            val urlA = "http://127.0.0.1:${serverSocket.localPort}/iso_playback.mp4"
            val keyA = HttpRangeUtils.sha1Hex(urlA)
            val urlB = "http://127.0.0.1:${serverSocket.localPort}/iso_precache.mp4"
            val keyB = HttpRangeUtils.sha1Hex(urlB)
            val config = CacheConfig(
                enabled = true,
                maxCacheBytes = 10 * 1024 * 1024L,
                maxSingleFileBytes = 5 * 1024 * 1024L,
                enableSegmentedDownload = true,
                concurrentDownloadThreads = 2,
                segmentSizeBytes = 16L * 1024L,
                minSegmentedFileSizeBytes = 32L * 1024L,
                prefetchAheadSegments = 2,
            )
            val scheduler = SegmentedDownloadScheduler(
                store = store,
                eviction = eviction,
                configProvider = { config },
            )

            // 1. Start playback chunk download on keyA; cancelPrecacheTasks & cancelAllPrecaches must NOT cancel it.
            val metaA = scheduler.probeMetadata(tempDir, keyA, urlA)!!
            scheduler.schedulePlaybackWindow(tempDir, keyA, urlA, null, metaA, 0L)
            Thread.sleep(30)
            scheduler.cancelPrecacheTasks(keyA)
            scheduler.cancelAllPrecaches()
            val ready = scheduler.waitForChunkData(tempDir, keyA, urlA, null, metaA, 0, 0L)
            assertNotNull(
                ready,
                "Playback chunk must survive cancelPrecacheTasks/cancelAllPrecaches"
            )
            assertTrue(ready.second > 0L)

            // 2. Start precache on keyB; cancelPlaybackPrefetches must NOT cancel precache-owned chunks.
            val precacheDone = CountDownLatch(1)
            scheduler.enqueuePrecache(
                url = urlB,
                cacheKey = keyB,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = null,
                onDone = { precacheDone.countDown() },
            )
            Thread.sleep(40)
            scheduler.cancelPlaybackPrefetches(keyB)
            assertTrue(
                precacheDone.await(15, TimeUnit.SECONDS),
                "Precache must survive cancelPlaybackPrefetches"
            )
            val completeB = store.findCompleteFile(tempDir, keyB)
            assertNotNull(completeB, "Precache file must complete after cancelPlaybackPrefetches")
            assertContentEquals(payload, completeB.readBytes())
        } finally {
            running.set(false)
            try {
                serverSocket.close()
            } catch (_: Throwable) {
            }
            pool.shutdownNow()
            acceptThread.join(1000)
        }
    }

    @Test
    fun singleConnectionPrecacheRetriesAfter503AndEmitsTerminalProgress() {
        val payload = ByteArray(48 * 1024) { i -> ((i * 17 + 9) and 0xFF).toByte() }
        val retryAttempts = AtomicInteger(0)
        val failAttempts = AtomicInteger(0)
        val running = AtomicBoolean(true)
        val serverSocket = ServerSocket(0, 32, InetAddress.getByName("127.0.0.1"))
        val pool = Executors.newCachedThreadPool()
        val acceptThread = Thread {
            while (running.get()) {
                val socket = try {
                    serverSocket.accept()
                } catch (_: Throwable) {
                    break
                }
                pool.execute {
                    try {
                        socket.use { s ->
                            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                            val requestLine = reader.readLine() ?: return@execute
                            val parts = requestLine.split(' ')
                            val method = parts.getOrElse(0) { "GET" }
                            val path = parts.getOrElse(1) { "/" }
                            var hasRange = false
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                if (line.startsWith("Range:", ignoreCase = true)) {
                                    hasRange = true
                                }
                            }
                            val out = s.getOutputStream()
                            if (!hasRange && path == "/single_retry.mp4" && retryAttempts.incrementAndGet() == 1) {
                                val resp =
                                    "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                                out.write(resp.toByteArray(Charsets.US_ASCII))
                                out.flush()
                                return@execute
                            }
                            if (!hasRange && path == "/single_fail.mp4") {
                                failAttempts.incrementAndGet()
                                val resp =
                                    "HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                                out.write(resp.toByteArray(Charsets.US_ASCII))
                                out.flush()
                                return@execute
                            }
                            // Non-Range upstream: returns 200 OK without Accept-Ranges.
                            val headers = buildString {
                                append("HTTP/1.1 200 OK\r\n")
                                append("Content-Type: video/mp4\r\n")
                                append("Content-Length: ${payload.size}\r\n")
                                append("Connection: close\r\n\r\n")
                            }
                            out.write(headers.toByteArray(Charsets.US_ASCII))
                            if (method != "HEAD") out.write(payload)
                            out.flush()
                        }
                    } catch (_: Throwable) {
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            val config = CacheConfig(
                enabled = true,
                maxCacheBytes = 10 * 1024 * 1024L,
                maxSingleFileBytes = 5 * 1024 * 1024L,
                enableSegmentedDownload = true,
                maxRetryCount = 2,
                retryBaseDelayMs = 20L,
            )
            val progressList =
                java.util.Collections.synchronizedList(mutableListOf<CacheProgressData>())
            val scheduler = SegmentedDownloadScheduler(
                store = store,
                eviction = eviction,
                configProvider = { config },
                onProgress = { progressList.add(it) },
            )

            // 1. Retries after initial 503 and emits terminal PARTIAL when preloadBytes ends early.
            val urlRetry = "http://127.0.0.1:${serverSocket.localPort}/single_retry.mp4"
            val keyRetry = HttpRangeUtils.sha1Hex(urlRetry)
            val latch1 = CountDownLatch(1)
            scheduler.enqueuePrecache(
                url = urlRetry,
                cacheKey = keyRetry,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = 16L * 1024L,
                onDone = { latch1.countDown() },
            )
            assertTrue(latch1.await(15, TimeUnit.SECONDS))
            assertEquals(2, retryAttempts.get(), "Expected 1 retry after initial 503")
            val retryEvents = progressList.filter { it.cacheKey == keyRetry }
            assertTrue(
                retryEvents.isNotEmpty(),
                "Expected terminal progress event for partial single-connection precache"
            )
            assertEquals(NativeCacheState.PARTIAL, retryEvents.last().state)
            assertEquals(16L * 1024L, retryEvents.last().cachedBytes)
            assertNull(retryEvents.last().errorMessage)

            // 2. Exhausts retries on persistent 503 and emits terminal NOT_CACHED with errorMessage.
            val urlFail = "http://127.0.0.1:${serverSocket.localPort}/single_fail.mp4"
            val keyFail = HttpRangeUtils.sha1Hex(urlFail)
            val latch2 = CountDownLatch(1)
            scheduler.enqueuePrecache(
                url = urlFail,
                cacheKey = keyFail,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = 16L * 1024L,
                onDone = { latch2.countDown() },
            )
            assertTrue(latch2.await(15, TimeUnit.SECONDS))
            assertEquals(3, failAttempts.get(), "Expected initial attempt + 2 retries")
            val failEvents = progressList.filter { it.cacheKey == keyFail }
            assertTrue(failEvents.isNotEmpty(), "Expected terminal failure progress event")
            assertEquals(NativeCacheState.NOT_CACHED, failEvents.last().state)
            assertTrue(failEvents.last().errorMessage?.contains("503") == true)
        } finally {
            running.set(false)
            try {
                serverSocket.close()
            } catch (_: Throwable) {
            }
            pool.shutdownNow()
            acceptThread.join(1000)
        }
    }

    @Test
    fun concurrentEnqueuePrecacheWaitsForCompletionAndUpgradesPartialPreloadBytes() {
        val payload = ByteArray(64 * 1024) { i -> ((i * 37 + 13) and 0xFF).toByte() }
        val running = AtomicBoolean(true)
        val serverSocket = ServerSocket(0, 32, InetAddress.getByName("127.0.0.1"))
        val pool = Executors.newCachedThreadPool()
        val acceptThread = Thread {
            while (running.get()) {
                val socket = try {
                    serverSocket.accept()
                } catch (_: Throwable) {
                    break
                }
                pool.execute {
                    try {
                        socket.use { s ->
                            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
                            val requestLine = reader.readLine() ?: return@execute
                            val method = requestLine.substringBefore(' ')
                            var rangeHeader: String? = null
                            while (true) {
                                val line = reader.readLine() ?: break
                                if (line.isEmpty()) break
                                if (line.startsWith("Range:", ignoreCase = true)) {
                                    rangeHeader = line.substringAfter(':').trim()
                                }
                            }
                            val out = s.getOutputStream()
                            if (rangeHeader != null && rangeHeader.startsWith("bytes=")) {
                                val parts = rangeHeader.removePrefix("bytes=").split("-")
                                val start = parts[0].toInt()
                                val end = if (parts.size > 1 && parts[1].isNotEmpty()) {
                                    parts[1].toInt().coerceAtMost(payload.size - 1)
                                } else {
                                    payload.size - 1
                                }
                                val len = end - start + 1
                                val headers = buildString {
                                    append("HTTP/1.1 206 Partial Content\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-concurrent\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Range: bytes $start-$end/${payload.size}\r\n")
                                    append("Content-Length: $len\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") {
                                    var pos = start
                                    while (pos <= end) {
                                        val step = (pos + 4096).coerceAtMost(end + 1)
                                        out.write(payload, pos, step - pos)
                                        out.flush()
                                        pos = step
                                        Thread.sleep(15)
                                    }
                                }
                            } else {
                                val headers = buildString {
                                    append("HTTP/1.1 200 OK\r\n")
                                    append("Accept-Ranges: bytes\r\n")
                                    append("ETag: \"etag-concurrent\"\r\n")
                                    append("Content-Type: video/mp4\r\n")
                                    append("Content-Length: ${payload.size}\r\n")
                                    append("Connection: close\r\n\r\n")
                                }
                                out.write(headers.toByteArray(Charsets.US_ASCII))
                                if (method != "HEAD") out.write(payload)
                                out.flush()
                            }
                        }
                    } catch (_: Throwable) {
                    }
                }
            }
        }.apply {
            isDaemon = true
            start()
        }

        try {
            val config = CacheConfig(
                enabled = true,
                maxCacheBytes = 10 * 1024 * 1024L,
                maxSingleFileBytes = 5 * 1024 * 1024L,
                enableSegmentedDownload = true,
                concurrentDownloadThreads = 2,
                segmentSizeBytes = 16L * 1024L,
                minSegmentedFileSizeBytes = 32L * 1024L,
                maxConcurrentPrecacheTasks = 1,
            )
            val scheduler = SegmentedDownloadScheduler(
                store = store,
                eviction = eviction,
                configProvider = { config },
            )

            // 1. Concurrent full precache for the same key must wait until the file is promoted.
            val urlA = "http://127.0.0.1:${serverSocket.localPort}/concurrent_same.mp4"
            val keyA = HttpRangeUtils.sha1Hex(urlA)
            val latchA1 = CountDownLatch(1)
            val latchA2 = CountDownLatch(1)
            val secondCallerSawCompleteFile = AtomicBoolean(false)

            scheduler.enqueuePrecache(
                url = urlA,
                cacheKey = keyA,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = null,
                onDone = { latchA1.countDown() },
            )
            scheduler.enqueuePrecache(
                url = urlA,
                cacheKey = keyA,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = null,
                onDone = {
                    secondCallerSawCompleteFile.set(store.findCompleteFile(tempDir, keyA) != null)
                    latchA2.countDown()
                },
            )

            assertTrue(latchA2.await(15, TimeUnit.SECONDS))
            assertTrue(
                secondCallerSawCompleteFile.get(),
                "Second concurrent enqueuePrecache completed prematurely before complete file was promoted",
            )
            assertTrue(latchA1.await(15, TimeUnit.SECONDS))

            // 2. Concurrent full precache while a partial preloadBytes precache is in-flight must upgrade to full file.
            val urlB = "http://127.0.0.1:${serverSocket.localPort}/concurrent_upgrade.mp4"
            val keyB = HttpRangeUtils.sha1Hex(urlB)
            val latchBPartial = CountDownLatch(1)
            val latchBFull = CountDownLatch(1)

            scheduler.enqueuePrecache(
                url = urlB,
                cacheKey = keyB,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = 16L * 1024L,
                onDone = { latchBPartial.countDown() },
            )
            Thread.sleep(20)
            scheduler.enqueuePrecache(
                url = urlB,
                cacheKey = keyB,
                cacheDir = tempDir,
                headers = null,
                preloadBytes = null,
                onDone = { latchBFull.countDown() },
            )

            assertTrue(latchBPartial.await(15, TimeUnit.SECONDS))
            assertTrue(latchBFull.await(15, TimeUnit.SECONDS))
            val completeB = store.findCompleteFile(tempDir, keyB)
            assertNotNull(
                completeB,
                "Full enqueuePrecache following in-flight partial precache must promote complete file",
            )
            assertContentEquals(payload, completeB.readBytes())
        } finally {
            running.set(false)
            try {
                serverSocket.close()
            } catch (_: Throwable) {
            }
            pool.shutdownNow()
            acceptThread.join(1000)
        }
    }
}
