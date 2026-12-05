package com.kurban.xue_hua_navite_video_player

import android.app.Activity
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.PlayerView
import com.kurban.xue_hua_navite_video_player.cache.AndroidMediaCacheManager
import com.kurban.xue_hua_navite_video_player.orientation.OrientationPlugin
import com.kurban.xue_hua_navite_video_player.platform.BrightnessController
import com.kurban.xue_hua_navite_video_player.platform.WorkerExecutor
import com.kurban.xue_hua_navite_video_player.player.ExoPlayerController
import com.kurban.xue_hua_navite_video_player.player.PLAYER_PLATFORM_VIEW_TYPE
import com.kurban.xue_hua_navite_video_player.player.PlayerEventDispatcher
import com.kurban.xue_hua_navite_video_player.player.PlayerPlatformViewFactory
import com.kurban.xue_hua_navite_video_player.probe.MediaProbeService
import com.kurban.xue_hua_navite_video_player.probe.SnapshotService
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import kotlin.coroutines.resume
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

/**
 * Android 端插件主协调入口类：实现 [FlutterPlugin]、[PlayerHostApi]、[ActivityAware] 与
 * [DefaultLifecycleObserver]，将播放、缓存、投屏、探测、亮度与方向能力委托给各模块化子控制器。
 *
 * Thin Android plugin coordinator implementing [FlutterPlugin], [PlayerHostApi],
 * [ActivityAware], and [DefaultLifecycleObserver], delegating responsibilities to
 * modular controllers under `cache/`, `player/`, `cast/`, `probe/`, `platform/`, and `orientation/`.
 */
@UnstableApi
class XueHuaNaviteVideoPlayerPlugin :
    FlutterPlugin,
    PlayerHostApi,
    ActivityAware,
    DefaultLifecycleObserver {

    private val worker = WorkerExecutor()
    private val eventDispatcher = PlayerEventDispatcher()
    private val playerController = ExoPlayerController(eventDispatcher, worker)
    private val brightnessController = BrightnessController()
    private val probeService = MediaProbeService(worker)
    private val snapshotService = SnapshotService(worker, probeService)
    private val orientationPlugin = OrientationPlugin()

    private val engineGeneration = AtomicInteger(0)
    private val openGeneration = AtomicInteger(0)

    private var flutterPluginBinding: FlutterPlugin.FlutterPluginBinding? = null
    private var activity: Activity? = null
    private var lifecycleOwner: LifecycleOwner? = null

    /**
     * 将原生 [PlayerView] 绑定至当前播放器控制器。
     *
     * Attaches a [PlayerView] to the underlying [ExoPlayerController].
     *
     * @param view 待绑定的 [PlayerView]。[PlayerView] to attach.
     */
    fun attachPlayerView(view: PlayerView) {
        playerController.attachPlayerView(view)
    }

    /**
     * 解绑原生 [PlayerView]。
     *
     * Detaches [view] from the underlying [ExoPlayerController].
     *
     * @param view 待解绑的 [PlayerView]。[PlayerView] to detach.
     */
    fun detachPlayerView(view: PlayerView) {
        playerController.detachPlayerView(view)
    }

    /**
     * 绑定至 Flutter 引擎时注册 Pigeon 宿主接口、事件泵、进度回调、方向插件与平台视图工厂。
     *
     * Registers Pigeon host APIs, FIFO event dispatcher, cache progress listener,
     * orientation plugin, and platform view factory on engine attachment.
     *
     * @param binding Flutter 插件绑定上下文。Flutter plugin binding.
     */
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        flutterPluginBinding = binding
        eventDispatcher.start(binding)
        AndroidMediaCacheManager.setProgressListener { progress ->
            eventDispatcher.emitCacheProgress(progress)
        }
        PlayerHostApiRegistrar().register(this, binding)
        orientationPlugin.attach(binding.applicationContext, binding.binaryMessenger)
        binding.platformViewRegistry.registerViewFactory(
            PLAYER_PLATFORM_VIEW_TYPE,
            PlayerPlatformViewFactory(this),
        )
    }

    /**
     * 从 Flutter 引擎解绑时安全清理播放器、亮度、事件通道与后台线程池。
     *
     * Cleans up player, brightness, event channels, and background workers on engine detach.
     *
     * @param binding Flutter 插件绑定上下文。Flutter plugin binding.
     */
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        engineGeneration.incrementAndGet()
        openGeneration.incrementAndGet()
        AndroidMediaCacheManager.setProgressListener(null)
        orientationPlugin.detach(binding.binaryMessenger)
        PlayerHostApiRegistrar().unregister(this, binding)
        eventDispatcher.stop()
        brightnessController.restore()
        playerController.release()
        flutterPluginBinding = null
        worker.shutdownNow()
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        bindActivity(binding.activity)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        unbindActivity(restoreWindowBrightness = false)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        bindActivity(binding.activity)
    }

    override fun onDetachedFromActivity() {
        unbindActivity(restoreWindowBrightness = true)
    }

    override fun onStop(owner: LifecycleOwner) {
        playerController.onHostStop()
    }

    private fun bindActivity(act: Activity) {
        activity = act
        brightnessController.bind(act)
        orientationPlugin.bindActivity(act)
        val owner = act as? LifecycleOwner
        lifecycleOwner = owner
        owner?.lifecycle?.addObserver(this)
    }

    private fun unbindActivity(restoreWindowBrightness: Boolean) {
        lifecycleOwner?.lifecycle?.removeObserver(this)
        lifecycleOwner = null
        brightnessController.unbind(restoreWindowBrightness)
        orientationPlugin.unbindActivity()
        activity = null
    }

    // ---- Test Helpers ----

    internal fun startEventLoop(
        scope: CoroutineScope,
        dispatch: suspend (PlayerEventData) -> Unit,
    ): Job = eventDispatcher.startEventLoop(scope, dispatch)

    internal fun enqueueEventForTest(event: PlayerEventData) = eventDispatcher.emitEvent(event)

    internal fun bumpOpenGenerationForTest(): Int = openGeneration.incrementAndGet()

    internal fun currentEngineGenerationForTest(): Int = engineGeneration.get()

    internal fun isOpenGenerationValid(targetOpenGen: Int, targetEngineGen: Int): Boolean {
        return targetOpenGen == openGeneration.get() && targetEngineGen == engineGeneration.get()
    }

    internal suspend fun <T> runOffMainThread(block: () -> T): T = worker.runOffMainThread(block)

    // ---- PlayerHostApi Implementation ----

    override suspend fun create(): Long {
        val generation = engineGeneration.get()
        val appContext = withContext(Dispatchers.Main.immediate) {
            val binding = flutterPluginBinding ?: throw FlutterError(
                code = "NO_ENGINE",
                message = "Flutter engine not attached",
            )
            if (generation != engineGeneration.get()) {
                throw FlutterError(
                    code = "CANCELLED",
                    message = "Engine detached before player creation completed",
                )
            }
            binding.applicationContext
        }
        playerController.create(appContext) {
            flutterPluginBinding != null && generation == engineGeneration.get()
        }
        return 0L
    }

    override suspend fun open(request: OpenMediaRequest) {
        val targetOpenGen = openGeneration.incrementAndGet()
        val targetEngineGen = engineGeneration.get()
        val appContext = flutterPluginBinding?.applicationContext
        playerController.open(request, appContext) {
            isOpenGenerationValid(targetOpenGen, targetEngineGen)
        }
    }

    override fun play() = playerController.play()

    override fun pause() = playerController.pause()

    override fun seek(positionMs: Long) = playerController.seek(positionMs)

    override fun setVolume(volume: Double) = playerController.setVolume(volume)

    override fun setSpeed(speed: Double) = playerController.setSpeed(speed)

    override fun setAspectRatioMode(mode: NativeAspectRatioMode) =
        playerController.setAspectRatioMode(mode)

    override fun setVideoViewSize(width: Double, height: Double, devicePixelRatio: Double) {
        // Android PlatformView resizes automatically with Flutter layout.
    }

    override fun showCastPicker() = playerController.showCastPicker(activity)

    override fun stopCasting() = playerController.stopCasting()

    override fun dispose() {
        openGeneration.incrementAndGet()
        brightnessController.restore()
        playerController.release()
    }

    override fun getBrightness(): Double = brightnessController.getBrightness()

    override fun setBrightness(value: Double) = brightnessController.setBrightness(value)

    override fun setWindowFullscreen(value: Boolean) {
        // Managed via SystemChrome on the Dart side.
    }

    override suspend fun takeSnapshot(): SnapshotData {
        val generation = engineGeneration.get()
        val input = playerController.captureSnapshotInput()
        val appContext = flutterPluginBinding?.applicationContext
        return snapshotService.takeSnapshot(input, appContext) {
            generation == engineGeneration.get() && flutterPluginBinding != null
        }
    }

    override suspend fun getDuration(request: DurationProbeRequest): Long? {
        return probeService.getDuration(request, flutterPluginBinding?.applicationContext)
    }

    override suspend fun extractCovers(request: CoverExtractRequest): List<CoverFrameData> {
        return probeService.extractCovers(request, flutterPluginBinding?.applicationContext)
    }

    override suspend fun configureCache(request: CacheConfigRequest) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        worker.runOffMainThread {
            AndroidMediaCacheManager.configure(appContext, request)
        }
    }

    override suspend fun precache(request: PrecacheRequest) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        if (request.url.isBlank()) return
        val cacheKey = request.cacheKey?.takeIf { it.isNotBlank() } ?: request.url
        suspendCancellableCoroutine { cont ->
            val resumed = AtomicBoolean(false)
            AndroidMediaCacheManager.precache(appContext, request) {
                if (resumed.compareAndSet(false, true) && cont.isActive) {
                    cont.resume(Unit)
                }
            }
            cont.invokeOnCancellation {
                AndroidMediaCacheManager.cancelPrecache(cacheKey)
            }
        }
    }

    override fun cancelPrecache(cacheKey: String) {
        AndroidMediaCacheManager.cancelPrecache(cacheKey)
    }

    override fun cancelAllPrecaches() {
        AndroidMediaCacheManager.cancelAllPrecaches()
    }

    override suspend fun isCached(request: CacheEntryRequest): Boolean {
        val appContext = flutterPluginBinding?.applicationContext ?: return false
        val cacheKey = request.cacheKey?.takeIf { it.isNotBlank() } ?: request.url
        if (cacheKey.isBlank()) return false
        return worker.runOffMainThread {
            AndroidMediaCacheManager.isCached(appContext, request.cacheDir, cacheKey)
        }
    }

    override suspend fun getCacheStatus(request: CacheEntryRequest): CacheStatusData {
        val cacheKey = request.cacheKey?.takeIf { it.isNotBlank() } ?: request.url
        val appContext = flutterPluginBinding?.applicationContext ?: return CacheStatusData(
            cacheKey = cacheKey,
            state = NativeCacheState.NOT_CACHED,
            cachedBytes = 0L,
            completedSegments = 0L,
        )
        return worker.runOffMainThread {
            AndroidMediaCacheManager.getCacheStatus(appContext, request.cacheDir, cacheKey)
        }
    }

    override suspend fun getCacheSize(cacheDir: String?): Long {
        val appContext = flutterPluginBinding?.applicationContext ?: return 0L
        return worker.runOffMainThread {
            AndroidMediaCacheManager.getCacheSize(appContext, cacheDir)
        }
    }

    override suspend fun removeCache(request: CacheEntryRequest) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        val cacheKey = request.cacheKey?.takeIf { it.isNotBlank() } ?: request.url
        if (cacheKey.isBlank()) return
        worker.runOffMainThread {
            AndroidMediaCacheManager.removeCache(appContext, request.cacheDir, cacheKey)
        }
    }

    override suspend fun clearCache(cacheDir: String?) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        worker.runOffMainThread {
            AndroidMediaCacheManager.clearCache(appContext, cacheDir)
        }
    }

    override suspend fun clearExpiredCache(cacheDir: String?): Long {
        val appContext = flutterPluginBinding?.applicationContext ?: return 0L
        return worker.runOffMainThread {
            AndroidMediaCacheManager.clearExpiredCache(appContext, cacheDir)
        }
    }

    override fun pinCacheKey(cacheKey: String) {
        AndroidMediaCacheManager.pin(cacheKey)
    }

    override fun unpinCacheKey(cacheKey: String) {
        AndroidMediaCacheManager.unpin(cacheKey)
    }
}
