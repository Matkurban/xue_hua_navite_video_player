package com.kurban.xue_hua_navite_video_player.player

import android.app.Activity
import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.media3.cast.CastPlayer
import androidx.media3.cast.RemoteCastPlayer
import androidx.media3.common.AudioAttributes
import androidx.media3.common.C
import androidx.media3.common.MediaItem
import androidx.media3.common.PlaybackException
import androidx.media3.common.Player
import androidx.media3.common.Timeline
import androidx.media3.common.VideoSize
import androidx.media3.common.util.UnstableApi
import androidx.media3.exoplayer.ExoPlayer
import androidx.media3.exoplayer.source.DefaultMediaSourceFactory
import androidx.media3.ui.AspectRatioFrameLayout
import androidx.media3.ui.PlayerView
import com.kurban.xue_hua_navite_video_player.FlutterError
import com.kurban.xue_hua_navite_video_player.NativeAspectRatioMode
import com.kurban.xue_hua_navite_video_player.NativeCastState
import com.kurban.xue_hua_navite_video_player.NativePlayerEventType
import com.kurban.xue_hua_navite_video_player.OpenMediaRequest
import com.kurban.xue_hua_navite_video_player.PlayerEventData
import com.kurban.xue_hua_navite_video_player.cache.AndroidMediaCacheManager
import com.kurban.xue_hua_navite_video_player.cast.CastSessionController
import com.kurban.xue_hua_navite_video_player.platform.WorkerExecutor
import com.kurban.xue_hua_navite_video_player.probe.SnapshotInput
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/**
 * Android ExoPlayer 播放核心控制器（统一协调本地 ExoPlayer、Google Cast 接力、进度轮询与视图绑定）。
 *
 * Android ExoPlayer core controller managing local ExoPlayer lifecycle, Google Cast
 * handoff via [CastSessionController], 100ms (10Hz) position polling, and [PlayerView] attachment.
 *
 * @property eventDispatcher FIFO 播放器事件分发器。FIFO player event dispatcher.
 * @property worker 后台工作线程池管理器。Background worker executor.
 */
@UnstableApi
internal class ExoPlayerController(
    private val eventDispatcher: PlayerEventDispatcher,
    private val worker: WorkerExecutor,
) {
    private val mainHandler by lazy { Handler(Looper.getMainLooper()) }
    private var exoPlayer: ExoPlayer? = null
    private var activePlayer: Player? = null
    private var playerView: PlayerView? = null
    private var resizeMode: Int = AspectRatioFrameLayout.RESIZE_MODE_FIT
    private var currentUrl: String? = null
    private var currentCastUrl: String? = null
    private var currentCacheKey: String? = null
    private var currentHeaders: Map<String, String>? = null
    private var lastReportedDuration: Long = -1L
    private var lastReportedBuffered: Long = -1L
    private var isPollingPosition: Boolean = false

    private val exoPlayerListener: Player.Listener = createPlayerListener { exoPlayer }
    private val castPlayerListener: Player.Listener =
        createPlayerListener { castController.castPlayer }

    private val castController: CastSessionController = CastSessionController(
        onCastStateChanged = { state, deviceName ->
            eventDispatcher.emitEvent(
                PlayerEventData(
                    kind = NativePlayerEventType.CAST_STATE,
                    castState = state,
                    castDeviceName = deviceName?.takeIf { it.isNotBlank() },
                )
            )
        },
        onSessionAvailable = { remote -> handleCastAvailable(remote) },
        onSessionUnavailable = { remote -> handleCastUnavailable(remote) },
        castPlayerListener = castPlayerListener,
    )

    /**
     * 绑定原生 [PlayerView] 并同步当前画面填充模式与播放器实例。
     *
     * Attaches a [PlayerView] and binds it to the active local [ExoPlayer].
     *
     * @param view 待绑定的 Media3 [PlayerView]。[PlayerView] to attach.
     */
    fun attachPlayerView(view: PlayerView) {
        playerView = view
        view.resizeMode = resizeMode
        view.player = exoPlayer
    }

    /**
     * 解绑原生 [PlayerView]。
     *
     * Detaches [view] if it is the currently bound [PlayerView].
     *
     * @param view 待解绑的 Media3 [PlayerView]。[PlayerView] to detach.
     */
    fun detachPlayerView(view: PlayerView) {
        if (playerView === view) {
            playerView = null
        }
    }

    /**
     * 宿主页面退入后台时暂停本地播放（无线投屏进行中则保持远程继续播放）。
     *
     * Pauses local playback when the host Activity stops, while keeping remote casting alive.
     */
    fun onHostStop() {
        val cast = castController.castPlayer
        if (activePlayer === cast && cast != null) return
        stopPositionPolling()
        val player = exoPlayer ?: return
        if (player.isPlaying) {
            player.pause()
        }
    }

    /**
     * 异步初始化本地 [ExoPlayer] 与 Google Cast 支持。
     *
     * Creates and configures [ExoPlayer] with [OddDimensionCodecFactory] and
     * initializes Google Cast support.
     *
     * @param appContext Android 应用上下文。Android application context.
     * @param isStillValid 检查当前引擎代际是否有效的回调。Engine generation check.
     */
    suspend fun create(appContext: Context, isStillValid: () -> Boolean) {
        val dataSourceFactory = worker.runOffMainThread {
            AndroidMediaCacheManager.buildDataSourceFactory(appContext)
        }

        withContext(Dispatchers.Main.immediate) {
            if (!isStillValid()) {
                throw FlutterError(
                    code = "CANCELLED",
                    message = "Engine detached before player creation completed",
                )
            }
            release()

            val renderersFactory = OddDimensionCodecFactory(appContext)
            val mediaSourceFactory = DefaultMediaSourceFactory(dataSourceFactory)
            val player = ExoPlayer.Builder(appContext)
                .setRenderersFactory(renderersFactory)
                .setMediaSourceFactory(mediaSourceFactory)
                .build()

            player.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(C.USAGE_MEDIA)
                    .setContentType(C.AUDIO_CONTENT_TYPE_MOVIE)
                    .build(),
                true,
            )
            player.addListener(exoPlayerListener)
            exoPlayer = player
            activePlayer = player
            playerView?.player = player
            playerView?.resizeMode = resizeMode

            castController.initialize(appContext, worker.getExecutor()) {
                isStillValid() && exoPlayer != null
            }
        }
    }

    /**
     * 打开 [request] 指定的媒体资源（自动按 URL 路由渐进式分片缓存或 HLS `SimpleCache`）。
     *
     * Opens the media described by [request] on local [ExoPlayer] and active [CastPlayer].
     *
     * @param request Pigeon 打开媒体请求。Incoming [OpenMediaRequest].
     * @param appContext 可选 Android 应用上下文。Optional Android context.
     * @param isGenerationValid 检查当前打开代际是否未被新请求抢占的回调。Open-generation check.
     */
    suspend fun open(
        request: OpenMediaRequest,
        appContext: Context?,
        isGenerationValid: () -> Boolean,
    ) {
        val url = request.url
        if (url.isEmpty()) {
            throw FlutterError(code = "INVALID_ARG", message = "url is required")
        }
        withContext(Dispatchers.Main.immediate) {
            if (exoPlayer == null) {
                throw FlutterError(code = "NO_PLAYER", message = "Player not initialized")
            }
        }

        val headers = normalizeHeaders(request.headers)
        val dsFactory = appContext?.let { ctx ->
            worker.runOffMainThread {
                AndroidMediaCacheManager.buildDataSourceFactory(
                    context = ctx,
                    url = url,
                    headers = headers,
                    enableCacheOverride = request.enableCache,
                )
            }
        }

        withContext(Dispatchers.Main.immediate) {
            if (!isGenerationValid()) return@withContext
            val local = exoPlayer ?: throw FlutterError(
                code = "NO_PLAYER",
                message = "Player not initialized",
            )
            val cacheKey = request.cacheKey
            val previousKey = currentCacheKey
            if (!previousKey.isNullOrBlank() && previousKey != cacheKey) {
                AndroidMediaCacheManager.cancelPlaybackPrefetches(previousKey)
            }

            lastReportedDuration = -1L
            lastReportedBuffered = -1L
            currentUrl = url
            currentCastUrl = request.castUrl
            currentCacheKey = cacheKey
            currentHeaders = headers

            val mediaItem = MediaItem.Builder()
                .setUri(url)
                .apply {
                    if (!cacheKey.isNullOrBlank()) {
                        setCustomCacheKey(cacheKey)
                    }
                }
                .build()

            if (dsFactory != null) {
                val mediaSource = DefaultMediaSourceFactory(dsFactory).createMediaSource(mediaItem)
                local.setMediaSource(mediaSource)
            } else {
                local.setMediaItem(mediaItem)
            }
            local.playWhenReady = false
            local.prepare()

            val remote = castController.castPlayer
            if (activePlayer === remote && remote != null) {
                val targetUrl = currentCastUrl ?: url
                remote.setMediaItem(CastSessionController.buildCastMediaItem(targetUrl))
                remote.playWhenReady = false
                remote.prepare()
            }
        }
    }

    /**
     * 开始或恢复播放；若已播完则自动从 `0` 重新起播。
     *
     * Starts or resumes playback, rewinding to `0` if currently ended.
     */
    fun play() {
        val player = requirePlayer()
        if (player.playbackState == Player.STATE_ENDED) {
            player.seekTo(0)
        }
        player.play()
    }

    /**
     * 暂停播放。
     *
     * Pauses playback on the active player.
     */
    fun pause() {
        requirePlayer().pause()
    }

    /**
     * 跳转到指定毫秒位置 [positionMs]（实际落点由 [Player.Listener.onPositionDiscontinuity] 与 100ms 轮询回报）。
     *
     * Seeks to [positionMs] milliseconds; actual landed position is reported via
     * [Player.Listener.onPositionDiscontinuity] and 100ms polling.
     *
     * @param positionMs 目标毫秒位置。Target seek position in milliseconds.
     */
    fun seek(positionMs: Long) {
        requirePlayer().seekTo(positionMs)
    }

    /**
     * 设置输出音量 [volume]（钳制在 `0.0..1.0`）。
     *
     * Sets audio volume clamped to `0.0..1.0`.
     *
     * @param volume 目标音量值。Target volume (`0.0..1.0`).
     */
    fun setVolume(volume: Double) {
        val player = requirePlayer()
        val clamped = volume.toFloat().coerceIn(0f, 1f)
        exoPlayer?.volume = clamped
        try {
            player.volume = clamped
        } catch (_: Throwable) {
        }
    }

    /**
     * 设置播放倍速 [speed]。
     *
     * Sets playback rate multiplier [speed].
     *
     * @param speed 目标播放倍速。Target playback speed.
     */
    fun setSpeed(speed: Double) {
        val player = requirePlayer()
        val playbackSpeed = speed.toFloat()
        exoPlayer?.setPlaybackSpeed(playbackSpeed)
        try {
            player.setPlaybackSpeed(playbackSpeed)
        } catch (_: Throwable) {
        }
    }

    /**
     * 设置视频画面填充适应模式 [mode]。
     *
     * Sets video scaling mode [mode] on the attached [PlayerView].
     *
     * @param mode 目标适应模式。Target [NativeAspectRatioMode].
     */
    fun setAspectRatioMode(mode: NativeAspectRatioMode) {
        resizeMode = when (mode) {
            NativeAspectRatioMode.FILL -> AspectRatioFrameLayout.RESIZE_MODE_ZOOM
            NativeAspectRatioMode.STRETCH -> AspectRatioFrameLayout.RESIZE_MODE_FILL
            NativeAspectRatioMode.FIT -> AspectRatioFrameLayout.RESIZE_MODE_FIT
        }
        playerView?.resizeMode = resizeMode
    }

    /**
     * 唤起 Google Cast 设备选择对话框。
     *
     * Shows the Google Cast route picker dialog for [activity].
     *
     * @param activity 当前前景 [Activity]。Current foreground [Activity].
     */
    fun showCastPicker(activity: Activity?) {
        castController.showCastPicker(activity)
    }

    /**
     * 停止当前 Google Cast 投屏会话。
     *
     * Stops the active Google Cast session.
     */
    fun stopCasting() {
        castController.stopCasting()
    }

    /**
     * 在主线程上采集当前截图所需的上下文快照（Surface、播放时间点、URL 与请求头）。
     *
     * Captures the current [SnapshotInput] on the main thread for off-thread snapshot encoding.
     *
     * @return 截图上下文快照 [SnapshotInput]。Captured [SnapshotInput].
     */
    suspend fun captureSnapshotInput(): SnapshotInput = withContext(Dispatchers.Main.immediate) {
        val isRemoteCasting =
            activePlayer === castController.castPlayer && castController.castPlayer != null
        val positionUs = ((activePlayer ?: exoPlayer)?.currentPosition ?: 0L) * 1000L
        val surface = if (isRemoteCasting) null else playerView?.videoSurfaceView
        SnapshotInput(
            surface = surface,
            positionUs = positionUs,
            url = currentUrl,
            cacheKey = currentCacheKey,
            headers = currentHeaders,
        )
    }

    /**
     * 释放 ExoPlayer、CastPlayer、轮询定时器与视图绑定。
     *
     * Releases ExoPlayer, CastPlayer, polling callbacks, and view references.
     */
    fun release() {
        AndroidMediaCacheManager.cancelPlaybackPrefetches(currentCacheKey)
        lastReportedDuration = -1L
        lastReportedBuffered = -1L
        stopPositionPolling()
        playerView?.player = null
        castController.release()
        exoPlayer?.removeListener(exoPlayerListener)
        exoPlayer?.release()
        exoPlayer = null
        activePlayer = null
        currentUrl = null
        currentCastUrl = null
        currentCacheKey = null
        currentHeaders = null
    }

    private fun requirePlayer(): Player {
        return activePlayer ?: exoPlayer ?: throw FlutterError(
            code = "NO_PLAYER",
            message = "Player not initialized",
        )
    }

    private fun handleCastAvailable(remote: RemoteCastPlayer) {
        val local = exoPlayer
        val pos = (local?.currentPosition ?: 0L).coerceAtLeast(0L)
        val wasPlaying = local?.isPlaying == true
        val currentVolume = local?.volume ?: 1f

        local?.pause()
        activePlayer = remote
        eventDispatcher.emitEvent(
            PlayerEventData(
                kind = NativePlayerEventType.CAST_STATE,
                castState = NativeCastState.CONNECTED,
                castDeviceName = castController.currentDeviceName() ?: "Cast Device",
            )
        )

        val targetUrl = currentCastUrl ?: currentUrl
        if (!targetUrl.isNullOrEmpty()) {
            remote.setMediaItem(CastSessionController.buildCastMediaItem(targetUrl), pos)
            remote.volume = currentVolume
            remote.playWhenReady = wasPlaying
            remote.prepare()
        }
    }

    private fun handleCastUnavailable(remote: RemoteCastPlayer?) {
        val local = exoPlayer
        val pos = (remote?.currentPosition ?: 0L).coerceAtLeast(0L)
        stopPositionPolling()
        activePlayer = local
        local?.let { player ->
            player.playWhenReady = false
            player.pause()
            if (pos > 0L) player.seekTo(pos)
        }
        eventDispatcher.emitEvent(
            PlayerEventData(
                kind = NativePlayerEventType.CAST_STATE,
                castState = NativeCastState.NOT_CONNECTED,
            )
        )
        eventDispatcher.emitEvent(
            PlayerEventData(kind = NativePlayerEventType.PLAYING, boolValue = false)
        )
        if (pos > 0L) emitPosition(pos)
    }

    private fun createPlayerListener(playerProvider: () -> Player?): Player.Listener {
        return object : Player.Listener {
            private fun isCurrentActive(): Boolean {
                val p = playerProvider()
                return p != null && p === activePlayer
            }

            override fun onIsPlayingChanged(isPlaying: Boolean) {
                if (!isCurrentActive()) return
                val player = playerProvider() ?: return
                eventDispatcher.emitEvent(
                    PlayerEventData(kind = NativePlayerEventType.PLAYING, boolValue = isPlaying)
                )
                emitPosition(player.currentPosition)
                if (isPlaying) startPositionPolling() else stopPositionPolling()
            }

            override fun onPlaybackStateChanged(playbackState: Int) {
                if (!isCurrentActive()) return
                val player = playerProvider() ?: return
                when (playbackState) {
                    Player.STATE_BUFFERING -> {
                        emitBuffering(true)
                        stopPositionPolling()
                    }

                    Player.STATE_READY -> {
                        emitBuffering(false)
                        checkAndSendDuration(player)
                        checkAndSendBuffered(player)
                        emitPosition(player.currentPosition.coerceAtLeast(0L))
                        if (player.isPlaying) startPositionPolling()
                    }

                    Player.STATE_ENDED -> {
                        stopPositionPolling()
                        emitBuffering(false)
                        player.duration.takeIf { it > 0L }?.let {
                            emitPosition(it)
                            lastReportedBuffered = it
                            emitBuffered(it)
                        }
                        eventDispatcher.emitEvent(
                            PlayerEventData(kind = NativePlayerEventType.COMPLETED)
                        )
                    }

                    Player.STATE_IDLE -> {
                        stopPositionPolling()
                        emitBuffering(false)
                    }
                }
            }

            override fun onIsLoadingChanged(isLoading: Boolean) {
                if (!isCurrentActive()) return
                checkAndSendBuffered(playerProvider())
            }

            override fun onTimelineChanged(timeline: Timeline, reason: Int) {
                if (!isCurrentActive()) return
                checkAndSendDuration(playerProvider())
            }

            override fun onPositionDiscontinuity(
                oldPosition: Player.PositionInfo,
                newPosition: Player.PositionInfo,
                reason: Int,
            ) {
                if (!isCurrentActive()) return
                emitPosition(newPosition.positionMs)
            }

            override fun onPlayerError(error: PlaybackException) {
                if (!isCurrentActive()) return
                stopPositionPolling()
                emitBuffering(false)
                eventDispatcher.emitEvent(
                    PlayerEventData(
                        kind = NativePlayerEventType.ERROR,
                        message = error.message ?: "Unknown playback error",
                    )
                )
            }

            override fun onVideoSizeChanged(videoSize: VideoSize) {
                if (!isCurrentActive()) return
                val rawW = videoSize.width
                val rawH = videoSize.height
                if (rawW <= 0 || rawH <= 0) return
                val par =
                    if (videoSize.pixelWidthHeightRatio > 0f) videoSize.pixelWidthHeightRatio else 1f
                val displayW = (rawW * par).toInt().coerceAtLeast(1)
                val rotationDegrees = exoPlayer?.videoFormat?.rotationDegrees ?: 0
                eventDispatcher.emitEvent(
                    PlayerEventData(
                        kind = NativePlayerEventType.VIDEO_SIZE,
                        width = displayW.toDouble(),
                        height = rawH.toDouble(),
                        rotationDegrees = rotationDegrees.toLong(),
                    )
                )
            }
        }
    }

    private fun checkAndSendDuration(sourcePlayer: Player?) {
        val player = sourcePlayer ?: activePlayer ?: return
        if (player !== activePlayer) return
        val dur = player.duration
        if (dur != C.TIME_UNSET && dur > 0L && dur != lastReportedDuration) {
            lastReportedDuration = dur
            eventDispatcher.emitEvent(
                PlayerEventData(kind = NativePlayerEventType.DURATION, intValue = dur)
            )
        }
    }

    private fun checkAndSendBuffered(sourcePlayer: Player?) {
        val player = sourcePlayer ?: activePlayer ?: return
        if (player !== activePlayer) return
        val buffered = player.bufferedPosition.coerceAtLeast(0L)
        if (buffered != lastReportedBuffered) {
            lastReportedBuffered = buffered
            emitBuffered(buffered)
        }
    }

    private fun emitPosition(positionMs: Long) {
        eventDispatcher.emitEvent(
            PlayerEventData(kind = NativePlayerEventType.POSITION, intValue = positionMs)
        )
    }

    private fun emitBuffered(bufferedMs: Long) {
        eventDispatcher.emitEvent(
            PlayerEventData(kind = NativePlayerEventType.BUFFERED, intValue = bufferedMs)
        )
    }

    private fun emitBuffering(buffering: Boolean) {
        eventDispatcher.emitEvent(
            PlayerEventData(kind = NativePlayerEventType.BUFFERING, boolValue = buffering)
        )
    }

    private val positionRunnable = object : Runnable {
        override fun run() {
            val player = activePlayer
            if (player != null && player.isPlaying) {
                emitPosition(player.currentPosition)
                checkAndSendBuffered(player)
                mainHandler.postDelayed(this, 100L)
            } else {
                isPollingPosition = false
            }
        }
    }

    private fun startPositionPolling() {
        if (!isPollingPosition) {
            isPollingPosition = true
            mainHandler.removeCallbacks(positionRunnable)
            mainHandler.post(positionRunnable)
        }
    }

    private fun stopPositionPolling() {
        if (!isPollingPosition) return
        isPollingPosition = false
        mainHandler.removeCallbacks(positionRunnable)
    }

    private fun normalizeHeaders(raw: Map<String, String>?): Map<String, String>? {
        if (raw.isNullOrEmpty()) return null
        val out = HashMap<String, String>()
        for ((k, v) in raw) {
            val key = k.trim()
            if (key.isNotEmpty()) out[key] = v
        }
        return out.takeIf { it.isNotEmpty() }
    }
}
