import Foundation
import AVFoundation
import UserNotifications

/// Custom "new mail" sound. The picked file is copied into app storage; if iOS can use it as a notification
/// sound (.caf/.aiff/.wav, under 30 s) it is also placed in Library/Sounds for background notifications.
enum NotificationSound {
    static let notificationExtensions: Set<String> = ["caf", "aiff", "aif", "wav"]
    private static let defaultsKey = "customSoundFile"
    private static var player: AVAudioPlayer?

    private static var storageDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("LightEmail/Sound", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var librarySoundsDirectory: URL {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Sounds", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var fileName: String? { UserDefaults.standard.string(forKey: defaultsKey) }

    static var fileURL: URL? {
        guard let name = fileName else { return nil }
        let url = storageDirectory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Name usable with UNNotificationSound, or nil when iOS cannot play this file as a notification sound.
    static var notificationSoundName: String? {
        guard let name = fileName,
              FileManager.default.fileExists(atPath: librarySoundsDirectory.appendingPathComponent(name).path)
        else { return nil }
        return name
    }

    enum ImportResult { case ready, foregroundOnly, failed }

    /// Copies the picked file (security-scoped URL) into app storage.
    static func importFile(from source: URL) -> ImportResult {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        reset()
        let name = source.lastPathComponent
        let target = storageDirectory.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: source, to: target)
            guard let probe = try? AVAudioPlayer(contentsOf: target) else {
                try? FileManager.default.removeItem(at: target)
                return .failed
            }
            UserDefaults.standard.set(name, forKey: defaultsKey)
            let ext = target.pathExtension.lowercased()
            if notificationExtensions.contains(ext), probe.duration < 30 {
                try? FileManager.default.copyItem(at: target, to: librarySoundsDirectory.appendingPathComponent(name))
                return .ready
            }
            return .foregroundOnly
        } catch {
            return .failed
        }
    }

    static func reset() {
        if let name = fileName {
            try? FileManager.default.removeItem(at: storageDirectory.appendingPathComponent(name))
            try? FileManager.default.removeItem(at: librarySoundsDirectory.appendingPathComponent(name))
        }
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        player?.stop()
        player = nil
    }

    /// Plays the custom sound; returns false when none is set or it cannot be played.
    @discardableResult
    static func play() -> Bool {
        guard let url = fileURL else { return false }
        try? AVAudioSession.sharedInstance().setCategory(.ambient)
        try? AVAudioSession.sharedInstance().setActive(true)
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return false }
        player = p
        return p.play()
    }

    /// Sound for a local notification posted while the app is in the background.
    static var notificationSound: UNNotificationSound {
        notificationSoundName.map { UNNotificationSound(named: UNNotificationSoundName($0)) } ?? .default
    }
}
