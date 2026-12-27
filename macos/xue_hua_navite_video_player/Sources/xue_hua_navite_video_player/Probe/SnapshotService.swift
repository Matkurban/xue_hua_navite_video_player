import AVFoundation
import Foundation

/// iOS 当前播放帧异步截图服务（基于 `AVAssetImageGenerator` 并带代际取消保护）。
///
/// iOS video frame snapshot service powered by `AVAssetImageGenerator` with
/// generation-based cancellation safety.
final class SnapshotService: @unchecked Sendable {
    private var snapshotGeneration = 0
    private var activeGenerator: AVAssetImageGenerator?
    private var activeGeneratorId: ObjectIdentifier?

    /// 取消当前所有进行中的截图任务并递增代际号。
    ///
    /// Cancels any active snapshot generation and advances the generation token.
    func cancelAll() {
        snapshotGeneration += 1
        activeGenerator?.cancelAllCGImageGeneration()
        activeGenerator = nil
        activeGeneratorId = nil
    }

    /// 截取指定时间点 `playhead` 的视频帧并编码为 PNG `SnapshotData`。
    ///
    /// Captures the video frame at `playhead` from `asset` as PNG-encoded `SnapshotData`.
    ///
    /// - Parameters:
    ///   - asset: 目标 `AVAsset`。Target `AVAsset`.
    ///   - playhead: 当前播放时间戳。Current playhead `CMTime`.
    /// - Returns: PNG 编码的 `SnapshotData`。PNG-encoded `SnapshotData`.
    func capture(asset: AVAsset, at playhead: CMTime) async throws -> SnapshotData {
        let (generation, generator): (Int, AVAssetImageGenerator) = await MainActor.run {
            snapshotGeneration += 1
            let gen = snapshotGeneration
            let genInstance = AVAssetImageGenerator(asset: asset)
            genInstance.appliesPreferredTrackTransform = true
            genInstance.requestedTimeToleranceBefore = .zero
            genInstance.requestedTimeToleranceAfter = .zero
            activeGenerator = genInstance
            activeGeneratorId = ObjectIdentifier(genInstance)
            return (gen, genInstance)
        }

        let generatorId = ObjectIdentifier(generator)
        if #available(iOS 16.0, macOS 13.0, *) {
            let cgImage: CGImage
            do {
                (cgImage, _) = try await generator.image(at: playhead)
            } catch {
                let cancelled = await MainActor.run { () -> Bool in
                    if activeGeneratorId == generatorId {
                        activeGenerator = nil
                        activeGeneratorId = nil
                    }
                    return generation != snapshotGeneration
                }
                if cancelled {
                    throw PigeonError(
                        code: "CANCELLED",
                        message: "Snapshot superseded by dispose",
                        details: nil
                    )
                }
                throw PigeonError(
                    code: "NO_FRAME",
                    message: error.localizedDescription,
                    details: nil
                )
            }

            let isValid = await MainActor.run { () -> Bool in
                if activeGeneratorId == generatorId {
                    activeGenerator = nil
                    activeGeneratorId = nil
                }
                return generation == snapshotGeneration
            }
            guard isValid else {
                throw PigeonError(
                    code: "CANCELLED",
                    message: "Snapshot superseded by dispose",
                    details: nil
                )
            }
            guard let data = ImageUtils.pngData(from: cgImage) else {
                throw PigeonError(
                    code: "ENCODE_FAIL",
                    message: "Failed to encode PNG",
                    details: nil
                )
            }
            return SnapshotData(bytes: Array(data), dataUri: nil)
        } else {
            return try await withCheckedThrowingContinuation { continuation in
                let gate = OneShotGate()
                let selfBox = WeakBox(self)
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: playhead)]) {
                    _, cgImage, _, status, error in
                    guard gate.tryEnter() else { return }
                    let errorMessage = error?.localizedDescription
                    Task { @MainActor in
                        guard let service = selfBox.value else {
                            continuation.resume(
                                throwing: PigeonError(
                                    code: "CANCELLED",
                                    message: "Snapshot service deallocated",
                                    details: nil
                                )
                            )
                            return
                        }
                        if service.activeGeneratorId == generatorId {
                            service.activeGenerator = nil
                            service.activeGeneratorId = nil
                        }
                        guard generation == service.snapshotGeneration else {
                            continuation.resume(
                                throwing: PigeonError(
                                    code: "CANCELLED",
                                    message: "Snapshot superseded by dispose",
                                    details: nil
                                )
                            )
                            return
                        }
                        guard status == .succeeded, let cgImage else {
                            continuation.resume(
                                throwing: PigeonError(
                                    code: "NO_FRAME",
                                    message: errorMessage ?? "Failed to capture frame",
                                    details: nil
                                )
                            )
                            return
                        }
                        DispatchQueue.global(qos: .userInitiated).async {
                            guard let data = ImageUtils.pngData(from: cgImage) else {
                                continuation.resume(
                                    throwing: PigeonError(
                                        code: "ENCODE_FAIL",
                                        message: "Failed to encode PNG",
                                        details: nil
                                    )
                                )
                                return
                            }
                            continuation.resume(
                                returning: SnapshotData(bytes: Array(data), dataUri: nil)
                            )
                        }
                    }
                }
            }
        }
    }
}
