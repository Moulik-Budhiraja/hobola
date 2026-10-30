import AVFoundation
import Observation
import os

/// Records the microphone to AAC files of a few minutes each, so each can
/// upload as soon as it's done and nothing much is lost if the app is killed.
/// A file ends at a quiet moment after 5 minutes, or at 10 minutes regardless,
/// so words are rarely cut in two. Keeps going with the screen locked, and
/// picks up again after a call. The watch app records with this too.
@MainActor
@Observable
final class Recorder {
    enum State: Equatable {
        case idle
        case recording
        /// A call or another app took the microphone.
        case interrupted
    }

    private(set) var state: State = .idle
    /// When this recording started, across all its files.
    private(set) var startedAt: Date?
    /// The recording files are going into now.
    private(set) var sessionId: UUID?
    /// 0 to 1, for the level meter.
    private(set) var level: Float = 0
    private(set) var error: String?

    @ObservationIgnored private let recordings: Recordings
    @ObservationIgnored private var recorder: AVAudioRecorder?
    @ObservationIgnored private var clip: (id: UUID, startedAt: Date)?
    @ObservationIgnored private var meterTask: Task<Void, Never>?
    @ObservationIgnored private var quietSince: Date?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private static let minClip: TimeInterval = 5 * 60
    private static let maxClip: TimeInterval = 10 * 60
    /// Quieter than this (dBFS) counts as a pause in talking.
    private static let quietLevel: Float = -42

    private static let log = Logger(subsystem: "dev.moulik.hobola.ios", category: "recorder")

    static let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 16_000,
        AVNumberOfChannelsKey: 1,
        AVEncoderBitRateKey: 32_000,
    ]

    init(recordings: Recordings) {
        self.recordings = recordings
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
                [weak self] note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                MainActor.assumeIsolated { self?.interrupted(type) }
            })
        observers.append(
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) {
                [weak self] _ in
                MainActor.assumeIsolated { self?.servicesReset() }
            })
    }

    var isRecording: Bool { state != .idle }

    func toggle() async {
        if isRecording { stop() } else { await start() }
    }

    func start() async {
        guard !isRecording else { return }
        error = nil
        guard await AVAudioApplication.requestRecordPermission() else {
            Self.log.error("No microphone permission")
            error = "Microphone access is off in Settings"
            return
        }
        sessionId = UUID()
        startedAt = Date()
        state = .recording
        beginClip()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                self?.tick()
            }
        }
    }

    func stop() {
        meterTask?.cancel()
        meterTask = nil
        endClip()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .idle
        startedAt = nil
        sessionId = nil
        level = 0
    }

    // MARK: Files

    private func beginClip() {
        let session = AVAudioSession.sharedInstance()
        do {
            #if os(watchOS)
                // The watch has no speaker to default to.
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .mixWithOthers])
            #else
                try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers])
            #endif
            try session.setActive(true)
            let id = UUID()
            let recorder = try AVAudioRecorder(url: Recordings.fileURL(for: id), settings: Self.settings)
            recorder.isMeteringEnabled = true
            guard recorder.record() else { throw RecorderError.wontStart }
            self.recorder = recorder
            clip = (id, Date())
            Self.log.info("Recording \(id, privacy: .public)")
            quietSince = nil
            state = .recording
        } catch {
            Self.log.error("Couldn't start recording: \(error, privacy: .public)")
            self.error = error.localizedDescription
            stop()
        }
    }

    /// Closes the current file and hands it to the upload queue.
    private func endClip() {
        guard let recorder, let clip, let sessionId else { return }
        let duration = recorder.currentTime
        recorder.stop()
        self.recorder = nil
        self.clip = nil
        recordings.add(id: clip.id, sessionId: sessionId, startedAt: clip.startedAt, duration: duration)
    }

    private func tick() {
        guard let recorder, let clip else { return }
        recorder.updateMeters()
        let power = recorder.averagePower(forChannel: 0)
        level = max(0, min(1, (power + 60) / 60))
        if power < Self.quietLevel {
            quietSince = quietSince ?? Date()
        } else {
            quietSince = nil
        }
        let length = Date().timeIntervalSince(clip.startedAt)
        let pausedTalking = quietSince.map { Date().timeIntervalSince($0) > 0.6 } ?? false
        if length >= Self.maxClip || (length >= Self.minClip && pausedTalking) {
            endClip()
            beginClip()
        }
    }

    // MARK: Interruptions

    private func interrupted(_ type: AVAudioSession.InterruptionType?) {
        guard isRecording else { return }
        switch type {
        case .began:
            // The system has already paused the recorder, so keep what it got.
            endClip()
            state = .interrupted
        case .ended:
            // Keep recording after a call even when the system doesn't
            // suggest it: the person never stopped it.
            if state == .interrupted { beginClip() }
        default:
            break
        }
    }

    private func servicesReset() {
        guard isRecording else { return }
        endClip()
        beginClip()
    }

    enum RecorderError: LocalizedError {
        case wontStart
        var errorDescription: String? { "The microphone didn't start" }
    }
}
