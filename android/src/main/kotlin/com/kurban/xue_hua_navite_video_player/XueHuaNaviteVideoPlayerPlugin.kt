package com.kurban.xue_hua_navite_video_player

import android.app.Activity
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.media3.common.util.UnstableApi
import androidx.media3.ui.PlayerView
import com.kurban.xue_hua_navite_video_player.cache.AndroidMediaCacheManager
import com.kurban.xue_hua_navite_video_player.cache.HttpRangeUtils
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

    /**
     * 绑定宿主机 [Activity] 以支持亮度、方向控制与生命周期监听。
     *
     * Binds the host [Activity] for brightness, orientation, and lifecycle callbacks.
     *
     * @param binding Activity 插件绑定上下文。Activity plugin binding.
     */
    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        bindActivity(binding.activity)
    }

    /**
     * 配置变更解绑 [Activity] 时保留当前窗口亮度设置。
     *
     * Unbinds the [Activity] during configuration changes without restoring window brightness.
     */
    override fun onDetachedFromActivityForConfigChanges() {
        unbindActivity(restoreWindowBrightness = false)
    }

    /**
     * 配置变更完成后重新绑定新 [Activity]。
     *
     * Rebinds the recreated [Activity] after configuration changes.
     *
     * @param binding Activity 插件绑定上下文。Activity plugin binding.
     */
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        bindActivity(binding.activity)
    }

    /**
     * 正式解绑 [Activity] 并恢复原始窗口亮度。
     *
     * Detaches from the [Activity] and restores the original window brightness.
     */
    override fun onDetachedFromActivity() {
        unbindActivity(restoreWindowBrightness = true)
    }

    /**
     * 宿主页面进入后台停止状态时暂停本地播放（保持投屏不受影响）。
     *
     * Pauses local playback when the host [LifecycleOwner] stops.
     *
     * @param owner 宿主生命周期持有者。Host [LifecycleOwner].
     */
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

    /**
     * 初始化原生 ExoPlayer 实例并绑定投屏控制器。
     *
     * Initializes the native ExoPlayer instance and cast controller.
     *
     * @return 纹理或平台视图占位 ID（Android PlatformView 返回 `0L`）。View ID (`0L` on Android).
     */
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

    /**
     * 打开目标媒体源（支持多线程分片缓存、自定义 HTTP 头与投屏地址隔离）。
     *
     * Opens the requested media source with caching, custom headers, and cast URL isolation.
     *
     * @param request 媒体打开请求参数。Media open request.
     */
    override suspend fun open(request: OpenMediaRequest) {
        val targetOpenGen = openGeneration.incrementAndGet()
        val targetEngineGen = engineGeneration.get()
        val appContext = flutterPluginBinding?.applicationContext
        playerController.open(request, appContext) {
            isOpenGenerationValid(targetOpenGen, targetEngineGen)
        }
    }

    /** 开始或恢复播放。Starts or resumes playback. */
    override fun play() = playerController.play()

    /** 暂停播放。Pauses playback. */
    override fun pause() = playerController.pause()

    /**
     * 跳转到指定毫秒位置。
     *
     * Seeks playback to [positionMs].
     *
     * @param positionMs 目标播放位置（毫秒）。Target position in milliseconds.
     */
    override fun seek(positionMs: Long) = playerController.seek(positionMs)

    /**
     * 设置播放音量（`0.0..1.0`）。
     *
     * Sets playback volume in `[0.0, 1.0]`.
     *
     * @param volume 音量系数。Volume multiplier.
     */
    override fun setVolume(volume: Double) = playerController.setVolume(volume)

    /**
     * 设置播放倍速。
     *
     * Sets playback speed multiplier.
     *
     * @param speed 播放倍速。Playback speed multiplier.
     */
    override fun setSpeed(speed: Double) = playerController.setSpeed(speed)

    /**
     * 设置视频画面填充与宽高比模式。
     *
     * Sets the video aspect-ratio resize mode.
     *
     * @param mode 目标画面比例模式。Target [NativeAspectRatioMode].
     */
    override fun setAspectRatioMode(mode: NativeAspectRatioMode) =
        playerController.setAspectRatioMode(mode)

    /**
     * 同步 Flutter 视频视图尺寸（Android PlatformView 自动随布局缩放，无需手动处理）。
     *
     * Receives Flutter video viewport dimensions (no-op for Android PlatformView).
     *
     * @param width 逻辑宽度。Logical width.
     * @param height 逻辑高度。Logical height.
     * @param devicePixelRatio 设备像素比。Device pixel ratio.
     */
    override fun setVideoViewSize(width: Double, height: Double, devicePixelRatio: Double) {
        // Android PlatformView resizes automatically with Flutter layout.
    }

    /** 弹出系统 Chromecast 路由选择器。Shows the native Chromecast route picker. */
    override fun showCastPicker() = playerController.showCastPicker(activity)

    /** 停止当前无线投屏会话并恢复本地播放。Stops casting and returns playback locally. */
    override fun stopCasting() = playerController.stopCasting()

    /** 销毁原生播放器并恢复窗口亮度。Disposes the native player and restores window brightness. */
    override fun dispose() {
        openGeneration.incrementAndGet()
        brightnessController.restore()
        playerController.release()
    }

    /**
     * 读取当前屏幕亮度（`0.0..1.0`）。
     *
     * Reads the current screen brightness in `[0.0, 1.0]`.
     *
     * @return 当前亮度值。Current brightness.
     */
    override fun getBrightness(): Double = brightnessController.getBrightness()

    /**
     * 设置当前窗口屏幕亮度（`0.0..1.0`）。
     *
     * Sets the window screen brightness in `[0.0, 1.0]`.
     *
     * @param value 目标亮度值。Target brightness.
     */
    override fun setBrightness(value: Double) = brightnessController.setBrightness(value)

    /**
     * 设置桌面窗口全屏状态（Android 端由 Dart 侧 SystemChrome 管理）。
     *
     * Sets window fullscreen state (no-op on Android).
     *
     * @param value 是否进入全屏。Whether fullscreen is enabled.
     */
    override fun setWindowFullscreen(value: Boolean) {
        // Managed via SystemChrome on the Dart side.
    }

    /**
     * 截取当前播放帧为 PNG 图像字节。
     *
     * Captures the current playback frame as PNG bytes.
     *
     * @return 包含 PNG 字节的 [SnapshotData]。Captured [SnapshotData].
     */
    override suspend fun takeSnapshot(): SnapshotData {
        val generation = engineGeneration.get()
        val input = playerController.captureSnapshotInput()
        val appContext = flutterPluginBinding?.applicationContext
        return snapshotService.takeSnapshot(input, appContext) {
            generation == engineGeneration.get() && flutterPluginBinding != null
        }
    }

    /**
     * 探测目标媒体的总时长（毫秒）。
     *
     * Probes the total duration of the requested media in milliseconds.
     *
     * @param request 时长探测请求。Duration probe request.
     * @return 总时长（毫秒），探测失败返回 `null`。Duration in ms or `null`.
     */
    override suspend fun getDuration(request: DurationProbeRequest): Long? {
        return probeService.getDuration(request, flutterPluginBinding?.applicationContext)
    }

    /**
     * 异步抽取多个候选封面帧并按亮度排序返回。
     *
     * Extracts multiple candidate cover frames asynchronously.
     *
     * @param request 封面抽帧请求。Cover extraction request.
     * @return 抽取成功的 [CoverFrameData] 列表。Extracted cover frames.
     */
    override suspend fun extractCovers(request: CoverExtractRequest): List<CoverFrameData> {
        return probeService.extractCovers(request, flutterPluginBinding?.applicationContext)
    }

    /**
     * 应用全局缓存与多线程分片策略配置。
     *
     * Applies global cache and multi-threaded segmentation settings.
     *
     * @param request 缓存配置请求。Cache configuration request.
     */
    override suspend fun configureCache(request: CacheConfigRequest) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        worker.runOffMainThread {
            AndroidMediaCacheManager.configure(appContext, request)
        }
    }

    /**
     * 启动后台多线程分片预加载任务。
     *
     * Starts a background multi-threaded segmented precache job.
     *
     * @param request 预加载请求参数。Precache request.
     */
    override suspend fun precache(request: PrecacheRequest) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        if (request.url.isBlank()) return
        val cacheKey =
            request.cacheKey?.takeIf { it.isNotBlank() } ?: HttpRangeUtils.sha1Hex(request.url)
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

    /**
     * 取消指定缓存键的后台预加载任务。
     *
     * Cancels an active or queued precache task for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    override fun cancelPrecache(cacheKey: String) {
        AndroidMediaCacheManager.cancelPrecache(cacheKey)
    }

    /** 取消全部活跃与排队中的后台预加载任务。Cancels all active and queued precache tasks. */
    override fun cancelAllPrecaches() {
        AndroidMediaCacheManager.cancelAllPrecaches()
    }

    /**
     * 查询目标媒体是否已完成完整本地磁盘缓存。
     *
     * Returns `true` if the requested media is completely cached on disk.
     *
     * @param request 缓存条目查询请求。Cache entry query request.
     * @return 完整缓存命中返回 `true`，否则返回 `false`。`true` if completely cached.
     */
    override suspend fun isCached(request: CacheEntryRequest): Boolean {
        val appContext = flutterPluginBinding?.applicationContext ?: return false
        val cacheKey = resolveCacheKey(request)
        if (cacheKey.isBlank()) return false
        return worker.runOffMainThread {
            AndroidMediaCacheManager.isCached(appContext, request.cacheDir, cacheKey)
        }
    }

    /**
     * 查询目标媒体的详细缓存状态与分片进度快照。
     *
     * Queries detailed [CacheStatusData] for the requested media entry.
     *
     * @param request 缓存条目查询请求。Cache entry query request.
     * @return 详细缓存状态快照 [CacheStatusData]。Detailed [CacheStatusData] snapshot.
     */
    override suspend fun getCacheStatus(request: CacheEntryRequest): CacheStatusData {
        val cacheKey = resolveCacheKey(request)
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

    /**
     * 获取当前缓存目录占用的总磁盘字节数。
     *
     * Returns total cached disk usage in bytes.
     *
     * @param cacheDir 可选缓存根目录路径。Optional cache directory override.
     * @return 磁盘占用总字节数。Total cached bytes.
     */
    override suspend fun getCacheSize(cacheDir: String?): Long {
        val appContext = flutterPluginBinding?.applicationContext ?: return 0L
        return worker.runOffMainThread {
            AndroidMediaCacheManager.getCacheSize(appContext, cacheDir)
        }
    }

    /**
     * 删除指定缓存条目对应的完整文件与分片数据。
     *
     * Removes cached files for the requested media entry.
     *
     * @param request 缓存条目删除请求。Cache entry removal request.
     */
    override suspend fun removeCache(request: CacheEntryRequest) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        val cacheKey = resolveCacheKey(request)
        if (cacheKey.isBlank()) return
        worker.runOffMainThread {
            AndroidMediaCacheManager.removeCache(appContext, request.cacheDir, cacheKey)
        }
    }

    /**
     * 清空缓存目录中所有未被固定且非活跃写入的缓存条目。
     *
     * Clears all non-pinned, non-active cache entries in [cacheDir].
     *
     * @param cacheDir 可选缓存根目录路径。Optional cache directory override.
     */
    override suspend fun clearCache(cacheDir: String?) {
        val appContext = flutterPluginBinding?.applicationContext ?: return
        worker.runOffMainThread {
            AndroidMediaCacheManager.clearCache(appContext, cacheDir)
        }
    }

    /**
     * 清理所有超过 `maxCacheAgeMs` 且未被固定的过期缓存，返回释放总字节数。
     *
     * Purges non-pinned expired cache entries and returns total freed bytes.
     *
     * @param cacheDir 可选缓存根目录路径。Optional cache directory override.
     * @return 释放的磁盘总字节数。Total freed bytes.
     */
    override suspend fun clearExpiredCache(cacheDir: String?): Long {
        val appContext = flutterPluginBinding?.applicationContext ?: return 0L
        return worker.runOffMainThread {
            AndroidMediaCacheManager.clearExpiredCache(appContext, cacheDir)
        }
    }

    /**
     * 引用计数加一，固定 [cacheKey] 防止活跃播放期间被淘汰。
     *
     * Increments the pin reference count for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    override fun pinCacheKey(cacheKey: String) {
        AndroidMediaCacheManager.pin(cacheKey)
    }

    /**
     * 引用计数减一，归零后解除 [cacheKey] 固定保护。
     *
     * Decrements the pin reference count for [cacheKey].
     *
     * @param cacheKey 40 位 SHA-1 缓存键。40-character SHA-1 cache key.
     */
    override fun unpinCacheKey(cacheKey: String) {
        AndroidMediaCacheManager.unpin(cacheKey)
    }

    private fun resolveCacheKey(request: CacheEntryRequest): String {
        val explicit = request.cacheKey?.takeIf { it.isNotBlank() }
        if (explicit != null) return explicit
        return if (request.url.isNotBlank()) HttpRangeUtils.sha1Hex(request.url) else ""
    }
}
