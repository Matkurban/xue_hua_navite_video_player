import Flutter
import Foundation

/// iOS 端严格 FIFO `AsyncStream` 事件泵，负责向 Flutter 有序推送播放器事件与缓存预加载进度。
///
/// Strict FIFO `AsyncStream` event pump delivering `PlayerEventData` and
/// `CacheProgressData` callbacks to `PlayerFlutterApi` on iOS.
final class PlayerEventPump: @unchecked Sendable {
    private enum OutboundItem {
        case player(PlayerEventData)
        case cacheProgress(CacheProgressData)
    }

    private var continuation: AsyncStream<OutboundItem>.Continuation?
    private var pumpTask: Task<Void, Never>?

    /// 启动绑定至 `registrar` 的 FIFO 异步事件泵。
    ///
    /// Starts the FIFO event pump targeting `PlayerFlutterApiRegistrar` for `registrar`.
    ///
    /// - Parameter registrar: Flutter 插件注册器。Flutter plugin registrar.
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
