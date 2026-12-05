import CoreGraphics
import Darwin
import Foundation
import IOKit

private enum DisplayBrightnessAPI {
    typealias DisplayServicesGet = @convention(c) (
        CGDirectDisplayID, UnsafeMutablePointer<Float>
    ) -> Int32
    typealias DisplayServicesSet = @convention(c) (CGDirectDisplayID, Float) -> Int32
    typealias IODisplayGet = @convention(c) (
        io_service_t, IOOptionBits, CFString, UnsafeMutablePointer<Float>
    ) -> kern_return_t
    typealias IODisplaySet = @convention(c) (
        io_service_t, IOOptionBits, CFString, Float
    ) -> kern_return_t

    static let displayServicesGet: DisplayServicesGet? = load(
        "DisplayServicesGetBrightness",
        in: "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    )
    static let displayServicesSet: DisplayServicesSet? = load(
        "DisplayServicesSetBrightness",
        in: "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
    )
    static let ioDisplayGet: IODisplayGet? = load("IODisplayGetFloatParameter")
    static let ioDisplaySet: IODisplaySet? = load("IODisplaySetFloatParameter")

    private static func load<T>(_ symbol: String, in path: String? = nil) -> T? {
        let handle: UnsafeMutableRawPointer?
        if let path {
            handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL)
        } else {
            handle = dlopen(nil, RTLD_LAZY)
        }
        guard let handle, let pointer = dlsym(handle, symbol) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }
}

/// macOS 主显示器硬件亮度控制器（优先 `DisplayServices`，回退 `IOKit`，并支持退出自动恢复）。
///
/// macOS display brightness controller using lazy `dlsym` lookup for `DisplayServices`
/// with `IOKit` fallback, saving and restoring initial brightness automatically.
final class DisplayBrightnessController: @unchecked Sendable {
    private var savedBrightness: Float?

    /// 读取当前主显示器亮度（`0.0..1.0`，不支持的外部显示器返回 `1.0`）。
    ///
    /// Reads the current main display brightness (`0.0..1.0`), defaulting to `1.0`.
    ///
    /// - Returns: 主显示器亮度值（`0.0..1.0`）。Main display brightness in `0.0..1.0`.
    func getBrightness() -> Double {
        if let value = Self.displayServicesBrightness() {
            return Double(value)
        }
        if let value = Self.ioKitBrightness() {
            return Double(value)
        }
        return 1.0
    }

    /// 设置主显示器亮度 `value`（钳制在 `0.0..1.0`），首次修改前保存原始亮度。
    ///
    /// Applies main display brightness `value` (clamped to `0.0..1.0`).
    ///
    /// - Parameter value: 目标亮度值（`0.0..1.0`）。Target brightness (`0.0..1.0`).
    func setBrightness(_ value: Double) {
        let clamped = Float(min(max(value, 0.0), 1.0))
        PlayerConcurrencyHelpers.runOnMainThread { [weak self] in
            guard let self else { return }
            if self.savedBrightness == nil {
                self.savedBrightness = Float(self.getBrightness())
            }
            _ = Self.setDisplayBrightness(clamped)
        }
    }

    /// 恢复首次修改前保存的主显示器亮度。
    ///
    /// Restores the display brightness saved before modification.
    func restore() {
        guard let original = savedBrightness else { return }
        savedBrightness = nil
        PlayerConcurrencyHelpers.runOnMainThread {
            _ = Self.setDisplayBrightness(original)
        }
    }

    @discardableResult
    private static func setDisplayBrightness(_ value: Float) -> Bool {
        if let set = DisplayBrightnessAPI.displayServicesSet,
           set(CGMainDisplayID(), value) == 0
        {
            return true
        }
        return setIOKitBrightness(value)
    }

    private static func displayServicesBrightness() -> Float? {
        guard let get = DisplayBrightnessAPI.displayServicesGet else { return nil }
        var brightness: Float = 1
        let status = get(CGMainDisplayID(), &brightness)
        return status == 0 ? brightness : nil
    }

    private static func ioKitBrightness() -> Float? {
        guard let get = DisplayBrightnessAPI.ioDisplayGet else { return nil }
        var brightness: Float = 1
        let ok = withDisplayService { service in
            get(service, 0, "brightness" as CFString, &brightness) == KERN_SUCCESS
        }
        return ok == true ? brightness : nil
    }

    private static func setIOKitBrightness(_ value: Float) -> Bool {
        guard let set = DisplayBrightnessAPI.ioDisplaySet else { return false }
        return withDisplayService { service in
            set(service, 0, "brightness" as CFString, value) == KERN_SUCCESS
        } ?? false
    }

    private static func withDisplayService<T>(_ body: (io_service_t) -> T) -> T? {
        var iterator: io_iterator_t = 0
        let port: mach_port_t
        if #available(macOS 12.0, *) {
            port = kIOMainPortDefault
        } else {
            port = kIOMasterPortDefault
        }
        let kr = IOServiceGetMatchingServices(port, IOServiceMatching("IODisplayConnect"), &iterator)
        guard kr == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        let service = IOIteratorNext(iterator)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return body(service)
    }
}
