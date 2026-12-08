package com.kurban.xue_hua_navite_video_player.probe

import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import androidx.core.net.toUri
import androidx.media3.common.util.UnstableApi
import com.kurban.xue_hua_navite_video_player.CoverExtractRequest
import com.kurban.xue_hua_navite_video_player.CoverFrameData
import com.kurban.xue_hua_navite_video_player.DurationProbeRequest
import com.kurban.xue_hua_navite_video_player.cache.AndroidMediaCacheManager
import com.kurban.xue_hua_navite_video_player.cache.HttpRangeUtils
import com.kurban.xue_hua_navite_video_player.platform.WorkerExecutor
import java.io.File
import java.io.FileOutputStream
import java.util.concurrent.TimeUnit
import java.util.concurrent.TimeoutException
import kotlin.math.abs
import kotlinx.coroutines.CancellationException

/**
 * Android 媒体离线/在线探测服务：提供不起播时长探测与非黑候选封面帧抽取。
 *
 * 自动优先命中 [AndroidMediaCacheManager] 已提升的完整本地缓存文件，
 * 对远程 HTTP(S) 流自动注入合并后的 `defaultHeaders` 与默认 `User-Agent`（修复 v2.9.1 探测缺省头问题）。
 *
 * Android media probing service for duration lookup and candidate cover extraction,
 * hitting complete cached files offline and forwarding merged default/per-source HTTP headers.
 *
 * @property worker 后台工作线程池管理器。Background worker executor.
 */
@UnstableApi
internal class MediaProbeService(
    private val worker: WorkerExecutor,
) {
    /**
     * 为 [MediaMetadataRetriever] 绑定数据源（优先使用完整本地缓存文件，网络流注入完整 HTTP 头）。
     *
     * Configures [retriever] data source, preferring complete cached files and applying
     * merged `defaultHeaders` + `DEFAULT_USER_AGENT` for HTTP(S) URLs.
     *
     * @param retriever 目标 [MediaMetadataRetriever]。Target retriever instance.
     * @param url 媒体 URL 或本地路径。Media URL or file path.
     * @param appContext 可选 Android 应用上下文。Optional Android context.
     * @param cacheKey 可选 40 位 SHA-1 缓存键。Optional SHA-1 cache key.
     * @param headers 可选单源自定义 HTTP 请求头。Optional per-source HTTP headers.
     */
    fun setDataSourceForUrl(
        retriever: MediaMetadataRetriever,
        url: String,
        appContext: Context?,
        cacheKey: String? = null,
        headers: Map<String, String>? = null,
    ) {
        if (appContext != null && !cacheKey.isNullOrBlank()) {
            val cachedFile =
                AndroidMediaCacheManager.resolveCompleteCachedFile(appContext, cacheKey)
            if (cachedFile != null) {
                retriever.setDataSource(cachedFile.absolutePath)
                return
            }
        }
        val uri = url.toUri()
        when (uri.scheme?.lowercase()) {
            "file" -> {
                if (appContext != null) retriever.setDataSource(appContext, uri)
                else retriever.setDataSource(uri.path ?: url)
            }

            "http", "https" -> {
                // Bug #10 fix: always forward merged defaultHeaders + DEFAULT_USER_AGENT.
                val merged = HttpRangeUtils.mergeHeaders(
                    AndroidMediaCacheManager.currentConfig().defaultHeaders,
                    headers,
                )
                retriever.setDataSource(url, HashMap(merged))
            }

            "content" -> {
                if (appContext != null) retriever.setDataSource(appContext, uri)
                else retriever.setDataSource(url, HashMap())
            }

            else -> retriever.setDataSource(url)
        }
    }

    /**
     * 不起播探测媒体总时长（单位毫秒，受 `request.timeoutMs` 超时限制）。
     *
     * Probes total media duration in milliseconds within `request.timeoutMs`.
     *
     * @param request Pigeon 时长探测请求。Duration probe request.
     * @param appContext 可选 Android 应用上下文。Optional Android context.
     * @return 探测成功返回正毫秒时长，失败或超时返回 `null`。Duration in ms or `null`.
     */
    suspend fun getDuration(request: DurationProbeRequest, appContext: Context?): Long? {
        val url = request.url
        if (url.isEmpty()) return null
        val timeoutMs = request.timeoutMs.coerceAtLeast(1L)
        val future = worker.submit {
            val retriever = MediaMetadataRetriever()
            try {
                setDataSourceForUrl(retriever, url, appContext, request.cacheKey, request.headers)
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                    ?.toLongOrNull()
            } finally {
                try {
                    retriever.release()
                } catch (_: Throwable) {
                }
            }
        }
        return try {
            worker.runOffMainThread {
                future.get(timeoutMs, TimeUnit.MILLISECONDS)
            }?.takeIf { it > 0L }
        } catch (_: TimeoutException) {
            future.cancel(true)
            null
        } catch (e: CancellationException) {
            future.cancel(true)
            throw e
        } catch (_: Throwable) {
            null
        }
    }

    /**
     * 不起播抽取非黑候选封面帧并按 Rec.601 平均亮度降序返回。
     *
     * Extracts non-black candidate cover frames sorted by descending Rec.601 brightness.
     *
     * @param request Pigeon 封面抽帧请求。Cover extraction request.
     * @param appContext 可选 Android 应用上下文。Optional Android context.
     * @return 按亮度降序排列的 [CoverFrameData] 列表。Sorted list of [CoverFrameData].
     */
    suspend fun extractCovers(
        request: CoverExtractRequest,
        appContext: Context?,
    ): List<CoverFrameData> {
        val url = request.url
        if (url.isEmpty()) return emptyList()
        val count = request.count.toInt().coerceAtLeast(0)
        val candidates = request.candidates.toInt().coerceAtLeast(count)
        if (count == 0 || candidates == 0) return emptyList()

        return worker.runOffMainThread {
            val frames = ArrayList<CoverFrameData>()
            val retriever = MediaMetadataRetriever()
            try {
                setDataSourceForUrl(retriever, url, appContext, request.cacheKey, request.headers)
                val durMs = retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                    ?.toLongOrNull() ?: 0L
                if (durMs <= 0L) return@runOffMainThread emptyList()

                val dir = File(
                    request.outputDir.ifEmpty { appContext?.cacheDir?.absolutePath ?: "/tmp" }
                )
                if (!dir.exists()) dir.mkdirs()

                val lower = (durMs * 0.05).toLong()
                val upper = (durMs * 0.95).toLong()
                val span = (upper - lower).coerceAtLeast(1L)
                for (i in 0 until candidates) {
                    if (Thread.currentThread().isInterrupted) break
                    val t = lower + (span * (i + 0.5) / candidates).toLong()
                    var bmp: Bitmap? = null
                    try {
                        val decoded = BitmapUtils.decodeScaledCoverFrame(retriever, t * 1000L)
                            ?: continue
                        bmp = BitmapUtils.ensureSoftwareBitmap(decoded)
                        val brightness = BitmapUtils.averageBrightness(bmp)
                        if (brightness < request.minBrightness) {
                            continue
                        }
                        val outFile = File(dir, "cover-${abs(url.hashCode())}-$t.png")
                        FileOutputStream(outFile).use { fos ->
                            bmp.compress(Bitmap.CompressFormat.PNG, 100, fos)
                        }
                        frames.add(
                            CoverFrameData(
                                path = outFile.absolutePath,
                                positionMs = t,
                                brightness = brightness,
                            )
                        )
                    } catch (_: OutOfMemoryError) {
                    } catch (_: Throwable) {
                    } finally {
                        if (bmp != null && !bmp.isRecycled) {
                            bmp.recycle()
                        }
                    }
                }
                BitmapUtils.trimCoverCache(dir)
                frames.sortByDescending { it.brightness }
                frames.take(count)
            } catch (e: CancellationException) {
                throw e
            } catch (_: OutOfMemoryError) {
                emptyList()
            } catch (_: Throwable) {
                emptyList()
            } finally {
                try {
                    retriever.release()
                } catch (_: Throwable) {
                }
            }
        }
    }
}
