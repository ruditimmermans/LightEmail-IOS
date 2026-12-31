import Foundation
import AVFoundation
import os

/// Keeps the app awake in the background using a silent audio loop with `.playback` + `.mixWithOthers`
/// so IMAP IDLE can stay connected and deliver new email notifications immediately without a push server.
@MainActor
final class BackgroundAudioKeepAlive {
    static let shared = BackgroundAudioKeepAlive()

    private static let logger = Logger(subsystem: "com.light.lightemail", category: "BackgroundKeepAlive")
    private static let silentWavData: Data = makeSilentWavData()

    private(set) var isRunning = false
    var onPlaybackRecovered: (() -> Void)?
    private var isEnabled = false
    private var player: AVAudioPlayer?
    private var observers: [NSObjectProtocol] = []
    private var retryTask: Task<Void, Never>?

    private init() {}

    func start() {
        isEnabled = true
        installObserversIfNeeded()
        ensurePlaying()
    }

    func stop() {
        let wasActive = isEnabled || isRunning || player != nil
        isEnabled = false
        retryTask?.cancel()
        retryTask = nil
        player?.stop()
        player = nil
        isRunning = false
        if wasActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    func ensurePlaying() {
        guard isEnabled else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            isRunning = false
            Self.logger.error("Failed to activate keep-alive audio session: \(error.localizedDescription, privacy: .public)")
            return
        }

        if player == nil {
            do {
                let p = try AVAudioPlayer(data: Self.silentWavData)
                p.numberOfLoops = -1
                p.volume = 0.01
                p.prepareToPlay()
                player = p
            } catch {
                isRunning = false
                Self.logger.error("Failed to create keep-alive audio player: \(error.localizedDescription, privacy: .public)")
                return
            }
        }

        if let player, !player.isPlaying {
            _ = player.play()
        }
        isRunning = player?.isPlaying == true
        if !isRunning {
            Self.logger.warning("Keep-alive audio player did not enter playing state")
        }
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default

        observers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let typeRaw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeRaw: typeRaw)
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isEnabled else { return }
                if self.player?.isPlaying != true {
                    let wasRunning = self.isRunning
                    self.ensurePlaying()
                    if self.isRunning && !wasRunning {
                        self.onPlaybackRecovered?()
                    }
                }
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.player = nil
                self.isRunning = false
                if self.isEnabled {
                    self.ensurePlaying()
                    if self.isRunning {
                        self.onPlaybackRecovered?()
                    }
                }
            }
        })
    }

    private func handleInterruption(typeRaw: UInt?) {
        guard let typeRaw, let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        switch type {
        case .began:
            retryTask?.cancel()
            retryTask = nil
            isRunning = false
        case .ended:
            guard isEnabled else { return }
            retryTask?.cancel()
            ensurePlaying()
            if isRunning {
                onPlaybackRecovered?()
            } else {
                retryTask = Task { @MainActor [weak self] in
                    for delay in [1_500_000_000 as UInt64, 3_000_000_000 as UInt64] {
                        try? await Task.sleep(nanoseconds: delay)
                        guard let self, !Task.isCancelled, self.isEnabled, !self.isRunning else { return }
                        self.ensurePlaying()
                        if self.isRunning {
                            self.onPlaybackRecovered?()
                            return
                        }
                    }
                }
            }
        @unknown default:
            break
        }
    }

    /// Generates a 1-second 8 kHz 16-bit mono WAV containing an inaudible ±1 LSB sine wave
    /// so iOS does not optimize away an all-zero/muted audio stream.
    private static func makeSilentWavData() -> Data {
        let sampleRate: UInt32 = 8_000
        let channels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let sampleCount = Int(sampleRate)
        let dataSize = UInt32(sampleCount * Int(bitsPerSample / 8) * Int(channels))
        let riffSize = UInt32(36) + dataSize
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)

        var data = Data()
        data.reserveCapacity(44 + Int(dataSize))

        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        data.append(contentsOf: "RIFF".utf8)
        appendLE(riffSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))       // PCM subchunk size
        appendLE(UInt16(1))        // PCM audio format
        appendLE(channels)
        appendLE(sampleRate)
        appendLE(byteRate)
        appendLE(blockAlign)
        appendLE(bitsPerSample)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)

        for i in 0..<sampleCount {
            let phase = (2.0 * Double.pi * Double(i)) / Double(sampleCount)
            let sample = Int16((sin(phase) * 1.0).rounded())
            appendLE(sample)
        }

        return data
    }
}
