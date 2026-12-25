#if canImport(UIKit)
import SwiftUI
import AVFoundation
import os

@MainActor
public final class VoiceTransformViewModel: NSObject, ObservableObject {
    /// Screen the view renders; a read-only projection of `phase`.
    enum Step {
        case persona
        case record
        case transforming
        /// Sub-state of the processing screen: the GPU was busy (503), so we sit
        /// on a live countdown and auto-resubmit instead of returning to record.
        case queued
        case review
    }

    private struct PreparedClip {
        let audioURL: URL
        let videoURL: URL
    }

    /// Sub-states of the record screen.
    private enum RecordState {
        case idle
        case recording
        /// Stop tapped; the mic stays open for `AudioRecorder.stopTailBuffer` before the
        /// take is finalized and handed to conversion. Still shown as recording.
        case stopping
        /// A finished take kept for a manual convert tap (transient failure, interruption,
        /// queue cancel/give-up). `resumeOnActivate`: background expiry cancelled its
        /// conversion, so the next activation retries it automatically.
        case takeReady(URL, resumeOnActivate: Bool)
    }

    /// 503 auto-retry budget for one take (in-memory only — suspended scope). Carried
    /// from `.queued` into the resubmit's `.transforming` so a fresh 503 keeps counting;
    /// any other outcome drops it, and a manual convert tap starts a fresh one.
    private struct QueueBudget {
        let recordedURL: URL
        /// Anchored on first entering `.queued`; drives the 4-minute ceiling.
        let firstQueuedAt: Date
        /// Count of 503s seen; drives the 4-attempt ceiling.
        var attempts: Int
    }

    private struct Conversion {
        /// Identity of this conversion; stale tasks/waiters compare it and no-op.
        let token: UUID
        let task: Task<Void, Never>
        let recordedURL: URL
        /// Non-nil when this is a resubmit from `.queued`.
        let queueBudget: QueueBudget?
    }

    /// Single source of truth for the flow. Leaving a phase drops its data; side
    /// effects (timers, task, mic) are torn down in one place by `transition(to:)`.
    private enum Phase {
        case persona
        case record(RecordState)
        case transforming(Conversion)
        /// `deadline`: wall-clock time (anchor + eta + jitter) the countdown resubmits at.
        case queued(QueueBudget, deadline: Date)
        case review(PreparedClip)

        /// The mic is open (including the stop tail).
        var isCapturing: Bool {
            switch self {
            case .record(.recording), .record(.stopping): return true
            default: return false
            }
        }
    }

    @Published private var phase: Phase = .persona
    @Published var selectedPersona: VoicePersona = VoicePersona.all[0]
    @Published var seconds: TimeInterval = 0
    @Published var waveformBars: [Double] = Array(repeating: 0.16, count: 54)
    @Published var statusLine = "Tap to record"
    @Published var playProgress: Double = 0
    @Published var isPlaying = false
    @Published var isSending = false

    var step: Step {
        switch phase {
        case .persona: return .persona
        case .record: return .record
        case .transforming: return .transforming
        case .queued: return .queued
        case .review: return .review
        }
    }

    /// True while the mic is open, including the stop tail.
    var isRecording: Bool { phase.isCapturing }

    public var onDismiss: (() -> Void)?
    public var onInsert: ((URL, @escaping (Error?) -> Void) -> Void)?

    private let log = Logger(subsystem: "com.aaron.voiceMixer", category: "flow")
    private let service: ConvertService
    private let recorder: AudioRecorder
    /// Live while capturing (`.recording` / `.stopping`).
    private var recordTimer: Timer?
    private var levelTimer: Timer?
    /// Live while `.transforming` with the cycling statuses.
    private var statusTimer: Timer?
    /// Live while `.queued`.
    private var queuedTimer: Timer?
    private var playbackTimer: Timer?
    private var audioPlayer: AVAudioPlayer?
    private var statusIndex = 0

    private let transformStatuses = [
        "Uploading your voice…",
        "Applying voice model…",
        "Rendering new audio…",
    ]

    public init(service: ConvertService, recorder: AudioRecorder = AudioRecorder()) {
        self.service = service
        self.recorder = recorder
        super.init()
        recorder.didReachMaxDuration = { [weak self] recordedURL in
            Task { @MainActor in
                self?.recordingReachedMaxDuration(recordedURL)
            }
        }
        recorder.didInterruptRecording = { [weak self] recordedURL in
            Task { @MainActor in
                self?.recordingInterrupted(recordedURL)
            }
        }
    }

    /// No conversion to cancel here: a running conversion task holds `self` strongly
    /// until it finishes, so the model can't deinit under one.
    deinit {
        recordTimer?.invalidate()
        levelTimer?.invalidate()
        statusTimer?.invalidate()
        playbackTimer?.invalidate()
        queuedTimer?.invalidate()
        audioPlayer?.stop()
    }

    // MARK: - Phase transitions

    private func transition(to next: Phase) {
        tearDown(leaving: phase, entering: next)
        phase = next
    }

    /// Tears down the side effects owned by `old`. The only place timers, the
    /// conversion task, and an open mic are released on a phase change.
    private func tearDown(leaving old: Phase, entering next: Phase) {
        switch old {
        case .record(.recording), .record(.stopping):
            guard !next.isCapturing else { return }  // recording → stopping keeps the mic and timers
            stopRecordingTimers()
            // Abandoned mid-take (Back / collapse / dismiss). No-op when the take was
            // already finalized by the stop tail, resign, the cap, or an interruption.
            recorder.stopRecording()
        case let .transforming(conversion):
            // Dropping the phase invalidates the token; cancel so the task and its
            // background waiter wind down. Harmless when the task is the caller.
            conversion.task.cancel()
            stopStatusTimer()
        case .queued:
            queuedTimer?.invalidate()
            queuedTimer = nil
        case .persona, .record(.idle), .record(.takeReady), .review:
            break
        }
    }

    private func currentConversion(_ token: UUID) -> Conversion? {
        guard case let .transforming(conversion) = phase, conversion.token == token else { return nil }
        return conversion
    }

    private func showRecordScreen(_ state: RecordState, status: String) {
        transition(to: .record(state))
        statusLine = status
    }

    // MARK: - Host lifecycle

    public func cancel() {
        stopPlayback()
        transition(to: .persona)
        onDismiss?()
    }

    /// Collapsing to compact preserves an in-flight/ready conversion; only idle steps reset.
    /// `.persona` is already the reset state — collapsing there must NOT route through
    /// goBack()->cancel()->onDismiss, which fires a redundant requestPresentationStyle(.compact)
    /// mid-transition and leaves the sheet stuck half-expanded on the next re-open.
    public func handlePresentationCollapse() {
        switch phase {
        case .persona, .transforming, .review:
            return
        case .record:
            goBack()
        case .queued:
            // Collapse is a separate interruption vector: re-drive the countdown
            // through the same resume routine as foreground (item 4).
            resumeQueuedIfNeeded()
        }
    }

    /// Re-drive work that a suspend froze. Queued countdowns/resubmits are re-armed
    /// off the in-memory anchor; a background-expiry-cancelled convert is retried.
    public func handleDidBecomeActive() {
        switch phase {
        case .queued:
            resumeQueuedIfNeeded()
        case let .record(.takeReady(retryURL, resumeOnActivate: true)):
            startConversion(from: retryURL)
        default:
            break
        }
    }

    /// On resign (dim/lock/app-switch) never cancel an in-flight conversion. Don't
    /// deactivate the session under an active recording — an extension can't record
    /// while suspended, so stop cleanly and KEEP the partial take (item 6) rather
    /// than firing a doomed background convert.
    public func handleResignActivePreservingConversion() {
        if phase.isCapturing {
            // `nil`: the cap or an interruption already finalized the take; its
            // pending callback settles the phase.
            if let recordedURL = recorder.stopRecording() {
                preserveInterruptedRecording(recordedURL)
            }
        } else if isPlaying {
            stopPlayback()
        }
    }

    // MARK: - User actions

    func nextFromPersona() {
        showRecordScreen(.idle, status: "Tap to record")
        seedWaveform()
    }

    public func goBack() {
        stopPlayback()
        switch phase {
        case .persona:
            cancel()
        case .record:
            transition(to: .persona)
        case .transforming, .review:
            showRecordScreen(.idle, status: "Tap to record")
        case .queued:
            cancelQueued()
        }
    }

    func recordButtonTapped() {
        guard case let .record(state) = phase else { return }
        switch state {
        case .idle:
            beginRecording()
        case .recording:
            stopAndConvert()
        case .stopping:
            break  // already finalizing this take
        case let .takeReady(retryURL, _):
            // Manual retry after a transient failure, interruption, or queue
            // cancel/give-up. A manual tap starts a fresh queue budget.
            startConversion(from: retryURL)
        }
    }

    func redo() {
        stopPlayback()
        showRecordScreen(.idle, status: "Tap to record")
        seedWaveform()
    }

    func togglePlayback() {
        guard case let .review(clip) = phase else { return }
        if isPlaying {
            stopPlayback(resetProgress: true)
            return
        }

        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
            try AVAudioSession.sharedInstance().setActive(true)
            let player = try AVAudioPlayer(contentsOf: clip.audioURL)
            player.delegate = self
            player.prepareToPlay()
            player.play()
            audioPlayer = player
            isPlaying = true
            playProgress = 0
            startPlaybackTimer()
        } catch {
            log.error("PLAYBACK: failed \(error.localizedDescription)")
            statusLine = "Preview failed"
        }
    }

    func send() {
        guard case let .review(clip) = phase, let onInsert else {
            statusLine = "Nothing to send"
            return
        }

        stopPlayback()
        isSending = true
        statusLine = "Inserting…"
        onInsert(clip.videoURL) { [weak self] error in
            Task { @MainActor in
                self?.handleInsertCompletion(error)
            }
        }
    }

    private func handleInsertCompletion(_ error: Error?) {
        isSending = false
        if let error {
            handleInsertFailure(error)
        } else {
            handleInsertSuccess()
        }
    }

    private func handleInsertFailure(_ error: Error) {
        log.error("SEND: insertAttachment error \(error.localizedDescription)")
        statusLine = "Insert failed: \(error.localizedDescription)"
    }

    private func handleInsertSuccess() {
        log.info("SEND: insertAttachment completed")
        statusLine = "Added to message — tap Send in Messages"
        transition(to: .persona)
        seedWaveform()
        onDismiss?()
    }

    // MARK: - Recording

    private func beginRecording() {
        stopPlayback()

        switch AudioRecorder.micPermission {
        case .granted:
            startRecordingFlow()
        case .denied, .undetermined:
            statusLine = "Open the voiceMix app to enable microphone access"
        }
    }

    private func startRecordingFlow() {
        do {
            try recorder.startRecording()
            log.info("REC: startRecording success")
            seconds = 0
            transition(to: .record(.recording))
            statusLine = "Tap to stop"
            waveformBars = Array(repeating: 0.10, count: 54)
            startRecordingTimers()
        } catch {
            log.error("REC: startRecording threw \(error.localizedDescription)")
            statusLine = "Couldn't start recording"
        }
    }

    /// Keeps the mic open ~0.4s after stop so the final word isn't clipped by AAC
    /// finalization (see `AudioRecorder.stopRecording(tail:)`), then converts the take.
    /// `.stopping` is the handoff guard: whoever leaves it first owns the take.
    private func stopAndConvert() {
        // Read the wall-clock backstop before stopping clears the start time:
        // if the run-loop cap timer fired late (e.g. extension suspended), the
        // clip may have run past the cap and is enforced downstream by size.
        if recorder.hasExceededMaxDuration {
            log.info("REC: stop with clip past max duration (timer delivered late)")
        }
        transition(to: .record(.stopping))
        Task { @MainActor [weak self] in
            guard let self else { return }
            let recordedURL = await self.recorder.stopRecording(tail: true)
            // Left `.stopping` during the tail (Back / collapse / resign / cap /
            // interruption): that path already settled the take.
            guard case .record(.stopping) = self.phase else { return }
            // `nil` while still stopping: the cap or an interruption finalized the
            // take during the tail and its callback (already queued) delivers it.
            guard let recordedURL else { return }
            self.startConversion(from: recordedURL)
        }
    }

    private func recordingReachedMaxDuration(_ recordedURL: URL) {
        guard phase.isCapturing else { return }
        startConversion(from: recordedURL)
    }

    /// An `AVAudioSession` interruption stopped capture (lock/background) (item 6).
    private func recordingInterrupted(_ recordedURL: URL) {
        guard phase.isCapturing else { return }
        preserveInterruptedRecording(recordedURL)
    }

    /// Keep the partial take on the record screen so the user can convert or re-record.
    private func preserveInterruptedRecording(_ recordedURL: URL) {
        showRecordScreen(.takeReady(recordedURL, resumeOnActivate: false), status: "Ready — tap to convert")
    }

    // MARK: - Conversion

    /// Conservative client-side ceiling on the recorded upload, mirroring the
    /// backend's 10 MiB convert limit (`LiveConvertService.maxUploadBytes`). At
    /// 180s the mp4 encode is the app's #1 crash path, so we fail fast here
    /// rather than attempt a doomed upload + encode for an oversized take.
    private static let maxRecordingBytes = 10 * 1024 * 1024

    /// `queueBudget`: non-nil for a resubmit from `.queued`, which shows a fixed
    /// "Converting…" in place of the cycling transform statuses.
    private func startConversion(from recordedURL: URL, queueBudget: QueueBudget? = nil) {
        // Fail fast on an oversized take before the upload + heavy mp4 encode.
        if let size = try? FileManager.default.attributesOfItem(atPath: recordedURL.path)[.size] as? Int,
           size > Self.maxRecordingBytes {
            log.error("CONVERT: recording too large \(size) bytes > \(Self.maxRecordingBytes)")
            handleConversionFailure(ConvertServiceError.fileTooLarge(bytes: size),
                                    recordedURL: recordedURL,
                                    queueBudget: queueBudget)
            return
        }

        let token = UUID()
        // Runs on the main actor, so it can't observe `phase` before the
        // transition below installs this conversion.
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let clip = try await self.prepareClip(from: recordedURL)
                try Task.checkCancellation()
                guard self.currentConversion(token) != nil else { return }
                self.finishConversion(with: clip)
            } catch is CancellationError {
                guard let conversion = self.currentConversion(token) else { return }
                self.handleConversionCancellation(recordedURL: conversion.recordedURL)
            } catch {
                guard let conversion = self.currentConversion(token) else { return }
                self.log.error("CONVERT: failed \(String(describing: error))")
                self.handleConversionFailure(error,
                                             recordedURL: conversion.recordedURL,
                                             queueBudget: conversion.queueBudget)
            }
        }
        transition(to: .transforming(Conversion(token: token,
                                                task: task,
                                                recordedURL: recordedURL,
                                                queueBudget: queueBudget)))
        statusIndex = 0
        if queueBudget != nil {
            statusLine = "Converting…"
        } else {
            statusLine = transformStatuses[0]
            startStatusTimer()
        }

        Self.holdBackgroundActivity(for: task, token: token, isCurrent: { [weak self] in
            await MainActor.run { [weak self] in self?.currentConversion(token) != nil }
        })
    }

    /// Best-effort background window for the encode if the screen dims/locks
    /// (`performExpiringActivity` is the extension-legal `beginBackgroundTask`).
    /// Cancels the task on expiry; does not prevent jetsam.
    private static func holdBackgroundActivity(for task: Task<Void, Never>,
                                              token: UUID,
                                              isCurrent: @escaping @Sendable () async -> Bool) {
        ProcessInfo.processInfo.performExpiringActivity(withReason: "voiceMix conversion") { expired in
            if expired {
                task.cancel()
                return
            }
            dispatchPrecondition(condition: .notOnQueue(.main))

            // Hold the assertion (block this background queue) until conversion ends.
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                guard await isCurrent() else { done.signal(); return }
                _ = await task.value
                done.signal()
            }
            _ = done.wait(timeout: .now() + 300)  // PROVISIONAL — exceeds request timeout plus render.
        }
    }

    private func finishConversion(with clip: PreparedClip) {
        transition(to: .review(clip))
        statusLine = "Transformed · \(formattedDuration)"
    }

    /// Reached only when background expiry cancels an in-flight conversion —
    /// voluntary cancels leave `.transforming` first, so the token no longer matches.
    /// Keep the take so the next activation (or a tap) retries it instead of
    /// dead-ending in `.transforming`.
    private func handleConversionCancellation(recordedURL: URL) {
        showRecordScreen(.takeReady(recordedURL, resumeOnActivate: true), status: "Interrupted — tap to retry")
    }

    /// Maps a `ConvertServiceError` to distinct user-visible copy. On transient
    /// failures (502 / lost or timed-out job / network) we KEEP the selected persona and the recorded
    /// clip so the user can retry by tapping record again, rather than being
    /// dropped silently back to an empty record screen.
    private func handleConversionFailure(_ error: Error, recordedURL: URL, queueBudget: QueueBudget?) {
        // 503 busy → enter the queued auto-retry state instead of dead-ending.
        if case let ConvertServiceError.busy(retryAfter) = error {
            enterQueued(retryAfter: retryAfter, recordedURL: recordedURL, budget: queueBudget)
            return
        }

        let status: String
        let transient: Bool
        switch error {
        case ConvertServiceError.httpStatus(404, _):
            status = "Voice unavailable — try another"
            transient = false
        case ConvertServiceError.httpStatus(413, _),
             ConvertServiceError.httpStatus(422, _),
             ConvertServiceError.fileTooLarge:
            status = "Recording too long or large"
            transient = false
        case ConvertServiceError.httpStatus(502, _),
             ConvertServiceError.jobLost,
             ConvertServiceError.jobTimedOut:
            status = "Voice engine busy — tap to retry"
            transient = true
        case ConvertServiceError.network:
            status = "No connection — tap to retry"
            transient = true
        case ConvertServiceError.httpStatus(let code, _):
            status = "Convert failed (\(code))"
            transient = false
        default:
            status = "Convert failed"
            transient = false
        }

        // Always return to the record screen so the user can act on the status.
        // The persona is never reset here. On transient failures we keep the
        // recording around so a retry doesn't require re-recording.
        showRecordScreen(transient ? .takeReady(recordedURL, resumeOnActivate: false) : .idle, status: status)
    }

    // MARK: - Queued auto-retry (503 busy)

    /// Enter `.queued` after a 503. Anchors a new budget unless this was a queued
    /// resubmit, counts the attempt, and either gives up or starts a countdown.
    private func enterQueued(retryAfter: Int, recordedURL: URL, budget: QueueBudget?) {
        let now = Date()
        var budget = budget ?? QueueBudget(recordedURL: recordedURL, firstQueuedAt: now, attempts: 0)
        budget.attempts += 1
        if QueuedRetryPolicy.shouldGiveUp(attempts: budget.attempts,
                                          firstQueuedAt: budget.firstQueuedAt,
                                          now: now) {
            returnToRecordKeepingTake(budget.recordedURL)
            return
        }
        let jitter = Double.random(in: 0...QueuedRetryPolicy.maxJitterSeconds)
        let deadline = QueuedRetryPolicy.deadline(anchor: now, eta: retryAfter, jitter: jitter)
        transition(to: .queued(budget, deadline: deadline))
        armQueuedCountdown()
    }

    /// (Re)arm the 1s display/resubmit timer. Also runs one tick immediately so a
    /// resume where the deadline already passed resubmits without waiting a second.
    private func armQueuedCountdown() {
        queuedTimer?.invalidate()
        queuedTimer = nil
        if evaluateQueuedTick() { return }  // terminated (resubmit / give-up)
        queuedTimer = scheduledMainActorTimer(interval: 1.0) { model in
            _ = model.evaluateQueuedTick()
        }
    }

    /// One countdown evaluation. Returns true if the countdown ended (resubmit or
    /// give-up), false if it refreshed the display and should keep ticking.
    @discardableResult
    private func evaluateQueuedTick() -> Bool {
        guard case let .queued(budget, deadline) = phase else { return true }
        if QueuedRetryPolicy.budgetExhausted(firstQueuedAt: budget.firstQueuedAt) {
            returnToRecordKeepingTake(budget.recordedURL)
            return true
        }
        let remaining = QueuedRetryPolicy.remaining(deadline: deadline)
        if remaining <= 0 {
            // Resubmit the kept take, carrying the budget: a fresh 503 re-enters
            // `.queued` (via `handleConversionFailure`) and increments attempts.
            startConversion(from: budget.recordedURL, queueBudget: budget)
            return true
        }
        statusLine = "Queued — about \(QueuedRetryPolicy.displaySeconds(remaining: remaining))s"
        return false
    }

    /// Shared foreground/collapse resume path: re-arm the frozen countdown off the
    /// in-memory anchor (recomputes remaining; resubmits immediately if overdue).
    private func resumeQueuedIfNeeded() {
        guard case .queued = phase else { return }
        armQueuedCountdown()
    }

    /// User-tapped Cancel on the queued screen (item 7): drop the pending resubmit
    /// and return to record with the take kept.
    func cancelQueued() {
        guard case let .queued(budget, _) = phase else { return }
        returnToRecordKeepingTake(budget.recordedURL)
    }

    /// Land back on the record screen keeping the take for a manual convert. Used by
    /// the budget/attempt fallback (item 3) and Cancel (item 7) — one neutral copy.
    private func returnToRecordKeepingTake(_ recordedURL: URL) {
        showRecordScreen(.takeReady(recordedURL, resumeOnActivate: false), status: "Ready — tap to convert")
    }

    private func prepareClip(from recordedURL: URL) async throws -> PreparedClip {
        let t0 = Date()
        let convertedAudioURL = try await service.convert(audioURL: recordedURL,
                                                          voiceId: selectedPersona.voiceId,
                                                          engine: selectedPersona.engine)
        let tAudio = Date()
        try Task.checkCancellation()
        let renderer = WaveformVideoRenderer()
        await updatePreviewWaveform(using: renderer, audioURL: convertedAudioURL)
        let tWave = Date()
        let videoURL = try await renderer.makeVideo(fromAudio: convertedAudioURL,
                                                    personaName: selectedPersona.name)
        let tVideo = Date()

        let ms = { (a: Date, b: Date) in Int(b.timeIntervalSince(a) * 1000) }
        log.info("""
        TIMING engine=\(self.selectedPersona.engine.rawValue, privacy: .public) \
        uploadDownload=\(ms(t0, tAudio), privacy: .public)ms \
        waveform=\(ms(tAudio, tWave), privacy: .public)ms \
        mp4=\(ms(tWave, tVideo), privacy: .public)ms \
        total=\(ms(t0, tVideo), privacy: .public)ms
        """)
        return PreparedClip(audioURL: convertedAudioURL, videoURL: videoURL)
    }

    private func updatePreviewWaveform(using renderer: WaveformVideoRenderer, audioURL: URL) async {
        let sentAudioBars = await renderer.displayBars(fromAudio: audioURL)
        if !sentAudioBars.isEmpty {
            waveformBars = sentAudioBars
        }
    }

    // MARK: - Timers

    private func scheduledMainActorTimer(interval: TimeInterval,
                                         tick: @escaping @MainActor (VoiceTransformViewModel) -> Void) -> Timer {
        Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                tick(self)
            }
        }
    }

    private func startRecordingTimers() {
        recordTimer?.invalidate()
        levelTimer?.invalidate()

        recordTimer = scheduledMainActorTimer(interval: 0.1) { model in
            guard model.isRecording else { return }
            model.seconds += 0.1
        }

        levelTimer = scheduledMainActorTimer(interval: 0.1) { model in
            guard model.isRecording else { return }
            model.pushLiveLevel(model.recorder.normalizedLevel())
        }
    }

    private func stopRecordingTimers() {
        recordTimer?.invalidate()
        levelTimer?.invalidate()
        recordTimer = nil
        levelTimer = nil
    }

    private func startStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = scheduledMainActorTimer(interval: 0.85) { model in
            model.statusIndex = min(model.statusIndex + 1, model.transformStatuses.count - 1)
            model.statusLine = model.transformStatuses[model.statusIndex]
        }
    }

    private func stopStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = nil
    }

    private func startPlaybackTimer() {
        playbackTimer?.invalidate()
        playbackTimer = scheduledMainActorTimer(interval: 1.0 / 20.0) { model in
            guard let player = model.audioPlayer else { return }
            if player.duration > 0 {
                model.playProgress = min(1, player.currentTime / player.duration)
            }
            if !player.isPlaying {
                model.audioPlayerDidFinishPlaying(player, successfully: true)
            }
        }
    }

    private func stopPlayback(resetProgress: Bool = false) {
        audioPlayer?.stop()
        audioPlayer = nil
        playbackTimer?.invalidate()
        playbackTimer = nil
        isPlaying = false
        if resetProgress {
            playProgress = 0
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    private func pushLiveLevel(_ level: Double) {
        let animated = min(1, max(0.05, level + Double.random(in: -0.025...0.035)))
        waveformBars.append(animated)
        if waveformBars.count > 54 {
            waveformBars.removeFirst(waveformBars.count - 54)
        }
    }

    private func seedWaveform() {
        waveformBars = (0..<54).map { index in
            let wave = abs(sin(Double(index) * 0.52) * cos(Double(index) * 0.21))
            return max(0.08, 0.22 + wave * 0.48)
        }
    }

    var formattedDuration: String {
        let total = max(1, Int(seconds.rounded()))
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }
}

extension VoiceTransformViewModel: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            playbackTimer?.invalidate()
            playbackTimer = nil
            audioPlayer = nil
            isPlaying = false
            playProgress = 1
            try? await Task.sleep(nanoseconds: 350_000_000)
            if !isPlaying {
                playProgress = 0
            }
        }
    }
}

public struct VoiceTransformView: View {
    @ObservedObject var model: VoiceTransformViewModel
    @State private var personaScrollPositionID: String?
    @State private var personaAllowsMultiItemScroll = false
    @State private var personaScrollUnlockToken = UUID()

    public init(model: VoiceTransformViewModel) {
        self.model = model
        _personaScrollPositionID = State(initialValue: model.selectedPersona.id)
    }

    public var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x161619), Color(hex: 0x0C0C0E)],
                           startPoint: .top,
                           endPoint: .bottom)
                .ignoresSafeArea()

            Circle()
                .fill(model.selectedPersona.color2.opacity(0.22))
                .blur(radius: 32)
                .frame(width: 300, height: 180)
                .offset(y: -230)

            VStack(spacing: 0) {
                navBar
                    .layoutPriority(1)
                currentPage
                    .animation(.snappy(duration: 0.42), value: pageIndex)
            }
            .padding(.top, 10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Belt-and-suspenders for iOS 16.0–16.3 (below the safeAreaRegions API): don't let
        // the phantom keyboard safe-area region shrink the tray's usable height.
        .ignoresSafeArea(.keyboard)
        .preferredColorScheme(.dark)
    }

    private var pageIndex: Int {
        switch model.step {
        case .persona: return 0
        case .record, .transforming, .queued: return 1
        case .review: return 2
        }
    }

    @ViewBuilder
    private var currentPage: some View {
        switch model.step {
        case .persona:
            personaPage
        case .record, .transforming, .queued:
            recordPage
        case .review:
            reviewPage
        }
    }

    private var title: String {
        switch model.step {
        case .persona: return "Choose a Voice"
        case .record: return model.selectedPersona.name
        case .transforming: return "Transforming"
        case .queued: return "Queued"
        case .review: return "Preview"
        }
    }

    private var navBar: some View {
        ZStack {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)

            HStack {
                leftNav
                Spacer()
                rightNav
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 52)
    }

    @ViewBuilder
    private var leftNav: some View {
        switch model.step {
        case .persona:
            Button("Cancel") { model.cancel() }
                .font(.system(size: 17))
                .foregroundStyle(Color(hex: 0x0A84FF))
        case .record, .review:
            Button { model.goBack() } label: {
                Label("Back", systemImage: "chevron.left")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 17))
            }
            .foregroundStyle(Color(hex: 0x0A84FF))
        case .queued:
            // Escape hatch so the countdown never pins the user (item 7).
            Button("Cancel") { model.cancelQueued() }
                .font(.system(size: 17))
                .foregroundStyle(Color(hex: 0x0A84FF))
        case .transforming:
            EmptyView()
        }
    }

    @ViewBuilder
    private var rightNav: some View {
        switch model.step {
        case .persona:
            Button("Next") { model.nextFromPersona() }
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color(hex: 0xFF9500))
        case .review:
            Button("Send") { model.send() }
                .disabled(model.isSending)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(model.isSending ? .white.opacity(0.28) : Color(hex: 0x0A84FF))
        case .record, .transforming, .queued:
            EmptyView()
        }
    }

    private var personaPage: some View {
        VStack(spacing: 14) {
            personaCarousel

            HStack(spacing: 5) {
                ForEach(VoicePersona.all) { persona in
                    Capsule()
                        .fill(model.selectedPersona == persona ? model.selectedPersona.color2 : .white.opacity(0.22))
                        .frame(width: model.selectedPersona == persona ? 16 : 6, height: 6)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .padding(.vertical, 8)
    }

    private var personaCarousel: some View {
        GeometryReader { geo in
            let cardWidth: CGFloat = 146
            let sidePadding = max(0, (geo.size.width - cardWidth) / 2)
            if #available(iOS 17.0, *) {
                snapCarousel(cardWidth: cardWidth, sidePadding: sidePadding)
            } else {
                legacyCarousel(cardWidth: cardWidth, sidePadding: sidePadding)
            }
        }
        .frame(height: 188)
    }

    @available(iOS 17.0, *)
    private func snapCarousel(cardWidth: CGFloat, sidePadding: CGFloat) -> some View {
        let itemSpacing: CGFloat = 18
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: itemSpacing) {
                    ForEach(VoicePersona.all) { persona in
                        personaButton(persona) {
                            let unlockToken = UUID()
                            personaScrollUnlockToken = unlockToken
                            personaAllowsMultiItemScroll = true
                            withAnimation(.snappy(duration: 0.28)) {
                                personaScrollPositionID = persona.id
                                model.selectedPersona = persona
                                proxy.scrollTo(persona.id, anchor: .center)
                            }
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 420_000_000)
                                if personaScrollUnlockToken == unlockToken {
                                    personaAllowsMultiItemScroll = false
                                }
                            }
                        }
                        .frame(width: cardWidth)
                        .scrollTransition(.interactive, axis: .horizontal) { content, phase in
                            let distance = min(abs(phase.value), 1)
                            return content
                                .scaleEffect(1 - distance * 0.16)
                                .opacity(1 - distance * 0.46)
                        }
                        .id(persona.id)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, sidePadding)
                .padding(.vertical, 18)
            }
            .scrollContentBackground(.hidden)
            .scrollTargetBehavior(PersonaCarouselCenterTargetBehavior(itemStride: cardWidth + itemSpacing,
                                                                      limitsToSingleStep: !personaAllowsMultiItemScroll))
            .scrollPosition(id: Binding(
                get: { personaScrollPositionID },
                set: { newID in
                    personaScrollPositionID = newID
                    if let newID,
                       let persona = VoicePersona.all.first(where: { $0.id == newID }) {
                        model.selectedPersona = persona
                    }
                }
            ), anchor: .center)
            .onAppear {
                let unlockToken = UUID()
                personaScrollUnlockToken = unlockToken
                personaAllowsMultiItemScroll = true
                personaScrollPositionID = model.selectedPersona.id
                DispatchQueue.main.async {
                    proxy.scrollTo(model.selectedPersona.id, anchor: .center)
                }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 420_000_000)
                    if personaScrollUnlockToken == unlockToken {
                        personaAllowsMultiItemScroll = false
                    }
                }
            }
        }
    }

    private func legacyCarousel(cardWidth: CGFloat, sidePadding: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 18) {
                    ForEach(VoicePersona.all) { persona in
                        personaButton(persona)
                            .frame(width: cardWidth)
                            .scaleEffect(model.selectedPersona == persona ? 1 : 0.84)
                            .opacity(model.selectedPersona == persona ? 1 : 0.54)
                            .animation(.easeOut(duration: 0.25), value: model.selectedPersona)
                            .id(persona.id)
                    }
                }
                .padding(.horizontal, sidePadding)
                .padding(.vertical, 18)
            }
            .scrollContentBackground(.hidden)
            .onAppear { proxy.scrollTo(model.selectedPersona.id, anchor: .center) }
            .onChange(of: model.selectedPersona) { _ in
                withAnimation(.easeOut(duration: 0.3)) {
                    proxy.scrollTo(model.selectedPersona.id, anchor: .center)
                }
            }
        }
    }

    private func personaButton(_ persona: VoicePersona, onSelect: (() -> Void)? = nil) -> some View {
        let selected = model.selectedPersona == persona
        return Button {
            if let onSelect {
                onSelect()
            } else {
                withAnimation(.snappy(duration: 0.28)) {
                    personaScrollPositionID = persona.id
                    model.selectedPersona = persona
                }
            }
        } label: {
            VStack(spacing: 9) {
                PersonaAvatarView(persona: persona,
                                  size: selected ? 112 : 88,
                                  selected: selected)
                    .frame(width: 112, height: 112)

                Text(persona.name)
                    .font(.system(size: selected ? 16 : 14, weight: selected ? .bold : .medium))
                    .foregroundStyle(selected ? .white : .white.opacity(0.55))
                    .lineLimit(1)
                    .minimumScaleFactor(0.78)
            }
            .frame(width: 146, height: 150)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var recordPage: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            NeonWaveformView(mode: recordWaveformMode,
                             bars: model.waveformBars,
                             progress: 0)
                .frame(height: 92)
                .padding(.horizontal, 24)

            Spacer(minLength: 0)

            statusView
                .frame(height: 24)
                .padding(.bottom, 4)

            recordControl
                .frame(height: 72)
                .padding(.bottom, 6)
        }
    }

    private var recordWaveformMode: NeonWaveformView.Mode {
        if model.step == .transforming || model.step == .queued { return .transforming }
        if model.isRecording { return .recording }
        return .ready
    }

    private var statusView: some View {
        Group {
            if model.isRecording {
                HStack(spacing: 9) {
                    Circle()
                        .fill(Color(hex: 0xFF9500))
                        .frame(width: 9, height: 9)
                    Text(model.formattedDuration)
                        .font(.system(size: 19, weight: .semibold, design: .default).monospacedDigit())
                }
                .foregroundStyle(.white)
            } else if model.step == .transforming || model.step == .queued {
                Text(model.statusLine)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.70))
            } else {
                Text(model.statusLine)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.white.opacity(0.38))
            }
        }
    }

    @ViewBuilder
    private var recordControl: some View {
        if model.step == .transforming || model.step == .queued {
            transformingControl
        } else if model.isRecording {
            stopRecordingButton
        } else {
            startRecordingButton
        }
    }

    private var transformingControl: some View {
        ProgressView()
            .tint(model.selectedPersona.color2)
            .scaleEffect(1.45)
    }

    private var stopRecordingButton: some View {
        Button { model.recordButtonTapped() } label: {
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.50), lineWidth: 4)
                    .frame(width: 68, height: 68)
                RoundedRectangle(cornerRadius: 7)
                    .fill(Color(hex: 0xFF9500))
                    .shadow(color: Color(hex: 0xFF9500).opacity(0.70), radius: 18)
                    .frame(width: 26, height: 26)
            }
        }
        .buttonStyle(.plain)
    }

    private var startRecordingButton: some View {
        Button { model.recordButtonTapped() } label: {
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.70), lineWidth: 3)
                    .frame(width: 72, height: 72)
                Circle()
                    .fill(Color(hex: 0xFF9500))
                    .shadow(color: Color(hex: 0xFF9500).opacity(0.70), radius: 24)
                    .frame(width: 54, height: 54)
            }
        }
        .buttonStyle(.plain)
    }

    private var reviewPage: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)

            // Pin to the mp4's 600:140 so the preview matches the sent bubble.
            NeonWaveformView(mode: model.isPlaying ? .playing : .ready,
                             bars: model.waveformBars,
                             progress: model.playProgress)
                .aspectRatio(600.0 / 140.0, contentMode: .fit)
                .frame(height: 92)
                .padding(.horizontal, 24)

            Spacer(minLength: 0)

            Text("Transformed · \(model.formattedDuration)")
                .font(.system(size: 13.5))
                .foregroundStyle(.white.opacity(0.50))
                .padding(.bottom, 8)

            HStack(spacing: 28) {
                reviewAction(label: "Redo", size: 54, action: { model.redo() }) {
                    Circle()
                        .fill(.white.opacity(0.10))
                        .frame(width: 54, height: 54)
                        .overlay {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 22, weight: .medium))
                                .foregroundStyle(.white.opacity(0.70))
                        }
                }

                reviewAction(label: model.isPlaying ? "Playing" : "Preview",
                             size: 80,
                             action: { model.togglePlayback() }) {
                    Circle()
                        .fill(LinearGradient(colors: [model.selectedPersona.color1, model.selectedPersona.color2],
                                             startPoint: .topLeading,
                                             endPoint: .bottomTrailing))
                        .shadow(color: model.selectedPersona.color2.opacity(0.55), radius: 28)
                        .frame(width: 80, height: 80)
                        .overlay {
                            Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(.white)
                                .offset(x: model.isPlaying ? 0 : 2)
                        }
                }

                Color.clear.frame(width: 54)
            }
            .frame(height: 102)
            .padding(.bottom, 6)
        }
    }

    private func reviewAction<Icon: View>(label: String,
                                          size: CGFloat,
                                          action: @escaping () -> Void,
                                          @ViewBuilder icon: () -> Icon) -> some View {
        VStack(spacing: 10) {
            Button(action: action) {
                icon()
            }
            .buttonStyle(.plain)
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.40))
        }
        .frame(width: size)
    }

}

@available(iOS 17.0, *)
private struct PersonaCarouselCenterTargetBehavior: ScrollTargetBehavior {
    let itemStride: CGFloat
    let limitsToSingleStep: Bool

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        guard itemStride > 0 else { return }
        guard limitsToSingleStep else { return }

        let proposedIndex = (target.rect.minX / itemStride).rounded()
        let currentIndex = (context.originalTarget.rect.minX / itemStride).rounded()
        let targetIndex = max(currentIndex - 1, min(currentIndex + 1, proposedIndex))

        let maxOffset = max(0, context.contentSize.width - context.containerSize.width)
        let maxIndex = (maxOffset / itemStride).rounded()
        let centeredOffset = max(0, min(targetIndex, maxIndex)) * itemStride
        target.rect.origin.x = max(0, min(centeredOffset, maxOffset))
    }
}

struct PersonaAvatarView: View {
    let persona: VoicePersona
    let size: CGFloat
    let selected: Bool

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [persona.color1, persona.color2],
                                 startPoint: .topLeading,
                                 endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay { avatarContent }
            .shadow(color: selected ? persona.color2.opacity(0.65) : .black.opacity(0.40),
                    radius: selected ? 20 : 8,
                    y: selected ? 0 : 4)
    }

    /// Prefers the persona's cartoon art; falls back to the SF Symbol placeholder when the
    /// artwork hasn't shipped yet — so every slot renders sensibly either way.
    @ViewBuilder
    private var avatarContent: some View {
        if let image = personaImage {
            // Inset inside the gradient so the colored ring stays visible around the art.
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size * 0.82, height: size * 0.82)
                .clipShape(Circle())
                .accessibilityLabel(persona.name)
        } else {
            Image(systemName: persona.placeholderSymbol)
                .font(.system(size: size * 0.40, weight: .semibold))
                .foregroundStyle(.white)
                .accessibilityLabel(persona.name)
        }
    }

    /// The persona's cartoon from the (extension) app bundle, or nil when no asset is present.
    private var personaImage: UIImage? {
        guard let imageName = persona.imageName else { return nil }
        return UIImage(named: imageName)
    }
}

struct NeonWaveformView: View {
    enum Mode {
        case recording
        case transforming
        case ready
        case playing
    }

    let mode: Mode
    let bars: [Double]
    let progress: Double

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { timeline in
            Canvas { context, size in
                draw(in: &context, size: size, time: timeline.date.timeIntervalSinceReferenceDate)
            }
        }
    }

    private struct BarStyle {
        let amplitude: Double
        let color: Color
    }

    private func draw(in context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        switch mode {
        case .ready, .playing:
            drawProgress(in: &context, size: size)
        case .recording, .transforming:
            drawActive(in: &context, size: size, time: time)
        }
    }

    /// Shared with the mp4 renderer via `WaveformLayout`: played bars fill to
    /// rainbow, unplayed bars fade, a playhead leads the fill edge. `.ready`
    /// renders fully faded (progress forced to 0) so pressing play only lights
    /// bars up — no recolor pop. (`.ready` deliberately ignores the passed
    /// progress, which at natural finish is momentarily 1.0.)
    private func drawProgress(in context: inout GraphicsContext, size: CGSize) {
        let effectiveProgress = mode == .playing ? progress : 0
        let frame = WaveformLayout.frame(bars: bars, progress: effectiveProgress, size: size)
        for bar in frame.bars {
            context.fill(Path(roundedRect: bar.rect, cornerRadius: frame.cornerRadius),
                         with: .color(Color(bar.color)))
        }
        if let playheadX = frame.playheadX {
            let rule = CGRect(x: playheadX - 1, y: 0, width: 2, height: size.height)
            context.fill(Path(roundedRect: rule, cornerRadius: 1),
                         with: .color(Color(frame.playhead)))
        }
    }

    /// Live recording / transforming animation (rainbow + shimmer, unchanged).
    private func drawActive(in context: inout GraphicsContext, size: CGSize, time: TimeInterval) {
        let count = 54
        let gap = size.width / CGFloat(count)
        let barWidth = max(2.5, gap * 0.42)
        let midY = size.height / 2
        let maxHalfHeight = size.height * 0.48

        for index in 0..<count {
            let source = index < bars.count ? bars[index] : fallbackBar(index)
            let style = barStyle(index: index, source: source, time: time)
            let path = barPath(index: index,
                               amplitude: style.amplitude,
                               gap: gap,
                               barWidth: barWidth,
                               midY: midY,
                               maxHalfHeight: maxHalfHeight)
            context.fill(path, with: .color(style.color))
        }
    }

    private func barStyle(index: Int, source: Double, time: TimeInterval) -> BarStyle {
        let t = Double(index) / Double(54)
        let shimmer = (sin(Double(index) * 0.5 - time * 6) * 0.5) + 0.5

        switch mode {
        case .transforming:
            let drift = (t + time * 0.15).truncatingRemainder(dividingBy: 1)
            return BarStyle(amplitude: source * (0.35 + 0.65 * shimmer),
                            color: Self.rainbowColor(drift, lightness: 0.60 + shimmer * 0.08, saturation: 1, alpha: 1))
        default: // .recording
            return BarStyle(amplitude: source,
                            color: Self.rainbowColor(t, lightness: 0.62, saturation: 1, alpha: 1))
        }
    }

    private func barPath(index: Int,
                         amplitude: Double,
                         gap: CGFloat,
                         barWidth: CGFloat,
                         midY: CGFloat,
                         maxHalfHeight: CGFloat) -> Path {
        let height = max(3, CGFloat(amplitude) * maxHalfHeight)
        let rect = CGRect(x: CGFloat(index) * gap + (gap - barWidth) / 2,
                          y: midY - height,
                          width: barWidth,
                          height: height * 2)
        return Path(roundedRect: rect, cornerRadius: min(barWidth / 2, 6))
    }

    private func fallbackBar(_ index: Int) -> Double {
        0.2 + 0.6 * abs(sin(Double(index) * 0.7) * cos(Double(index) * 0.31))
    }

    static func rainbowColor(_ t: Double, lightness: Double, saturation: Double, alpha: Double) -> Color {
        let hue = (140 + t * 280).truncatingRemainder(dividingBy: 360) / 360
        return Color(hue: hue, saturation: saturation, brightness: lightness, opacity: alpha)
    }
}

private extension Color {
    /// Rebuild a SwiftUI color from the shared layout's raw RGBA so the preview
    /// matches the mp4 renderer byte-for-byte (device RGB ≈ sRGB on iOS).
    init(_ rgba: WaveformRGBA) {
        self.init(.sRGB, red: rgba.red, green: rgba.green, blue: rgba.blue, opacity: rgba.alpha)
    }
}

#Preview("Expanded") {
    VoiceTransformView(model: VoiceTransformViewModel(service: MockConvertService()))
}

// Approximates the iMessage compact panel (keyboard-height sheet at the bottom).
// Canvas can't render real Messages chrome — tune the height to match the device.
#Preview("iMessage compact") {
    ZStack(alignment: .bottom) {
        Color(white: 0.92).ignoresSafeArea()
        VoiceTransformView(model: VoiceTransformViewModel(service: MockConvertService()))
            .frame(height: 400)
            .clipShape(RoundedRectangle(cornerRadius: 12))
    }
}
#endif
