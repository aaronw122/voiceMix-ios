#if canImport(UIKit)
import Foundation
import AVFoundation

/// Thin wrapper over `AVAudioRecorder` that writes AAC `.m4a` to a temp file.
/// Configures and activates the audio session before recording — the default
/// iOS session permits playback but not recording.
public final class AudioRecorder: NSObject {
    public override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSessionInterruption(_:)),
            name: AVAudioSession.interruptionNotification,
            object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    static let maxDurationSeconds: TimeInterval = 180

    /// Everything that exists only for the duration of one take.
    private struct Capture {
        let recorder: AVAudioRecorder
        let url: URL
        /// Wall-clock backstop for the cap if the run-loop timer fires late.
        let startedAt: Date
        let maxDurationTimer: Timer
    }

    /// `.capturing` is our own capture intent: `recorder.isRecording` can already read
    /// false by the time an interruption `.began` arrives, so stop/interrupt/cap logic
    /// gates on this state rather than on the recorder.
    private enum State {
        case idle
        case capturing(Capture)
    }

    private var state: State = .idle

    /// The cap stopped capture. Carries the finished take's file URL.
    var didReachMaxDuration: ((URL) -> Void)?
    /// An `AVAudioSession` interruption (`.began`, e.g. screen lock — an extension
    /// has no background-audio entitlement) stopped capture. Carries the partial
    /// take's file URL so the caller can preserve it on the record screen.
    var didInterruptRecording: ((URL) -> Void)?

    var isRecording: Bool {
        guard case let .capturing(capture) = state else { return false }
        return capture.recorder.isRecording
    }

    func startRecording() throws {
        let session = AVAudioSession.sharedInstance()
        // `.playAndRecord` so we can also do the local playback sanity check.
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true, options: [])

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("voiceMix-recording-\(UUID().uuidString).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]

        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.delegate = self
        recorder.isMeteringEnabled = true
        guard recorder.record() else {
            throw RecorderError.failedToStart
        }

        if case let .capturing(previous) = state {
            previous.maxDurationTimer.invalidate()
        }
        state = .capturing(Capture(recorder: recorder,
                                   url: url,
                                   startedAt: Date(),
                                   maxDurationTimer: makeMaxDurationTimer()))
    }

    /// Trailing capture window held open after the user taps stop, before the AAC file is
    /// finalized. AAC encodes in ~23ms frames and finalizes on `stop()`; stopping the instant
    /// the user finishes speaking intermittently drops the final frame, so the last word goes
    /// missing from the upload (observed with trailing words like "…Elon" — the transcript came
    /// back without them). Keeping the mic open briefly pushes the last word clear of the end so
    /// any dropped final frame is trailing silence, not speech.
    static let stopTailBuffer: TimeInterval = 0.4

    /// Stop after `stopTailBuffer`, keeping the mic open so the final word isn't clipped by AAC
    /// finalization. Pass `tail: false` for an immediate stop when there's no time to wait (e.g.
    /// the app is resigning active and must finalize the file before suspension).
    @discardableResult
    func stopRecording(tail: Bool) async -> URL? {
        if tail, case .capturing = state {
            try? await Task.sleep(nanoseconds: UInt64(Self.stopTailBuffer * 1_000_000_000))
        }
        return stopRecording()
    }

    /// Stops capture and returns the finished file URL, or `nil` if nothing was
    /// capturing (already stopped by the cap, an interruption, or an earlier stop).
    @discardableResult
    func stopRecording() -> URL? {
        guard case let .capturing(capture) = state else { return nil }
        state = .idle
        capture.maxDurationTimer.invalidate()
        capture.recorder.stop()
        // Release the session so other audio (playback bubble) behaves nicely.
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        return capture.url
    }

    /// iOS interrupts an extension's `.playAndRecord` session on lock/background
    /// (no background-audio entitlement). On `.began`, stop cleanly and keep the
    /// partial take — its temp file is flushed and survives the suspension — then
    /// hand the URL back so the caller can restore it on the record screen.
    @objc private func handleSessionInterruption(_ note: Notification) {
        guard case .capturing = state,
              let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: raw) == .began,
              let url = stopRecording() else { return }
        didInterruptRecording?(url)
    }

    /// Whether the active recording has run past the cap by wall-clock time.
    var hasExceededMaxDuration: Bool {
        guard case let .capturing(capture) = state else { return false }
        return Date().timeIntervalSince(capture.startedAt) >= Self.maxDurationSeconds
    }

    /// Current mic level normalized to 0...1 for the live waveform.
    func normalizedLevel() -> Double {
        guard case let .capturing(capture) = state, capture.recorder.isRecording else { return 0 }
        let recorder = capture.recorder
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0)
        guard power.isFinite else { return 0 }

        // AVAudioRecorder reports roughly -80dB...0dB. Bias the curve toward
        // speech so quiet phrases still produce visible bars.
        let clamped = Double(min(max(power, -60), 0))
        let linear = pow(10, clamped / 20)
        return min(1, max(0.04, pow(linear * 3.2, 0.72)))
    }

    enum RecorderError: Error {
        case failedToStart
    }

    /// One-shot cap timer; acts only while still capturing (`stopRecording()` returns
    /// `nil` once idle, and invalidates this timer on every stop).
    private func makeMaxDurationTimer() -> Timer {
        Timer.scheduledTimer(withTimeInterval: Self.maxDurationSeconds,
                             repeats: false) { [weak self] _ in
            guard let self, let url = self.stopRecording() else { return }
            self.didReachMaxDuration?(url)
        }
    }

    // MARK: - Microphone permission

    /// Coarse mic-permission state, normalized across the iOS 17+ and legacy APIs.
    enum MicPermission {
        case granted
        case denied
        case undetermined
    }

    /// Current record-permission state without prompting.
    static var micPermission: MicPermission {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            case .undetermined: return .undetermined
            @unknown default: return .undetermined
            }
        } else {
            switch AVAudioSession.sharedInstance().recordPermission {
            case .granted: return .granted
            case .denied: return .denied
            case .undetermined: return .undetermined
            @unknown default: return .undetermined
            }
        }
    }

}

extension AudioRecorder: AVAudioRecorderDelegate {}
#endif
