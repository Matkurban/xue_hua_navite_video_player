import Cocoa
import CoreGraphics
import Foundation

/// macOS 图像处理工具集：提供 Rec.601 平均亮度计算、`NSBitmapImageRep` PNG 编码与封面缓存修剪。
///
/// macOS image utility helpers providing Rec.601 average luminance computation,
/// `NSBitmapImageRep` PNG encoding, and cover-frame cache trimming.
enum ImageUtils {
    /// 将 `CGImage` 编码为 PNG 二进制数据。
    ///
    /// Encodes `cgImage` as PNG `Data` using `NSBitmapImageRep`.
    ///
    /// - Parameter cgImage: 目标 `CGImage`。Target `CGImage`.
    /// - Returns: PNG 二进制数据，失败返回 `nil`。PNG `Data` or `nil`.
    static func pngData(from cgImage: CGImage) -> Data? {
        NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
    }

    /// 将 `CGImage` 编码为 PNG 并写入指定路径 `path`。
    ///
    /// Encodes `cgImage` as PNG and writes it to `path`.
    ///
    /// - Parameters:
    ///   - cgImage: 目标 `CGImage`。Target `CGImage`.
    ///   - path: 输出文件绝对路径。Destination file path.
    /// - Returns: 写入成功返回 `true`，否则返回 `false`。`true` if written successfully.
    static func writePNG(cgImage: CGImage, to path: String) -> Bool {
        guard let data = pngData(from: cgImage) else { return false }
        return (try? data.write(to: URL(fileURLWithPath: path))) != nil
    }

    /// 将 `CGImage` 降采样至 64×64 并按 Rec.601 公式计算平均亮度（`0.0..1.0`）。
    ///
    /// Computes average Rec.601 luminance (`0.0..1.0`) by downsampling `cgImage` to 64×64.
    ///
    /// - Parameter cgImage: 目标 `CGImage`。Target `CGImage`.
    /// - Returns: 平均亮度浮点值（`0.0..1.0`）。Average luminance in `0.0..1.0`.
    static func averageBrightness(cgImage: CGImage) -> Double {
        let w = 64
        let h = 64
        let bytesPerRow = w * 4
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: &data,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return 0
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        var total: Double = 0
        let pixelCount = w * h
        for i in 0..<pixelCount {
            let r = Double(data[i * 4]) / 255.0
            let g = Double(data[i * 4 + 1]) / 255.0
            let b = Double(data[i * 4 + 2]) / 255.0
            total += 0.299 * r + 0.587 * g + 0.114 * b
        }
        return total / Double(pixelCount)
    }

    /// 修剪封面输出目录，仅保留最近修改的 `keep` 张封面 PNG 文件。
    ///
    /// Trims cover PNG files in `outputDir`, keeping at most `keep` newest files.
    ///
    /// - Parameters:
    ///   - outputDir: 封面输出目录路径。Cover output directory path.
    ///   - keep: 允许保留的最大文件数量，默认 `40`。Maximum retained cover files.
    static func trimCoverCache(in outputDir: String, keep: Int = 40) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(atPath: outputDir) else { return }
        let covers = items.filter { $0.hasPrefix("cover-") && $0.hasSuffix(".png") }
        guard covers.count > keep else { return }
        let urls = covers.map { (outputDir as NSString).appendingPathComponent($0) }
            .compactMap { path -> (String, Date)? in
                let attrs = try? fm.attributesOfItem(atPath: path)
                let date = attrs?[.modificationDate] as? Date ?? .distantPast
                return (path, date)
            }
            .sorted { $0.1 < $1.1 }
        let extra = urls.count - keep
        guard extra > 0 else { return }
        for i in 0..<extra {
            try? fm.removeItem(atPath: urls[i].0)
        }
    }
}
