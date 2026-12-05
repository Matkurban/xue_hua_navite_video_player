import AVFoundation
import AVKit
import Cocoa

/// macOS AirPlay 路由选择弹窗控制器（托管隐藏的 `AVRoutePickerView`）。
///
/// macOS AirPlay controller managing a hidden `AVRoutePickerView` attached to the host `NSWindow`.
final class AirPlayController {
    private var routePickerView: AVRoutePickerView?

    /// 将当前 `AVPlayer` 绑定至内部 `AVRoutePickerView`（如已创建）。
    ///
    /// Binds `player` to the hosted `AVRoutePickerView` if present.
    ///
    /// - Parameter player: 当前活跃的 `AVPlayer`。Active `AVPlayer`.
    func attachPlayer(_ player: AVPlayer?) {
        routePickerView?.player = player
    }

    /// 在宿主窗口上唤起 macOS 原生 AirPlay 路由选择弹窗。
    ///
    /// Presents the native macOS AirPlay route picker popover anchored in `hostWindow`.
    ///
    /// - Parameters:
    ///   - player: 当前活跃的 `AVPlayer`。Active `AVPlayer`.
    ///   - hostWindow: 宿主 `NSWindow`。Host `NSWindow`.
    func showRoutePicker(player: AVPlayer?, hostWindow: NSWindow?) {
        guard let picker = ensureRoutePickerView(player: player, hostWindow: hostWindow) else {
            return
        }
        picker.player = player
        if let button = Self.findButton(in: picker) {
            button.performClick(nil)
        }
    }

    /// 移除并释放内部 `AVRoutePickerView`。
    ///
    /// Detaches and releases the hosted `AVRoutePickerView`.
    func dispose() {
        routePickerView?.removeFromSuperview()
        routePickerView = nil
    }

    private func ensureRoutePickerView(player: AVPlayer?, hostWindow: NSWindow?) -> AVRoutePickerView? {
        let hostView = hostWindow?.contentView
        if let existing = routePickerView {
            if existing.superview == nil, let hostView {
                existing.frame = NSRect(
                    x: max(hostView.bounds.width - 48, 0),
                    y: max(hostView.bounds.height - 48, 0),
                    width: 1,
                    height: 1
                )
                hostView.addSubview(existing)
            }
            return existing
        }
        let picker = AVRoutePickerView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        picker.isRoutePickerButtonBordered = false
        picker.alphaValue = 0.01
        picker.player = player
        if let hostView {
            picker.frame = NSRect(
                x: max(hostView.bounds.width - 48, 0),
                y: max(hostView.bounds.height - 48, 0),
                width: 1,
                height: 1
            )
            hostView.addSubview(picker)
        }
        routePickerView = picker
        return picker
    }

    private static func findButton(in view: NSView) -> NSButton? {
        if let btn = view as? NSButton { return btn }
        for sub in view.subviews {
            if let found = findButton(in: sub) { return found }
        }
        return nil
    }
}
