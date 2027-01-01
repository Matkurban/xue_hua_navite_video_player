package com.kurban.xue_hua_navite_video_player.player

import android.util.Log
import com.kurban.xue_hua_navite_video_player.CacheProgressData
import com.kurban.xue_hua_navite_video_player.PlayerEventData
import com.kurban.xue_hua_navite_video_player.PlayerFlutterApiRegistrar
import io.flutter.embedding.engine.plugins.FlutterPlugin
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch

private const val DISPATCHER_TAG = "PlayerEventDispatcher"

/**
 * 严格 FIFO 顺序的协程通道事件泵，负责向 Flutter 侧有序派发播放器事件与缓存预加载进度。
 *
 * Strict FIFO coroutine [Channel] event dispatcher delivering [PlayerEventData]
 * and [CacheProgressData] callbacks to `PlayerFlutterApi` in deterministic order.
 */
internal class PlayerEventDispatcher {
    private var pluginScope: CoroutineScope? = null
    private var eventQueue: Channel<PlayerEventData>? = null
    private var eventConsumerJob: Job? = null
    private var progressQueue: Channel<CacheProgressData>? = null
    private var progressConsumerJob: Job? = null
    private var currentBinding: FlutterPlugin.FlutterPluginBinding? = null

    /**
     * 启动绑定至 [binding] 的主线程 FIFO 事件与进度消费协程。
     *
     * Starts FIFO event and cache-progress consumers bound to [binding].
     *
     * @param binding Flutter 引擎插件绑定对象。Attached [FlutterPlugin.FlutterPluginBinding].
     */
    fun start(binding: FlutterPlugin.FlutterPluginBinding) {
        stop()
        currentBinding = binding
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
        pluginScope = scope
        val registrar = PlayerFlutterApiRegistrar()

        startEventLoop(scope) { event ->
            val b = currentBinding ?: return@startEventLoop
            try {
                registrar.getInstance(b)?.onPlayerEvent(event)
            } catch (t: Throwable) {
                Log.w(DISPATCHER_TAG, "Failed to dispatch PlayerEventData: ${event.kind}", t)
            }
        }

        val pQueue = Channel<CacheProgressData>(
            capacity = 32,
            onBufferOverflow = BufferOverflow.DROP_OLDEST,
        )
        progressQueue = pQueue
        progressConsumerJob = scope.launch {
            for (progress in pQueue) {
                if (!isActive) break
                val b = currentBinding ?: continue
                try {
                    registrar.getInstance(b)?.onCacheProgress(progress)
                } catch (t: Throwable) {
                    Log.w(DISPATCHER_TAG, "Failed to dispatch CacheProgressData", t)
                }
            }
        }
    }

    /**
     * 启动自定义消费者闭包的 FIFO 事件循环（便于单元测试直接注入协程作用域与断言）。
     *
     * Starts the FIFO event loop with a custom [dispatch] callback (also used by unit tests).
     *
     * @param scope 目标协程作用域。Target [CoroutineScope].
     * @param dispatch 每条事件的异步消费回调。Suspend consumer callback for each event.
     * @return 运行中的消费协程 [Job]。Active consumer [Job].
     */
    fun startEventLoop(
        scope: CoroutineScope,
        dispatch: suspend (PlayerEventData) -> Unit,
    ): Job {
        eventConsumerJob?.cancel()
        eventQueue?.close()
        val queue = Channel<PlayerEventData>(Channel.UNLIMITED)
        eventQueue = queue
        val job = scope.launch {
            for (event in queue) {
                if (!isActive) break
                dispatch(event)
            }
        }
        eventConsumerJob = job
        return job
    }

    /**
     * 非阻塞投递一条播放器事件至 FIFO 队列。
     *
     * Enqueues a [PlayerEventData] non-blockingly into the FIFO channel.
     *
     * @param event 待发送的播放器事件。Player event payload.
     */
    fun emitEvent(event: PlayerEventData) {
        eventQueue?.trySend(event)
    }

    /**
     * 非阻塞投递一条后台预加载进度更新至 FIFO 队列。
     *
     * Enqueues a [CacheProgressData] update non-blockingly into the FIFO channel.
     *
     * @param progress 待发送的预加载进度事件。Cache progress payload.
     */
    fun emitCacheProgress(progress: CacheProgressData) {
        progressQueue?.trySend(progress)
    }

    /**
     * 停止全部消费协程并关闭底层通道。
     *
     * Stops all consumer coroutines and closes internal channels.
     */
    fun stop() {
        currentBinding = null
        eventConsumerJob?.cancel()
        eventConsumerJob = null
        progressConsumerJob?.cancel()
        progressConsumerJob = null
        pluginScope?.cancel()
        pluginScope = null
        eventQueue?.close()
        eventQueue = null
        progressQueue?.close()
        progressQueue = null
    }
}
