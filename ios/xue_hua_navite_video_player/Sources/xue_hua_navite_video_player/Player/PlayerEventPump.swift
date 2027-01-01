import Flutter
import Foundation

/// iOS 端双通道异步事件泵：将高优先级播放器状态/进度事件与后台分片缓存进度事件彻底解耦到两个独立
/// `AsyncStream`，确保边播边存高频下载时播放进度（10Hz）严格 FIFO 且零队头阻塞。
///
/// Dual-stream `AsyncStream` event pump on iOS decoupling high-priority `PlayerEventData`
/// FIFO delivery from background `CacheProgressData` updates to eliminate head-of-line blocking.
final class PlayerEventPump: @unchecked Sendable {
    private var playerContinuation: AsyncStream<PlayerEventData>.Continuation?
    private var cacheContinuation: AsyncStream<CacheProgressData>.Continuation?
    private var playerPumpTask: Task<Void, Never>?
    private var cachePumpTask: Task<Void, Never>?

    /// 启动绑定至 `registrar` 的双通道异步事件泵。
    ///
    /// Starts the dual-channel event pump targeting `PlayerFlutterApiRegistrar` for `registrar`.
    ///
    /// - Parameter registrar: Flutter 插件注册器。Flutter plugin registrar.
    func start(registrar: FlutterPluginRegistrar) {
        stop()

        // Channel A: High-priority playback control & 10Hz position FIFO stream.
        var playerCont: AsyncStream<PlayerEventData>.Continuation!
        let playerStream = AsyncStream<PlayerEventData>(bufferingPolicy: .unbounded) {
            playerCont = $0
        }
        playerContinuation = playerCont

        // Channel B: Background segmented cache progress stream (bounded newest-wins buffer).
        var cacheCont: AsyncStream<CacheProgressData>.Continuation!
        let cacheStream = AsyncStream<CacheProgressData>(bufferingPolicy: .bufferingNewest(32)) {
            cacheCont = $0
        }
        cacheContinuation = cacheCont

        playerPumpTask = Task { [weak registrar] in
            for await event in playerStream {
                if Task.isCancelled { break }
                guard let registrar else { break }
                guard let flutterApi = PlayerFlutterApiRegistrar.getInstance(registrar: registrar) else {
                    continue
                }
                try? await flutterApi.onPlayerEvent(event: event)
            }
        }

        cachePumpTask = Task { [weak registrar] in
            for await progress in cacheStream {
                if Task.isCancelled { break }
                guard let registrar else { break }
                guard let flutterApi = PlayerFlutterApiRegistrar.getInstance(registrar: registrar) else {
                    continue
                }
                try? await flutterApi.onCacheProgress(progress: progress)
            }
        }
    }

    /// 投递一条高优先级播放器事件至播放专用 FIFO 通道。
    ///
    /// Enqueues a `PlayerEventData` into the dedicated high-priority playback FIFO stream.
    ///
    /// - Parameter event: 播放器事件载荷。Player event payload.
    func enqueuePlayerEvent(_ event: PlayerEventData) {
        playerContinuation?.yield(event)
    }

    /// 投递一条后台预加载进度事件至独立缓存进度通道。
    ///
    /// Enqueues a `CacheProgressData` update into the dedicated background cache stream.
    ///
    /// - Parameter progress: 预加载进度载荷。Cache progress payload.
    func enqueueCacheProgress(_ progress: CacheProgressData) {
        cacheContinuation?.yield(progress)
    }

    /// 停止双通道事件泵并关闭底层异步流。
    ///
    /// Stops both pump tasks and finishes the underlying streams.
    func stop() {
        playerContinuation?.finish()
        playerContinuation = nil
        cacheContinuation?.finish()
        cacheContinuation = nil
        playerPumpTask?.cancel()
        playerPumpTask = nil
        cachePumpTask?.cancel()
        cachePumpTask = nil
    }
}
