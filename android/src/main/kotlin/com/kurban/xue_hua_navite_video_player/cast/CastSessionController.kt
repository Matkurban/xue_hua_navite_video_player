package com.kurban.xue_hua_navite_video_player.cast

import android.app.Activity
import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.media3.cast.CastPlayer
import androidx.media3.cast.RemoteCastPlayer
import androidx.media3.cast.SessionAvailabilityListener
import androidx.media3.common.DeviceInfo
import androidx.media3.common.MediaItem
import androidx.media3.common.MediaMetadata
import androidx.media3.common.MimeTypes
import androidx.media3.common.Player
import androidx.media3.common.util.UnstableApi
import com.google.android.gms.cast.framework.CastContext
import com.google.android.gms.cast.framework.CastSession
import com.google.android.gms.cast.framework.SessionManagerListener
import com.kurban.xue_hua_navite_video_player.NativeCastState
import java.util.concurrent.ExecutorService

/**
 * Google Cast 无线投屏会话生命周期管理器。
 *
 * 负责异步初始化 [CastContext]、创建 [CastPlayer]、监听投屏设备连接/断开并在本地 ExoPlayer 与
 * 远程 [CastPlayer] 之间无缝接力进度、音量与播放状态。
 *
 * Google Cast session controller managing [CastContext], [CastPlayer], session
 * listeners, and playback handoff between local ExoPlayer and remote cast receivers.
 *
 * @property onCastStateChanged 投屏状态或设备名变更回调。Callback invoked when cast state changes.
 * @property onSessionAvailable 投屏会话就绪接力回调。Callback invoked when remote cast becomes available.
 * @property onSessionUnavailable 投屏会话断开回切回调。Callback invoked when remote cast disconnects.
 * @property castPlayerListener 绑定到 [CastPlayer] 的通用播放器事件监听器。Player listener attached to [CastPlayer].
 */
@UnstableApi
internal class CastSessionController(
    private val onCastStateChanged: (NativeCastState, String?) -> Unit,
    private val onSessionAvailable: (RemoteCastPlayer) -> Unit,
    private val onSessionUnavailable: (RemoteCastPlayer?) -> Unit,
    private val castPlayerListener: Player.Listener,
) {
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private var castContext: CastContext? = null

    /** 当前活跃的 Media3 [CastPlayer] 实例。Active Media3 [CastPlayer] instance. */
    var castPlayer: RemoteCastPlayer? = null
        private set

    /**
     * 当前是否已连接远程投屏会话。
     *
     * Whether a remote Google Cast session is currently connected.
     */
    val isCastSessionAvailable: Boolean
        get() = castPlayer?.deviceInfo?.playbackType == DeviceInfo.PLAYBACK_TYPE_REMOTE

    /**
     * 异步初始化 [CastContext] 并绑定投屏会话监听器。
     *
     * Initializes [CastContext] asynchronously on [executor] and attaches session listeners.
     *
     * @param context Android 应用上下文。Android application context.
     * @param executor 后台初始化线程池。Background executor service.
     * @param isStillValid 检查当前播放器代际是否依然有效的回调。Generation validity check callback.
     */
    fun initialize(
        context: Context,
        executor: ExecutorService,
        isStillValid: () -> Boolean,
    ) {
        try {
            val task = CastContext.getSharedInstance(context, executor)
            task.addOnSuccessListener { ctx ->
                runOnMain {
                    if (!isStillValid()) return@runOnMain
                    try {
                        castContext = ctx
                        ctx.sessionManager.addSessionManagerListener(
                            sessionManagerListener,
                            CastSession::class.java,
                        )
                        val cp = RemoteCastPlayer.Builder(context).build()
                        cp.addListener(castPlayerListener)
                        cp.setSessionAvailabilityListener(sessionAvailabilityListener)
                        castPlayer = cp
                        if (cp.isCastSessionAvailable) {
                            onCastStateChanged(NativeCastState.CONNECTED, currentDeviceName())
                            onSessionAvailable(cp)
                        } else {
                            onCastStateChanged(NativeCastState.NOT_CONNECTED, null)
                        }
                    } catch (_: Throwable) {
                        onCastStateChanged(NativeCastState.UNAVAILABLE, null)
                    }
                }
            }.addOnFailureListener {
                runOnMain {
                    if (!isStillValid()) return@runOnMain
                    onCastStateChanged(NativeCastState.UNAVAILABLE, null)
                }
            }
        } catch (_: Throwable) {
            onCastStateChanged(NativeCastState.UNAVAILABLE, null)
        }
    }

    /**
     * 获取当前已连接投屏接收器的友好名称。
     *
     * Returns the friendly name of the currently connected cast receiver, if any.
     *
     * @return 投屏设备友好名称，未连接时返回 `null`。Friendly device name or `null`.
     */
    fun currentDeviceName(): String? {
        return try {
            castContext?.sessionManager?.currentCastSession?.castDevice?.friendlyName
        } catch (_: Throwable) {
            null
        }
    }

    /**
     * 展示系统 Google Cast 设备选择器或控制器对话框。
     *
     * Presents the Google Cast route chooser or controller dialog on the main thread.
     *
     * @param activity 当前前景 [Activity]。Current foreground [Activity].
     */
    fun showCastPicker(activity: Activity?) {
        val act = activity ?: return
        val ctx = castContext ?: return
        runOnMain {
            CastDialogHelper.showRouteDialog(act, ctx, isCastSessionAvailable)
        }
    }

    /**
     * 主动断开当前正在进行的 Google Cast 会话。
     *
     * Ends the current Google Cast session if active.
     */
    fun stopCasting() {
        val ctx = castContext ?: return
        runOnMain {
            try {
                ctx.sessionManager.endCurrentSession(true)
            } catch (_: Throwable) {
            }
        }
    }

    /**
     * 释放 [CastPlayer] 与会话监听器资源。
     *
     * Releases [CastPlayer] and detaches all session manager listeners.
     */
    fun release() {
        try {
            castContext?.sessionManager?.removeSessionManagerListener(
                sessionManagerListener,
                CastSession::class.java,
            )
        } catch (_: Throwable) {
        }
        castPlayer?.setSessionAvailabilityListener(null)
        castPlayer?.removeListener(castPlayerListener)
        try {
            castPlayer?.release()
        } catch (_: Throwable) {
        }
        castPlayer = null
        castContext = null
    }

    private val sessionManagerListener = object : SessionManagerListener<CastSession> {
        override fun onSessionStarting(session: CastSession) {
            onCastStateChanged(NativeCastState.CONNECTING, session.castDevice?.friendlyName)
        }

        override fun onSessionStarted(session: CastSession, sessionId: String) {
            onCastStateChanged(NativeCastState.CONNECTED, session.castDevice?.friendlyName)
        }

        override fun onSessionStartFailed(session: CastSession, error: Int) {
            onCastStateChanged(NativeCastState.NOT_CONNECTED, null)
        }

        override fun onSessionEnding(session: CastSession) {
            onCastStateChanged(NativeCastState.DISCONNECTING, session.castDevice?.friendlyName)
        }

        override fun onSessionEnded(session: CastSession, error: Int) {
            onCastStateChanged(NativeCastState.NOT_CONNECTED, null)
        }

        override fun onSessionResuming(session: CastSession, sessionId: String) {
            onCastStateChanged(NativeCastState.CONNECTING, session.castDevice?.friendlyName)
        }

        override fun onSessionResumed(session: CastSession, wasSuspended: Boolean) {
            onCastStateChanged(NativeCastState.CONNECTED, session.castDevice?.friendlyName)
        }

        override fun onSessionResumeFailed(session: CastSession, error: Int) {
            onCastStateChanged(NativeCastState.NOT_CONNECTED, null)
        }

        override fun onSessionSuspended(session: CastSession, reason: Int) {}
    }

    private val sessionAvailabilityListener = object : SessionAvailabilityListener {
        override fun onCastSessionAvailable() {
            val remote = castPlayer ?: return
            onSessionAvailable(remote)
        }

        override fun onCastSessionUnavailable() {
            onSessionUnavailable(castPlayer)
        }
    }

    private inline fun runOnMain(crossinline block: () -> Unit) {
        if (Looper.myLooper() == Looper.getMainLooper()) {
            block()
        } else {
            mainHandler.post { block() }
        }
    }

    /**
     * 伴生对象：提供面向 Google Cast 接收端的 [MediaItem] 构建方法。
     *
     * Companion object providing Cast-compatible [MediaItem] builders.
     */
    companion object {
        /**
         * 根据媒体 URL 推断 MIME 类型并构建适用于 [CastPlayer] 的 [MediaItem]。
         *
         * Builds a [MediaItem] with inferred MIME type suitable for [CastPlayer].
         *
         * @param url 远程媒体 URL。Remote media URL.
         * @return 构建完成的 [MediaItem]。Configured [MediaItem].
         */
        fun buildCastMediaItem(url: String): MediaItem {
            val lower = url.lowercase()
            val mimeType = when {
                lower.contains(".m3u8") -> MimeTypes.APPLICATION_M3U8
                lower.contains(".mpd") -> MimeTypes.APPLICATION_MPD
                lower.contains(".webm") -> MimeTypes.VIDEO_WEBM
                lower.contains(".mkv") -> MimeTypes.VIDEO_MATROSKA
                lower.contains(".mp3") -> MimeTypes.AUDIO_MPEG
                lower.contains(".aac") || lower.contains(".m4a") -> MimeTypes.AUDIO_AAC
                else -> MimeTypes.VIDEO_MP4
            }
            return MediaItem.Builder()
                .setUri(url)
                .setMimeType(mimeType)
                .setMediaMetadata(
                    MediaMetadata.Builder()
                        .setMediaType(MediaMetadata.MEDIA_TYPE_MOVIE)
                        .build()
                )
                .build()
        }
    }
}
