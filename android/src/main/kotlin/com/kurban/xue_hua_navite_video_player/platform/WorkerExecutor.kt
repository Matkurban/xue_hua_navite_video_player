package com.kurban.xue_hua_navite_video_player.platform

import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine

/**
 * 线程安全的后台工作线程池管理器（绕过 JNI `PortContinuation` 的 `Dispatchers.IO` 同步快路径）。
 *
 * `package:jni` 的 `PortContinuation.getContext()` 返回 `Dispatchers.IO`，若直接使用
 * `withContext(Dispatchers.IO)`，Kotlin 协程会在调用线程（Flutter UI / Android 主线程）同步执行，
 * 导致界面卡顿或 `NetworkOnMainThreadException`。本类通过受锁保护的独立 [ExecutorService]
 * 确保阻塞 I/O、媒体探测与 PNG 压缩始终在后台线程执行。
 *
 * Thread-safe off-main-thread executor manager bridging blocking I/O and media decoding
 * safely away from the Flutter/Android main thread despite JNI `PortContinuation`.
 */
internal class WorkerExecutor {
    private val lock = Any()
    private var executor: ExecutorService = createExecutor()

    private fun createExecutor(): ExecutorService {
        return Executors.newCachedThreadPool { runnable ->
            Thread(runnable, "xh-video-plugin-worker").apply { isDaemon = true }
        }
    }

    /**
     * 获取当前可用的后台 [ExecutorService]（若已关闭则在锁保护下重建）。
     *
     * Returns an active [ExecutorService], recreating it safely under lock if shut down.
     *
     * @return 可提交任务的 [ExecutorService]。Active [ExecutorService].
     */
    fun getExecutor(): ExecutorService {
        synchronized(lock) {
            if (executor.isShutdown || executor.isTerminated) {
                executor = createExecutor()
            }
            return executor
        }
    }

    /**
     * 提交一个带返回值的阻塞任务至后台线程池。
     *
     * Submits a value-producing blocking task to the background worker pool.
     *
     * @param task 待执行的阻塞任务闭包。Blocking task lambda.
     * @return 对应任务执行的 [Future] 句柄。[Future] handle for the submitted task.
     */
    fun <T> submit(task: () -> T): Future<T> {
        return getExecutor().submit<T> { task() }
    }

    /**
     * 将阻塞闭包 [block] 强制分发到独立后台线程执行并挂起等待结果（支持协程取消中断）。
     *
     * Dispatches [block] onto the dedicated worker pool and suspends until completion
     * or coroutine cancellation.
     *
     * @param block 待执行的阻塞逻辑。Blocking computation to execute off the main thread.
     * @return [block] 的计算结果。Result returned by [block].
     */
    suspend fun <T> runOffMainThread(block: () -> T): T {
        val exec = getExecutor()
        return suspendCancellableCoroutine { cont ->
            val future = exec.submit {
                try {
                    val value = block()
                    if (cont.isActive) {
                        cont.resume(value)
                    }
                } catch (e: CancellationException) {
                    if (cont.isActive) {
                        cont.cancel(e)
                    }
                } catch (t: Throwable) {
                    if (cont.isActive) {
                        cont.resumeWithException(t)
                    }
                }
            }
            cont.invokeOnCancellation {
                future.cancel(true)
            }
        }
    }

    /**
     * 立即中断并关闭当前线程池。
     *
     * Shuts down the active worker executor immediately.
     */
    fun shutdownNow() {
        synchronized(lock) {
            executor.shutdownNow()
        }
    }
}
