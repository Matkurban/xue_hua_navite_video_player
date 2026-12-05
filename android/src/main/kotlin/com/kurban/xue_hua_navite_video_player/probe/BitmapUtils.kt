package com.kurban.xue_hua_navite_video_player.probe

import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.os.Build
import androidx.core.graphics.scale
import java.io.ByteArrayOutputStream
import java.io.File

/**
 * Android 位图解码缩放、软件位图转换、Rec.601 亮度计算与 PNG 编码工具集。
 *
 * Utility helpers for scaled frame decoding, hardware-to-software bitmap conversion,
 * Rec.601 average brightness calculation, PNG encoding, and cover cache trimming.
 */
internal object BitmapUtils {
    /**
     * 从 [MediaMetadataRetriever] 抽取关键帧并按 1280×720 最大分辨率缩放，避免 4K 解码 OOM。
     *
     * Extracts a sync frame at [timeUs] scaled within 1280×720 to prevent 4K OOM.
     *
     * @param retriever 已设置数据源的 [MediaMetadataRetriever]。Configured retriever.
     * @param timeUs 采样时间戳（微秒）。Sample timestamp in microseconds.
     * @return 解码缩放后的 [Bitmap]，失败返回 `null`。Decoded [Bitmap] or `null`.
     */
    fun decodeScaledCoverFrame(retriever: MediaMetadataRetriever, timeUs: Long): Bitmap? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O_MR1) {
            return retriever.getScaledFrameAtTime(
                timeUs,
                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
                1280,
                720,
            )
        }
        val raw = retriever.getFrameAtTime(
            timeUs,
            MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
        ) ?: return null
        val maxW = 1280
        val maxH = 720
        if (raw.width <= maxW && raw.height <= maxH) {
            return raw
        }
        val scale = minOf(maxW.toFloat() / raw.width, maxH.toFloat() / raw.height)
        val targetW = (raw.width * scale).toInt().coerceAtLeast(1)
        val targetH = (raw.height * scale).toInt().coerceAtLeast(1)
        val scaled = raw.scale(targetW, targetH, true)
        if (scaled !== raw && !raw.isRecycled) {
            raw.recycle()
        }
        return scaled
    }

    /**
     * 若位图为 `HARDWARE` 配置则转换为可读取像素的软件 `ARGB_8888` 位图并回收原图。
     *
     * Converts a `HARDWARE` bitmap to a software `ARGB_8888` bitmap when needed.
     *
     * @param bmp 输入位图。Input [Bitmap].
     * @return 可安全访问像素的软件 [Bitmap]。Software-backed [Bitmap].
     */
    fun ensureSoftwareBitmap(bmp: Bitmap): Bitmap {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
            bmp.config == Bitmap.Config.HARDWARE
        ) {
            val copy = bmp.copy(Bitmap.Config.ARGB_8888, false)
            if (!bmp.isRecycled) {
                bmp.recycle()
            }
            if (copy != null) {
                return copy
            }
        }
        return bmp
    }

    /**
     * 将位图同步压缩为无损 PNG 字节数组并回收输入位图。
     *
     * Synchronously encodes [bmp] as PNG bytes and recycles [bmp] in `finally`.
     *
     * @param bmp 待编码的软件位图。Software [Bitmap] to compress.
     * @return PNG 编码后的字节数组。PNG-encoded byte array.
     */
    fun compressPngAndRecycle(bmp: Bitmap): ByteArray {
        val baos = ByteArrayOutputStream()
        try {
            bmp.compress(Bitmap.CompressFormat.PNG, 100, baos)
            return baos.toByteArray()
        } finally {
            if (!bmp.isRecycled) {
                bmp.recycle()
            }
        }
    }

    /**
     * 将位图降采样至 64×64 后按 Rec.601 亮度公式计算画面平均亮度（`0.0..1.0`）。
     *
     * Computes average Rec.601 luminance (`0.0..1.0`) by downsampling [bmp] to 64×64.
     *
     * @param bmp 待分析的软件位图。Software [Bitmap] to inspect.
     * @return 平均亮度值（`0.0..1.0`）。Average brightness in `0.0..1.0`.
     */
    fun averageBrightness(bmp: Bitmap): Double {
        val w = 64
        val h = 64
        val scaled = bmp.scale(w, h, false)
        val pixels = IntArray(w * h)
        scaled.getPixels(pixels, 0, w, 0, 0, w, h)
        var total = 0.0
        for (p in pixels) {
            val r = ((p shr 16) and 0xff) / 255.0
            val g = ((p shr 8) and 0xff) / 255.0
            val b = (p and 0xff) / 255.0
            total += 0.299 * r + 0.587 * g + 0.114 * b
        }
        if (scaled != bmp && !scaled.isRecycled) {
            scaled.recycle()
        }
        return total / pixels.size
    }

    /**
     * 修剪封面图输出目录，仅保留最近修改的 [keep] 张封面 PNG 文件。
     *
     * Trims extracted cover PNG files in [dir], keeping at most [keep] newest files.
     *
     * @param dir 封面图输出目录。Cover output directory.
     * @param keep 允许保留的最大封面图数量，默认 `40`。Max files to retain (default `40`).
     */
    fun trimCoverCache(dir: File, keep: Int = 40) {
        val files = dir.listFiles { f ->
            f.isFile && f.name.startsWith("cover-") && f.name.endsWith(".png")
        } ?: return
        if (files.size <= keep) return
        files.sortedBy { it.lastModified() }
            .take(files.size - keep)
            .forEach { it.delete() }
    }
}
