import FlutterMacOS
import Foundation

/// macOS 端双通道异步事件泵：将高优先级播放器事件/窗口全屏事件与后台分片缓存进度事件彻底拆分为
/// 两个独立 `AsyncStream`，确保边播边存时播放进度（10Hz）严格 FIFO 且零队头阻塞。
///
/// Dual-stream `AsyncStream` event pump on macOS decoupling high-priority `PlayerEventData`
/// and window fullscreen notifications from background `CacheProgressData` updates.
final class PlayerEventPump: @unchecked Sendable {
    private enum ControlItem {
        case player(PlayerEventData)
        case fullscreen(Bool)
    }

    private var controlContinuation: AsyncStream<ControlItem>.Continuation?
    private var cacheContinuation: AsyncStream<CacheProgressData>.Continuation?
    private var controlPumpTask: Task<Void, Never>?
    private var cachePumpTask: Task<Void, Never>?

    /// 启动绑定至 `registrar` 的双通道异步事件泵。
    ///
    /// Starts the dual-channel event pump targeting `PlayerFlutterApiRegistrar` for `registrar`.
    ///
    /// - Parameter registrar: Flutter macOS 插件注册器。Flutter macOS plugin registrar.
    func start(registrar: FlutterPluginRegistrar) {
        stop()

        // Channel A: High-priority playback control, 10Hz position & window fullscreen FIFO stream.
        var controlCont: AsyncStream<ControlItem>.Continuation!
        let controlStream = AsyncStream<ControlItem>(bufferingPolicy: .unbounded) {
            controlCont = $0
        }
        controlContinuation = controlCont

        // Channel B: Background segmented cache progress stream (bounded newest-wins buffer).
        var cacheCont: AsyncStream<CacheProgressData>.Continuation!
        let cacheStream = AsyncStream<CacheProgressData>(bufferingPolicy: .bufferingNewest(32)) {
            cacheCont = $0
        }
        cacheContinuation = cacheCont

        controlPumpTask = Task { [weak registrar] in
            for await item in controlStream {
                if Task.isCancelled { break }
                guard let registrar else { break }
                guard let flutterApi = PlayerFlutterApiRegistrar.getInstance(registrar: registrar) else {
                    continue
                }
                switch item {
                case .player(let event):
                    try? await flutterApi.onPlayerEvent(event: event)
                case .fullscreen(let isFullscreen):
                    try? await flutterApi.onWindowFullscreen(isFullscreen: isFullscreen)
                }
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
    /// Enqueues a `PlayerEventData` into the dedicated high-priority control FIFO stream.
    ///
    /// - Parameter event: 播放器事件载荷。Player event payload.
    func enqueuePlayerEvent(_ event: PlayerEventData) {
        controlContinuation?.yield(.player(event))
    }

    /// 投递一条窗口全屏状态变更事件至控制专用 FIFO 通道。
    ///
    /// Enqueues a window fullscreen state change into the dedicated high-priority control FIFO stream.
    ///
    /// - Parameter isFullscreen: 是否处于全屏状态。Whether the window is fullscreen.
    func enqueueWindowFullscreen(_ isFullscreen: Bool) {
        controlContinuation?.yield(.fullscreen(isFullscreen))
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
        controlContinuation?.finish()
        controlContinuation = nil
        cacheContinuation?.finish()
        cacheContinuation = nil
        controlPumpTask?.cancel()
        controlPumpTask = nil
        cachePumpTask?.cancel()
        cachePumpTask = nil
    }
}
