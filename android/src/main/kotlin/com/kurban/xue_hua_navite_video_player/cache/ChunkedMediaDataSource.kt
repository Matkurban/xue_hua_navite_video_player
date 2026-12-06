package com.kurban.xue_hua_navite_video_player.cache

import android.net.Uri
import androidx.media3.common.C
import androidx.media3.common.util.UnstableApi
import androidx.media3.datasource.BaseDataSource
import androidx.media3.datasource.DataSource
import androidx.media3.datasource.DataSpec
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile
import kotlin.math.min

/**
 * 基于 [ChunkedDiskStore] 与 [SegmentedDownloadScheduler] 的自定义 Media3 [DataSource]。
 *
 * 为 Android 渐进式媒体（MP4/MOV/WebM/MKV/MP3/M4A 等）提供：
 * - 完整缓存命中直读 `<cacheKey><ext>` 本地文件（零网络开销）；
 * - 未完成缓存时由多线程分片调度器并发拉取游标分片与前瞻分片，并支持下载中实时尾部读取；
 * - 遇到未知长度或超大文件（超过 `maxSingleFileBytes`）时自动无缝回退上游直连 [fallbackFactory]。
 *
 * Custom Media3 [DataSource] backed by [ChunkedDiskStore] and [SegmentedDownloadScheduler]
 * for progressive media, with complete-file fast path, multi-threaded chunked streaming,
 * and automatic fallback to [fallbackFactory] for oversized or unknown-length streams.
 *
 * @property cacheDir 缓存根目录。Cache root directory.
 * @property store Schema v2 分片存储层。Schema v2 disk store.
 * @property scheduler 多线程分片下载调度器。Multi-threaded download scheduler.
 * @property pinRegistry 引用计数固定注册表。Reference-counted pin registry.
 * @property configProvider 获取当前生效配置的回调。Config provider callback.
 * @property headers 单源自定义 HTTP 请求头。Per-source HTTP request headers.
 * @property fallbackFactory 回退上游直连 [DataSource.Factory]。Upstream fallback factory.
 */
@UnstableApi
internal class ChunkedMediaDataSource(
    private val cacheDir: File,
    private val store: ChunkedDiskStore,
    private val scheduler: SegmentedDownloadScheduler,
    private val pinRegistry: CachePinRegistry,
    private val configProvider: () -> CacheConfig,
    private val headers: Map<String, String>?,
    private val fallbackFactory: DataSource.Factory,
) : BaseDataSource(/* isNetwork= */ true) {

    private var currentUri: Uri? = null
    private var currentUrl: String? = null
    private var currentCacheKey: String? = null
    private var currentMeta: CacheEntryMeta? = null
    private var completeRaf: RandomAccessFile? = null
    private var chunkRaf: RandomAccessFile? = null
    private var chunkRafPath: String? = null
    private var fallbackDataSource: DataSource? = null
    private var cursor: Long = 0L
    private var bytesRemaining: Long = 0L
    private var opened: Boolean = false

    /**
     * 打开 [dataSpec] 指定的媒体字节区间。
     *
     * Opens the media range specified by [dataSpec], choosing complete-file fast path,
     * segmented disk cache streaming, or direct upstream fallback.
     *
     * @param dataSpec Media3 数据范围描述。Media3 [DataSpec].
     * @return 本次可读取的字节长度（未知时返回 `C.LENGTH_UNSET`）。Bytes available or `C.LENGTH_UNSET`.
     */
    override fun open(dataSpec: DataSpec): Long {
        transferInitializing(dataSpec)
        currentUri = dataSpec.uri
        val url = dataSpec.uri.toString()
        currentUrl = url

        val scheme = dataSpec.uri.scheme?.lowercase()
        if (scheme != "http" && scheme != "https") {
            return openFallback(dataSpec)
        }

        val config = configProvider()
        val cacheKey = dataSpec.key?.takeIf { it.isNotBlank() } ?: HttpRangeUtils.sha1Hex(url)
        currentCacheKey = cacheKey

        // 1. Complete cached file fast path.
        val complete = store.findCompleteFile(
            cacheDir = cacheDir,
            cacheKey = cacheKey,
            maxCacheAgeMs = config.maxCacheAgeMs,
            isPinned = pinRegistry::isPinned,
        )
        if (complete != null) {
            store.touchFileBestEffort(complete)
            val totalLen = complete.length()
            if (dataSpec.position > totalLen) {
                throw IOException("Position ${dataSpec.position} exceeds file length $totalLen")
            }
            val raf = RandomAccessFile(complete, "r")
            raf.seek(dataSpec.position)
            completeRaf = raf
            cursor = dataSpec.position
            bytesRemaining = if (dataSpec.length != C.LENGTH_UNSET.toLong()) {
                min(dataSpec.length, totalLen - dataSpec.position)
            } else {
                totalLen - dataSpec.position
            }
            opened = true
            transferStarted(dataSpec)
            return bytesRemaining
        }

        // 2. Probe or read Schema v2 metadata.
        val partDir = store.ensureV2PartDir(cacheDir, cacheKey)
        val meta = CacheEntryMeta.readFrom(partDir)
            ?: scheduler.probeMetadata(cacheDir, cacheKey, url, headers)

        if (meta == null ||
            meta.totalLength <= 0L ||
            meta.totalLength > config.maxSingleFileBytes ||
            !meta.supportsRange
        ) {
            return openFallback(dataSpec)
        }

        if (dataSpec.position > meta.totalLength) {
            throw IOException("Position ${dataSpec.position} exceeds total length ${meta.totalLength}")
        }

        currentMeta = meta
        cursor = dataSpec.position
        bytesRemaining = if (dataSpec.length != C.LENGTH_UNSET.toLong()) {
            min(dataSpec.length, meta.totalLength - dataSpec.position)
        } else {
            meta.totalLength - dataSpec.position
        }

        scheduler.schedulePlaybackWindow(
            cacheDir = cacheDir,
            cacheKey = cacheKey,
            url = url,
            headers = headers,
            meta = meta,
            cursorByte = cursor,
        )

        opened = true
        transferStarted(dataSpec)
        return bytesRemaining
    }

    private fun openFallback(dataSpec: DataSpec): Long {
        val ds = fallbackFactory.createDataSource()
        val length = ds.open(dataSpec)
        fallbackDataSource = ds
        opened = true
        transferStarted(dataSpec)
        return length
    }

    /**
     * 从当前游标位置读取最多 [length] 字节至 [buffer]。
     *
     * Reads up to [length] bytes into [buffer] starting at [offset].
     *
     * @param buffer 目标字节数组。Destination buffer.
     * @param offset 写入起始偏移量。Destination offset.
     * @param length 最大读取字节数。Maximum bytes to read.
     * @return 实际读取的字节数，到达流末尾时返回 `C.RESULT_END_OF_INPUT`。Bytes read or `C.RESULT_END_OF_INPUT`.
     */
    override fun read(buffer: ByteArray, offset: Int, length: Int): Int {
        if (length == 0) return 0
        fallbackDataSource?.let { return it.read(buffer, offset, length) }
        if (bytesRemaining <= 0L) return C.RESULT_END_OF_INPUT

        val maxRead = min(length.toLong(), bytesRemaining).toInt()

        completeRaf?.let { raf ->
            val read = raf.read(buffer, offset, maxRead)
            if (read <= 0) return C.RESULT_END_OF_INPUT
            cursor += read.toLong()
            bytesRemaining -= read.toLong()
            bytesTransferred(read)
            return read
        }

        var meta = currentMeta ?: return C.RESULT_END_OF_INPUT
        val cacheKey = currentCacheKey ?: return C.RESULT_END_OF_INPUT
        val url = currentUrl ?: return C.RESULT_END_OF_INPUT

        // Check if full file was promoted mid-stream (honoring TTL & pin status).
        val cfg = configProvider()
        val promoted = store.findCompleteFile(
            cacheDir = cacheDir,
            cacheKey = cacheKey,
            maxCacheAgeMs = cfg.maxCacheAgeMs,
            isPinned = pinRegistry::isPinned,
        )
        if (promoted != null) {
            closeChunkRaf()
            val raf = RandomAccessFile(promoted, "r")
            raf.seek(cursor)
            completeRaf = raf
            val read = raf.read(buffer, offset, maxRead)
            if (read <= 0) return C.RESULT_END_OF_INPUT
            cursor += read.toLong()
            bytesRemaining -= read.toLong()
            bytesTransferred(read)
            return read
        }

        var integrityRetries = 0
        var ready: Pair<File, Long>? = null
        var localOffset = 0L
        while (true) {
            scheduler.schedulePlaybackWindow(
                cacheDir = cacheDir,
                cacheKey = cacheKey,
                url = url,
                headers = headers,
                meta = meta,
                cursorByte = cursor,
            )
            val chunkIdx = (cursor / meta.chunkSize).toInt().coerceIn(0, meta.chunkCount - 1)
            localOffset = cursor - meta.chunkStartOffset(chunkIdx)
            try {
                ready = scheduler.waitForChunkData(
                    cacheDir = cacheDir,
                    cacheKey = cacheKey,
                    url = url,
                    headers = headers,
                    meta = meta,
                    chunkIndex = chunkIdx,
                    localOffset = localOffset,
                )
                break
            } catch (mismatch: ContentIntegrityMismatchException) {
                if (integrityRetries >= 1) throw mismatch
                integrityRetries++
                closeChunkRaf()
                val refreshed = scheduler.probeMetadata(cacheDir, cacheKey, url, headers)
                    ?: throw mismatch
                meta = refreshed
                currentMeta = refreshed
                if (cursor >= meta.totalLength) return C.RESULT_END_OF_INPUT
                bytesRemaining = min(bytesRemaining, meta.totalLength - cursor)
            }
        }
        if (ready == null) {
            throw IOException("Failed to fetch chunk at cursor $cursor for $cacheKey")
        }

        val (file, availableBytes) = ready
        val readableInChunk = (availableBytes - localOffset).coerceAtLeast(0L)
        if (readableInChunk <= 0L) return C.RESULT_END_OF_INPUT

        val toRead = min(maxRead.toLong(), readableInChunk).toInt()
        val raf = openChunkRaf(file)
        raf.seek(localOffset)
        val read = raf.read(buffer, offset, toRead)
        if (read <= 0) return C.RESULT_END_OF_INPUT

        cursor += read.toLong()
        bytesRemaining -= read.toLong()
        bytesTransferred(read)
        return read
    }

    private fun openChunkRaf(file: File): RandomAccessFile {
        val path = file.absolutePath
        val existing = chunkRaf
        if (existing != null && chunkRafPath == path) {
            return existing
        }
        closeChunkRaf()
        val raf = RandomAccessFile(file, "r")
        chunkRaf = raf
        chunkRafPath = path
        return raf
    }

    private fun closeChunkRaf() {
        try {
            chunkRaf?.close()
        } catch (_: Throwable) {
        }
        chunkRaf = null
        chunkRafPath = null
    }

    /**
     * 返回当前打开的媒体 [Uri]。
     *
     * Returns the currently opened media [Uri].
     *
     * @return 当前媒体 [Uri]，未打开时返回 `null`。Current [Uri] or `null`.
     */
    override fun getUri(): Uri? = fallbackDataSource?.uri ?: currentUri

    /**
     * 关闭文件句柄与回退数据源并触发传输结束回调。
     *
     * Closes open file descriptors and any fallback data source.
     */
    override fun close() {
        try {
            fallbackDataSource?.close()
        } finally {
            fallbackDataSource = null
            try {
                completeRaf?.close()
            } catch (_: Throwable) {
            }
            completeRaf = null
            closeChunkRaf()
            currentMeta = null
            if (opened) {
                opened = false
                transferEnded()
            }
        }
    }
}
