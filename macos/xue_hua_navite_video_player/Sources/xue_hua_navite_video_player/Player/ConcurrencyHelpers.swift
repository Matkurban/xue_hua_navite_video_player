import Foundation

/// 跨并发闭包安全弱引用包装器（用于避免 `Sendable` 闭包强引用循环）。
///
/// Sendable weak-reference box avoiding strong capture cycles inside async closures.
final class WeakBox<Value: AnyObject>: @unchecked Sendable {
    /// 被弱引用的对象实例。Weakly referenced object instance.
    weak var value: Value?

    /// 创建弱引用包装器。
    ///
    /// Creates a `WeakBox` holding a weak reference to `value`.
    ///
    /// - Parameter value: 目标引用对象。Target reference object.
    init(_ value: Value?) {
        self.value = value
    }
}

/// 线程安全的一次性准入闸门（保证异步 `CheckedContinuation` 严格只恢复一次）。
///
/// Thread-safe one-shot gate guaranteeing that an async continuation resumes at most once.
final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false

    /// 尝试进入一次性闸门。
    ///
    /// Attempts to enter the gate for the first and only time.
    ///
    /// - Returns: 首次进入返回 `true`，后续所有调用均返回 `false`。`true` once; `false` thereafter.
    func tryEnter() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if entered { return false }
        entered = true
        return true
    }
}

/// 媒体 URL 解析与 HTTP 请求头规范化辅助工具集。
///
/// Shared helpers for HTTP header normalization, URL parsing, and main-thread dispatch.
enum PlayerConcurrencyHelpers {
    /// 清洗自定义 HTTP 请求头映射，去除键名前后空白并忽略空键。
    ///
    /// Normalizes a raw HTTP header dictionary by trimming keys and dropping blanks.
    ///
    /// - Parameter raw: 原始请求头字典。Raw HTTP header dictionary.
    /// - Returns: 清洗后的非空字典，或 `nil`。Normalized non-empty dictionary, or `nil`.
    static func normalizeHeaders(_ raw: [String: String]?) -> [String: String]? {
        guard let raw, !raw.isEmpty else { return nil }
        var out: [String: String] = [:]
        for (k, v) in raw {
            let key = k.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                out[key] = v
            }
        }
        return out.isEmpty ? nil : out
    }

    /// 将媒体地址字符串解析为 `URL`（自动兼容无 scheme 的本地文件路径）。
    ///
    /// Parses `raw` into a `URL`, falling back to `URL(fileURLWithPath:)` when scheme is absent.
    ///
    /// - Parameter raw: 原始 URL 或本地文件路径。Raw URL string or file path.
    /// - Returns: 解析得到的 `URL` 或 `nil`。Parsed `URL` or `nil`.
    static func mediaURL(from raw: String) -> URL? {
        if let url = URL(string: raw), url.scheme != nil {
            return url
        }
        return URL(fileURLWithPath: raw)
    }

    /// 确保闭包在主线程上执行（若已在主线程则同步执行，否则异步投递）。
    ///
    /// Executes `block` synchronously if already on the main thread, otherwise dispatches asynchronously.
    ///
    /// - Parameter block: 待在主线程执行的闭包。Closure to execute on the main thread.
    static func runOnMainThread(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
