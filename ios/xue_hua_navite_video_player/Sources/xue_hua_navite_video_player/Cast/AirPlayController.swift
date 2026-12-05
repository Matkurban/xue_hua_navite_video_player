import AVFoundation
import AVKit
import UIKit

/// iOS AirPlay 无线投屏路由选择器与路由变更监听控制器。
///
/// iOS AirPlay controller managing `AVRoutePickerView`, audio route change
/// observation, and connected AirPlay output device name lookup.
final class AirPlayController {
    private var routeChangeObserver: NSObjectProtocol?
    private var routePickerView: AVRoutePickerView?

    /// 注册 `AVAudioSession.routeChangeNotification` 路由变更监听器。
    ///
    /// Ensures audio route changes are observed and forwarded via `onRouteChanged`.
    ///
    /// - Parameter onRouteChanged: 路由变更时触发的回调。Callback invoked on route change.
    func ensureRouteChangeObserver(onRouteChanged: @escaping () -> Void) {
        guard routeChangeObserver == nil else { return }
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { _ in
            onRouteChanged()
        }
    }

    /// 触发系统原生 AirPlay 路由选择弹窗。
    ///
    /// Presents the native iOS AirPlay route picker sheet.
    func showRoutePicker() {
        let picker = ensureRoutePickerView()
        if let button = Self.findButton(in: picker) {
            button.sendActions(for: .touchUpInside)
        }
    }

    /// 获取当前已连接的 AirPlay 输出设备名称。
    ///
    /// Returns the name of the currently connected AirPlay output device, if any.
    ///
    /// - Parameter isExternalPlaybackActive: `AVPlayer.isExternalPlaybackActive` 当前状态。
    ///   Current `AVPlayer.isExternalPlaybackActive` flag.
    /// - Returns: 设备名称字符串或 `nil`。Connected AirPlay device name or `nil`.
    func currentAirPlayDeviceName(isExternalPlaybackActive: Bool) -> String? {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        if let airPlayPort = outputs.first(where: { $0.portType == .airPlay }) {
            let name = airPlayPort.portName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return name
            }
        }
        return isExternalPlaybackActive ? "AirPlay" : nil
    }

    /// 释放路由监听与隐藏的 `AVRoutePickerView`。
    ///
    /// Removes route change observers and detaches the hidden `AVRoutePickerView`.
    func dispose() {
        if let observer = routeChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            routeChangeObserver = nil
        }
        routePickerView?.removeFromSuperview()
        routePickerView = nil
    }

    private func ensureRoutePickerView() -> AVRoutePickerView {
        if let existing = routePickerView, existing.window != nil {
            return existing
        }
        let picker = routePickerView ?? AVRoutePickerView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        picker.alpha = 0.01
        picker.isUserInteractionEnabled = false
        if #available(iOS 13.0, *) {
            picker.prioritizesVideoDevices = true
        }
        if picker.superview == nil, let hostWindow = Self.activeWindow() {
            hostWindow.addSubview(picker)
        }
        routePickerView = picker
        return picker
    }

    private static func activeWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let ordered = scenes.sorted { lhs, rhs in
            let l = lhs.activationState == .foregroundActive ? 0 : 1
            let r = rhs.activationState == .foregroundActive ? 0 : 1
            return l < r
        }
        for windowScene in ordered {
            if let keyWin = windowScene.windows.first(where: { $0.isKeyWindow }) {
                return keyWin
            }
            if let firstWin = windowScene.windows.first {
                return firstWin
            }
        }
        return nil
    }

    private static func findButton(in view: UIView) -> UIButton? {
        if let btn = view as? UIButton {
            return btn
        }
        for sub in view.subviews {
            if let found = findButton(in: sub) {
                return found
            }
        }
        return nil
    }
}
