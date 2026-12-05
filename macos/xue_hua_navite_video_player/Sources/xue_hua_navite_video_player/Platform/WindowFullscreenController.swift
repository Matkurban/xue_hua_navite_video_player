import Cocoa

/// macOS 原生窗口全屏状态控制器：负责切换 `NSWindow` 全屏、监听系统绿灯全屏通知与退出恢复。
///
/// macOS native window fullscreen controller toggling `NSWindow` fullscreen state,
/// observing system fullscreen notifications, and restoring windowed mode on teardown.
final class WindowFullscreenController {
    private var enterObserver: NSObjectProtocol?
    private var exitObserver: NSObjectProtocol?
    private weak var fullscreenWindow: NSWindow?
    private var windowFullscreen = false

    /// 开始监听宿主窗口进入/退出全屏通知。
    ///
    /// Begins observing `NSWindow` fullscreen notifications for the window returned by `windowProvider`.
    ///
    /// - Parameters:
    ///   - windowProvider: 获取当前宿主 `NSWindow` 的闭包。Host `NSWindow` provider.
    ///   - onChange: 全屏状态变更时的回调。Callback invoked with new fullscreen boolean.
    func startObserving(
        windowProvider: @escaping () -> NSWindow?,
        onChange: @escaping (Bool) -> Void
    ) {
        stopObserving()
        let center = NotificationCenter.default
        enterObserver = center.addObserver(
            forName: NSWindow.didEnterFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let window = notification.object as? NSWindow,
                  window == windowProvider()
            else { return }
            self.windowFullscreen = true
            onChange(true)
        }
        exitObserver = center.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let window = notification.object as? NSWindow,
                  window == windowProvider()
            else { return }
            self.windowFullscreen = false
            onChange(false)
        }
    }

    /// 停止监听窗口全屏通知。
    ///
    /// Removes registered `NSWindow` fullscreen notification observers.
    func stopObserving() {
        if let enterObserver {
            NotificationCenter.default.removeObserver(enterObserver)
            self.enterObserver = nil
        }
        if let exitObserver {
            NotificationCenter.default.removeObserver(exitObserver)
            self.exitObserver = nil
        }
    }

    /// 切换宿主窗口进入或退出原生全屏模式。
    ///
    /// Enters or exits macOS native fullscreen on `window`.
    ///
    /// - Parameters:
    ///   - enable: `true` 进入全屏，`false` 退出全屏。Whether to enter fullscreen.
    ///   - window: 目标宿主 `NSWindow`。Target host `NSWindow`.
    func setFullscreen(_ enable: Bool, window: NSWindow?) {
        guard let window else { return }
        fullscreenWindow = window
        window.collectionBehavior.insert(.fullScreenPrimary)
        let isFs = window.styleMask.contains(.fullScreen)
        if enable != isFs {
            window.toggleFullScreen(nil)
        }
        windowFullscreen = enable
    }

    /// 若当前处于全屏状态则退出全屏并清理窗口引用。
    ///
    /// Exits fullscreen if active and clears the retained window reference.
    ///
    /// - Parameter fallbackWindow: 备选宿主窗口。Fallback host window.
    func restore(fallbackWindow: NSWindow?) {
        windowFullscreen = false
        let targetWindow = fullscreenWindow ?? fallbackWindow
        fullscreenWindow = nil
        guard let targetWindow else { return }
        PlayerConcurrencyHelpers.runOnMainThread { [weak targetWindow] in
            guard let window = targetWindow, window.styleMask.contains(.fullScreen) else {
                return
            }
            window.toggleFullScreen(nil)
        }
    }
}
