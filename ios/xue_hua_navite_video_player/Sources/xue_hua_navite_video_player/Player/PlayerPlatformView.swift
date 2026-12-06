import AVFoundation
import Flutter
import UIKit

/// Flutter iOS 端注册原生视频 `PlatformView` 的视图类型标识常量。
///
/// PlatformView registry type identifier for the iOS `AVPlayerLayer` view.
let kPlayerPlatformViewType = "plugins.xuehua/navite_video_player"

/// 托管 `AVPlayerLayer` 的 Flutter iOS `PlatformView` 实现。
///
/// Flutter iOS `PlatformView` hosting an `AVPlayerLayer` whose `videoGravity`
/// is managed natively by `NativeVideoPlayer`.
final class PlayerPlatformView: NSObject, FlutterPlatformView {
    private let container: PlayerContainerView
    private weak var player: NativeVideoPlayer?

    /// 创建绑定至 `player` 的原生视频平台视图。
    ///
    /// Creates a `PlayerPlatformView` bound to `player`.
    ///
    /// - Parameters:
    ///   - frame: 初始视图矩形区域。Initial frame rectangle.
    ///   - player: 所属原生视频播放器实例。Owning `NativeVideoPlayer`.
    init(frame: CGRect, player: NativeVideoPlayer) {
        container = PlayerContainerView(frame: frame)
        container.backgroundColor = .black
        super.init()
        self.player = player
        player.attachPlayerLayer(container.playerLayer)
    }

    deinit {
        player?.detachPlayerLayer(container.playerLayer)
    }

    /// 返回承载 `AVPlayerLayer` 的 `UIView`。
    ///
    /// Returns the underlying `UIView` hosting the `AVPlayerLayer`.
    ///
    /// - Returns: 容器 `UIView`。Container `UIView`.
    func view() -> UIView {
        container
    }
}

/// 持有 `AVPlayerLayer` 并在布局变化时自动同步图层尺寸的容器 `UIView`。
///
/// `UIView` subclass owning an `AVPlayerLayer` and syncing its frame in `layoutSubviews`.
final class PlayerContainerView: UIView {
    /// 承载视频画面的 `AVPlayerLayer`。Underlying `AVPlayerLayer`.
    let playerLayer = AVPlayerLayer()

    /// 创建容器视图并添加 `AVPlayerLayer` 子图层。
    ///
    /// Initializes the container view and attaches `playerLayer`.
    ///
    /// - Parameter frame: 初始矩形边界。Initial frame rectangle.
    override init(frame: CGRect) {
        super.init(frame: frame)
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = UIColor.black.cgColor
        layer.addSublayer(playerLayer)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 布局更新时将 `playerLayer.frame` 同步至容器边界。
    ///
    /// Synchronizes `playerLayer.frame` to `bounds` on layout changes.
    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }
}

/// 创建 `PlayerPlatformView` 实例的 Flutter iOS `FlutterPlatformViewFactory`。
///
/// `FlutterPlatformViewFactory` creating `PlayerPlatformView` instances on iOS.
final class PlayerPlatformViewFactory: NSObject, FlutterPlatformViewFactory {
    private let messenger: FlutterBinaryMessenger
    private let playerProvider: () -> NativeVideoPlayer?

    /// 创建平台视图工厂实例。
    ///
    /// Creates a `PlayerPlatformViewFactory`.
    ///
    /// - Parameters:
    ///   - messenger: Flutter 二进制消息通道。Flutter binary messenger.
    ///   - playerProvider: 返回当前活跃 `NativeVideoPlayer` 的闭包。Active player provider.
    init(messenger: FlutterBinaryMessenger, playerProvider: @escaping () -> NativeVideoPlayer?) {
        self.messenger = messenger
        self.playerProvider = playerProvider
        super.init()
    }

    /// 返回平台视图创建参数编解码器。
    ///
    /// Returns the `FlutterStandardMessageCodec` used for creation arguments.
    ///
    /// - Returns: 标准消息编解码器。Standard message codec.
    func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
        FlutterStandardMessageCodec.sharedInstance()
    }

    /// 按 Flutter 请求创建 `PlayerPlatformView`（若播放器尚未就绪则返回黑色占位视图）。
    ///
    /// Creates a `PlayerPlatformView` bound to the current player, or a black placeholder view.
    ///
    /// - Parameters:
    ///   - frame: 视图初始边界。Initial view frame.
    ///   - viewId: Flutter 分配的视图 ID。Platform view identifier.
    ///   - args: 可选创建参数。Optional creation arguments.
    /// - Returns: 创建的 `FlutterPlatformView`。Created platform view.
    func create(withFrame frame: CGRect, viewIdentifier _: Int64, arguments _: Any?)
        -> FlutterPlatformView
    {
        guard let player = playerProvider() else {
            return EmptyPlatformView(frame: frame)
        }
        return PlayerPlatformView(frame: frame, player: player)
    }
}

/// 播放器尚未初始化时使用的纯黑占位 `FlutterPlatformView`。
///
/// Black placeholder `FlutterPlatformView` used when the native player is not yet ready.
private final class EmptyPlatformView: NSObject, FlutterPlatformView {
    private let v: UIView

    /// 创建纯黑占位视图。
    ///
    /// Creates a black placeholder view with `frame`.
    ///
    /// - Parameter frame: 初始视图矩形区域。Initial frame rectangle.
    init(frame: CGRect) {
        v = UIView(frame: frame)
        v.backgroundColor = .black
        super.init()
    }

    /// 返回纯黑占位 `UIView`。
    ///
    /// Returns the black placeholder `UIView`.
    ///
    /// - Returns: 占位 `UIView`。Placeholder `UIView`.
    func view() -> UIView {
        v
    }
}
