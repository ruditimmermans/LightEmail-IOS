import Foundation
import AVFoundation
import UserNotifications

/// Built-in "new mail" notification sound (Ping.wav bundled with the app).
enum NotificationSound {
    static let fileName = "Ping.wav"
    private static var player: AVAudioPlayer?

    static var fileURL: URL? {
        Bundle.main.url(forResource: "Ping", withExtension: "wav")
    }

    /// Plays the built-in sound; returns false when it cannot be played.
    @MainActor
    @discardableResult
    static func play() -> Bool {
        guard let url = fileURL else { return false }
        if !BackgroundAudioKeepAlive.shared.isRunning {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.ambient, options: [.mixWithOthers])
            try? session.setActive(true)
        }
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return false }
        player = p
        return p.play()
    }

    /// Sound for a local notification delivered by iOS.
    static var notificationSound: UNNotificationSound {
        fileURL != nil ? UNNotificationSound(named: UNNotificationSoundName(fileName)) : .default
    }
}
