import AVFoundation
import Cocoa
import FlutterMacOS

/// Flutter macOS 端注册原生视频 `PlatformView` 的视图类型标识常量。
///
/// PlatformView registry type identifier for the macOS `AVPlayerLayer` view.
let kPlayerPlatformViewType = "plugins.xuehua/navite_video_player"

/// 持有 `AVPlayerLayer` 并在布局变化时同步图层尺寸的 macOS 容器 `NSView`。
///
/// `NSView` container hosting an `AVPlayerLayer` and synchronizing its frame on `layout()`.
final class PlayerContainerView: NSView {
    /// 承载视频画面的 `AVPlayerLayer`。Underlying `AVPlayerLayer`.
    let playerLayer = AVPlayerLayer()
    /// 视图释放时触发的解绑回调。Callback invoked when the view deinitializes.
    var onDetach: (() -> Void)?

    deinit {
        onDetach?()
    }

    /// 创建容器视图并挂载 `AVPlayerLayer`。
    ///
    /// Initializes the container view and attaches `playerLayer`.
    ///
    /// - Parameter frameRect: 初始矩形边界。Initial frame rectangle.
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 布局更新时将 `playerLayer.frame` 同步至容器边界。
    ///
    /// Synchronizes `playerLayer.frame` to `bounds` on layout updates.
    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }
}

/// 创建 `PlayerContainerView` 的 macOS `FlutterPlatformViewFactory`。
///
/// `FlutterPlatformViewFactory` creating `PlayerContainerView` instances on macOS.
final class PlayerPlatformViewFactory: NSObject, FlutterPlatformViewFactory {
    private let playerProvider: () -> NativeVideoPlayer?

    /// 创建 macOS 平台视图工厂实例。
    ///
    /// Creates a macOS `PlayerPlatformViewFactory`.
    ///
    /// - Parameter playerProvider: 返回当前活跃 `NativeVideoPlayer` 的闭包。Active player provider.
    init(playerProvider: @escaping () -> NativeVideoPlayer?) {
        self.playerProvider = playerProvider
        super.init()
    }

    /// 返回平台视图创建参数编解码器。
    ///
    /// Returns `FlutterStandardMessageCodec` for creation arguments.
    ///
    /// - Returns: 标准消息编解码器。Standard message codec.
    func createArgsCodec() -> (FlutterMessageCodec & NSObjectProtocol)? {
        FlutterStandardMessageCodec.sharedInstance()
    }

    /// 按 Flutter 请求创建 `PlayerContainerView` 并绑定播放器图层。
    ///
    /// Creates a `PlayerContainerView` attached to the active `NativeVideoPlayer`.
    ///
    /// - Parameters:
    ///   - viewId: Flutter 分配的视图 ID。Platform view identifier.
    ///   - args: 可选创建参数。Optional creation arguments.
    /// - Returns: 创建的容器 `NSView`。Created container `NSView`.
    func create(withViewIdentifier _: Int64, arguments _: Any?) -> NSView {
        let container = PlayerContainerView(frame: .zero)
        if let player = playerProvider() {
            player.attachPlayerLayer(container.playerLayer)
            container.onDetach = { [weak player, layer = container.playerLayer] in
                player?.detachPlayerLayer(layer)
            }
        }
        return container
    }
}
