import AVFoundation
import UIKit

/// iOS 音频会话与前后台中断生命周期管理器。
///
/// Manages `AVAudioSession` playback category activation and observes audio interruptions
/// and app background transitions on iOS.
final class AudioSessionManager {
    private var interruptionObserver: NSObjectProtocol?
    private var backgroundObserver: NSObjectProtocol?

    /// 配置 `AVAudioSession` 为 `.playback` / `.moviePlayback` 并激活会话。
    ///
    /// Configures `AVAudioSession` for movie playback and activates it.
    func configureSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        try? session.setActive(true)
    }

    /// 注册音频打断与应用退后台通知监听，触发时调用 `onPauseIfNotCasting`。
    ///
    /// Starts observing audio session interruptions and background transitions.
    ///
    /// - Parameter onPauseIfNotCasting: 需要在非 AirPlay 投屏状态下暂停本地播放的回调。
    ///   Callback invoked to pause local playback unless actively AirPlay casting.
    func startObserving(onPauseIfNotCasting: @escaping () -> Void) {
        stopObserving()
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { notification in
            guard let info = notification.userInfo,
                  let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw),
                  type == .began
            else { return }
            onPauseIfNotCasting()
        }
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            onPauseIfNotCasting()
        }
    }

    /// 注销音频打断与退后台通知监听器。
    ///
    /// Removes all registered audio interruption and background notification observers.
    func stopObserving() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
            self.interruptionObserver = nil
        }
        if let backgroundObserver {
            NotificationCenter.default.removeObserver(backgroundObserver)
            self.backgroundObserver = nil
        }
    }
}
