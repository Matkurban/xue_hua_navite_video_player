import FlutterMacOS
import Foundation

/// macOS 端严格 FIFO `AsyncStream` 事件泵，有序向 Flutter 推送播放器事件、窗口全屏变更与缓存进度。
///
/// Strict FIFO `AsyncStream` event pump dispatching `PlayerEventData`, window
/// fullscreen notifications, and `CacheProgressData` updates on macOS.
final class PlayerEventPump: @unchecked Sendable {
    private enum OutboundItem {
        case player(PlayerEventData)
        case fullscreen(Bool)
        case cacheProgress(CacheProgressData)
    }

    private var continuation: AsyncStream<OutboundItem>.Continuation?
    private var pumpTask: Task<Void, Never>?

    /// 启动绑定至 `registrar` 的 FIFO 异步事件泵。
    ///
    /// Starts the FIFO event pump targeting `PlayerFlutterApiRegistrar` for `registrar`.
    ///
    /// - Parameter registrar: Flutter macOS 插件注册器。Flutter macOS plugin registrar.
    func start(registrar: FlutterPluginRegistrar) {
        stop()
        var cont: AsyncStream<OutboundItem>.Continuation!
        let stream = AsyncStream<OutboundItem>(bufferingPolicy: .unbounded) {
            cont = $0
        }
        continuation = cont
        pumpTask = Task { [weak registrar] in
            for await item in stream {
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
                case .cacheProgress(let progress):
                    try? await flutterApi.onCacheProgress(progress: progress)
                }
            }
        }
    }

    /// 投递一条播放器事件至 FIFO 队列。
    ///
    /// Enqueues a `PlayerEventData` into the FIFO stream.
    ///
    /// - Parameter event: 播放器事件载荷。Player event payload.
    func enqueuePlayerEvent(_ event: PlayerEventData) {
        continuation?.yield(.player(event))
    }

    /// 投递一条窗口全屏状态变更事件至 FIFO 队列。
    ///
    /// Enqueues a window fullscreen state change into the FIFO stream.
    ///
    /// - Parameter isFullscreen: 是否处于全屏状态。Whether the window is fullscreen.
    func enqueueWindowFullscreen(_ isFullscreen: Bool) {
        continuation?.yield(.fullscreen(isFullscreen))
    }

    /// 投递一条后台预加载进度事件至 FIFO 队列。
    ///
    /// Enqueues a `CacheProgressData` update into the FIFO stream.
    ///
    /// - Parameter progress: 预加载进度载荷。Cache progress payload.
    func enqueueCacheProgress(_ progress: CacheProgressData) {
        continuation?.yield(.cacheProgress(progress))
    }

    /// 停止事件泵并关闭底层异步流。
    ///
    /// Stops the pump task and finishes the underlying stream.
    func stop() {
        continuation?.finish()
        continuation = nil
        pumpTask?.cancel()
        pumpTask = nil
    }
}
