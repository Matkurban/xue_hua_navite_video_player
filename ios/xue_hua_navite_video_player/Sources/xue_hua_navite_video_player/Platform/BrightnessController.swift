import UIKit

/// iOS 屏幕亮度控制器：主线程安全地基于当前活跃 `UIWindowScene.screen` 读取、修改并在销毁时恢复亮度。
///
/// Main-thread-safe iOS screen brightness controller saving, applying, and restoring
/// brightness via the active `UIWindowScene.screen` without deprecated `UIScreen.main` on iOS 16+.
final class BrightnessController: @unchecked Sendable {
    private var savedBrightness: CGFloat?
    private var lastKnownBrightness: Double = 1.0

    /// 读取当前屏幕亮度（范围 `0.0..1.0`；非主线程安全返回最近缓存值）。
    ///
    /// Reads the current screen brightness (`0.0..1.0`), returning the cached value off-main.
    ///
    /// - Returns: 屏幕亮度浮点值（`0.0..1.0`）。Screen brightness in `0.0..1.0`.
    func getBrightness() -> Double {
        if Thread.isMainThread, let screen = Self.activeScreen() {
            let value = Double(screen.brightness)
            lastKnownBrightness = value
            return value
        }
        return lastKnownBrightness
    }

    /// 设置屏幕亮度 `value`（钳制在 `0.0..1.0`），首次修改前自动保存原始亮度。
    ///
    /// Sets the active screen brightness to `value` (clamped to `0.0..1.0`), saving the
    /// initial brightness on first call.
    ///
    /// - Parameter value: 目标屏幕亮度值（`0.0..1.0`）。Target brightness (`0.0..1.0`).
    func setBrightness(_ value: Double) {
        PlayerConcurrencyHelpers.runOnMainThread { [weak self] in
            guard let self, let screen = Self.activeScreen() else { return }
            if self.savedBrightness == nil {
                self.savedBrightness = screen.brightness
            }
            let clamped = CGFloat(min(max(value, 0.0), 1.0))
            screen.brightness = clamped
            self.lastKnownBrightness = Double(clamped)
        }
    }

    /// 恢复修改前保存的原始屏幕亮度。
    ///
    /// Restores the original screen brightness saved prior to modification.
    func restore() {
        guard let original = savedBrightness else { return }
        savedBrightness = nil
        lastKnownBrightness = Double(original)
        PlayerConcurrencyHelpers.runOnMainThread {
            Self.activeScreen()?.brightness = original
        }
    }

    private static func activeScreen() -> UIScreen? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) {
            return active.screen
        }
        if let first = scenes.first {
            return first.screen
        }
        if #available(iOS 16.0, *) {
            return nil
        } else {
            return UIScreen.main
        }
    }
}
