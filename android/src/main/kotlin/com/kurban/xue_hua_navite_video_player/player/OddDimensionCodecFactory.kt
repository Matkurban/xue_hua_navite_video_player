package com.kurban.xue_hua_navite_video_player.player

import android.content.Context
import android.media.MediaFormat
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.DefaultRenderersFactory
import androidx.media3.exoplayer.mediacodec.DefaultMediaCodecAdapterFactory
import androidx.media3.exoplayer.mediacodec.MediaCodecAdapter

/**
 * 奇数分辨率偶数对齐的自定义 Media3 [DefaultRenderersFactory]。
 *
 * 在将 [MediaFormat] 传入硬件 `MediaCodec` 之前，自动将奇数的宽/高向上对齐为偶数并开启解码器回退，
 * 避免部分 Android 芯片硬件解码器对奇数尺寸视频出现绿边、花屏或配置失败。
 *
 * Custom Media3 [DefaultRenderersFactory] aligning odd video dimensions to even values
 * prior to `MediaCodec` configuration to prevent hardware-decoder green stripes or failures.
 *
 * @param context Android 应用上下文。Android application context.
 */
@UnstableApi
internal class OddDimensionCodecFactory(context: Context) : DefaultRenderersFactory(context) {
    private val defaultAdapterFactory = DefaultMediaCodecAdapterFactory(context)

    init {
        setEnableDecoderFallback(true)
    }

    /**
     * 返回自动执行奇数宽高偶数对齐的 [MediaCodecAdapter.Factory]。
     *
     * Returns a [MediaCodecAdapter.Factory] that rounds odd width/height values up to even integers.
     *
     * @return 包装后的 [MediaCodecAdapter.Factory]。Wrapped codec adapter factory.
     */
    override fun getCodecAdapterFactory(): MediaCodecAdapter.Factory {
        return MediaCodecAdapter.Factory { configuration ->
            val mediaFormat = configuration.mediaFormat

            fun makeEven(key: String) {
                if (mediaFormat.containsKey(key)) {
                    val value = mediaFormat.getInteger(key)
                    if (value % 2 != 0) {
                        mediaFormat.setInteger(key, value + 1)
                    }
                }
            }

            makeEven(MediaFormat.KEY_WIDTH)
            makeEven(MediaFormat.KEY_MAX_WIDTH)
            makeEven(MediaFormat.KEY_HEIGHT)
            makeEven(MediaFormat.KEY_MAX_HEIGHT)

            defaultAdapterFactory.createAdapter(configuration)
        }
    }
}
