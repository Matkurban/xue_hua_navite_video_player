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

        assertNull(store.findCompleteFile(tempDir, key), "Temp files must never be matched as complete videos")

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

            assertTrue(maxConcurrent.get() >= 2, "Expected >= 2 concurrent segment requests, got ${maxConcurrent.get()}")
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
}
