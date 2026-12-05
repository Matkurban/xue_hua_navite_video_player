package com.kurban.xue_hua_navite_video_player.probe

import android.content.Context
import android.media.MediaMetadataRetriever
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import android.view.SurfaceView
import android.view.TextureView
import android.view.View
import androidx.core.graphics.createBitmap
import androidx.media3.common.util.UnstableApi
import com.kurban.xue_hua_navite_video_player.FlutterError
import com.kurban.xue_hua_navite_video_player.SnapshotData
import com.kurban.xue_hua_navite_video_player.platform.WorkerExecutor
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

/**
 * 视频截图采集上下文快照。
 *
 * Captured context needed to take a video frame snapshot safely off the UI thread.
 *
 * @property surface 当前视频渲染视图（`TextureView` 或 `SurfaceView`，投屏时为 `null`）。Video surface view.
 * @property positionUs 当前播放位置（微秒）。Current playback position in microseconds.
 * @property url 当前加载的媒体 URL。Currently loaded media URL.
 * @property cacheKey 可选缓存键。Optional cache key.
 * @property headers 可选自定义 HTTP 请求头。Optional custom HTTP headers.
 */
internal data class SnapshotInput(
    val surface: View?,
    val positionUs: Long,
    val url: String?,
    val cacheKey: String?,
    val headers: Map<String, String>?,
)

/**
 * Android 播放画面截图服务：优先使用 `TextureView.bitmap` / `SurfaceView` `PixelCopy`，
 * 失败或无线投屏状态下自动回退至 `MediaMetadataRetriever` 精确抽帧。
 *
 * Android video snapshot service supporting `TextureView`, `SurfaceView` (`PixelCopy`),
 * and `MediaMetadataRetriever` fallback.
 *
 * @property worker 后台工作线程池管理器。Background worker executor.
 * @property probeService 媒体探测数据源绑定服务。Media probe service for retriever fallback.
 */
@UnstableApi
internal class SnapshotService(
    private val worker: WorkerExecutor,
    private val probeService: MediaProbeService,
) {
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }

    /**
     * 执行视频画面截图并返回 PNG 编码的 [SnapshotData]。
     *
     * Captures the current playback frame as PNG-encoded [SnapshotData].
     *
     * @param input 截图上下文快照。Captured [SnapshotInput].
     * @param appContext 可选 Android 应用上下文。Optional Android context.
     * @param isValid 检查当前引擎代际是否仍有效的回调。Callback validating engine generation.
     * @return PNG 编码的 [SnapshotData]。PNG-encoded [SnapshotData].
     */
    suspend fun takeSnapshot(
        input: SnapshotInput,
        appContext: Context?,
        isValid: () -> Boolean,
    ): SnapshotData {
        when (val surface = input.surface) {
            is TextureView -> {
                val bmp = withContext(Dispatchers.Main.immediate) { surface.bitmap }
                if (bmp != null) {
                    val bytes = worker.runOffMainThread {
                        BitmapUtils.compressPngAndRecycle(BitmapUtils.ensureSoftwareBitmap(bmp))
                    }
                    return SnapshotData(bytes = bytes)
                }
            }

            is SurfaceView -> {
                val bytes = captureSurfaceView(surface, isValid)
                if (bytes != null) {
                    return SnapshotData(bytes = bytes)
                }
            }
        }

        val url = input.url ?: throw FlutterError(
            code = "NO_MEDIA",
            message = "No media loaded",
        )
        val bytes = worker.runOffMainThread {
            val retriever = MediaMetadataRetriever()
            try {
                probeService.setDataSourceForUrl(
                    retriever,
                    url,
                    appContext,
                    input.cacheKey,
                    input.headers,
                )
                val rawBmp = retriever.getFrameAtTime(
                    input.positionUs,
                    MediaMetadataRetriever.OPTION_CLOSEST,
                ) ?: throw FlutterError(
                    code = "NO_FRAME",
                    message = "Failed to extract frame",
                )
                BitmapUtils.compressPngAndRecycle(BitmapUtils.ensureSoftwareBitmap(rawBmp))
            } catch (error: FlutterError) {
                throw error
            } catch (oom: OutOfMemoryError) {
                throw FlutterError(
                    code = "SNAPSHOT_OOM",
                    message = oom.message ?: "Out of memory while capturing frame",
                )
            } catch (t: Throwable) {
                throw FlutterError(
                    code = "SNAPSHOT_FAIL",
                    message = t.message ?: "snapshot failed",
                )
            } finally {
                try {
                    retriever.release()
                } catch (_: Throwable) {
                }
            }
        }
        return SnapshotData(bytes = bytes)
    }

    private suspend fun captureSurfaceView(
        surface: SurfaceView,
        isValid: () -> Boolean,
    ): ByteArray? {
        val bmp = withContext(Dispatchers.Main.immediate) {
            val w = surface.width
            val h = surface.height
            if (w <= 0 || h <= 0 || surface.holder.surface?.isValid != true) {
                return@withContext null
            }
            val target = createBitmap(w, h)
            val copied = suspendCancellableCoroutine { cont ->
                try {
                    PixelCopy.request(surface, target, { copyResult ->
                        if (!cont.isActive) {
                            target.recycle()
                            return@request
                        }
                        cont.resume(copyResult == PixelCopy.SUCCESS)
                    }, mainHandler)
                } catch (_: Throwable) {
                    if (cont.isActive) {
                        cont.resume(false)
                    } else {
                        target.recycle()
                    }
                }
            }
            if (!copied || !isValid()) {
                target.recycle()
                return@withContext null
            }
            target
        } ?: return null

        return worker.runOffMainThread {
            BitmapUtils.compressPngAndRecycle(BitmapUtils.ensureSoftwareBitmap(bmp))
        }
    }
}
