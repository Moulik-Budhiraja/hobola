import AVFoundation
import Observation
import UIKit
import os

/// Records on the iPhone until stopped, keeping only the stretches where
/// someone is talking (see `SpeechRecorder`). The audio session is set up once
/// and stays active the whole time, which keeps the app running with the
/// screen locked; files start and end inside it. Picks up again after a call,
/// and keeps nothing while this account's Mac is listening nearby or the
/// person has paused it.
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
    /// When this recording started.
    private(set) var startedAt: Date?
    /// The recording files are going into now.
    private(set) var sessionId: UUID?
    /// 0 to 1, for the level meter.
    private(set) var level: Float = 0
    private(set) var error: String?
    /// Microphone access is off in Settings, so recording can't start.
    private(set) var microphoneDenied = AVAudioApplication.shared.recordPermission == .denied
    /// This account's Mac is listening nearby, so nothing is kept.
    private(set) var isMacNearby = false
    /// The person paused it, so nothing is kept until they resume. The
    /// recording and its files carry on as one, and the microphone stays on,
    /// as it does while the Mac is nearby, which keeps the app running.
    private(set) var isPaused = false

    /// The account's beacon key, which is what its Mac's beacon is made from.
    @ObservationIgnored var beaconKey: Data? {
        didSet { if beaconKey != oldValue, isRecording { nearby.watch(key: beaconKey) } }
    }
    /// Whether the app is on screen, so the level meter is worth updating.
    var isVisible = false {
        didSet {
            speech.reportsLevel = isVisible
            if !isVisible { level = 0 }
            // Back from Settings, where access may have changed.
            let denied = AVAudioApplication.shared.recordPermission == .denied
            if isVisible, denied != microphoneDenied { microphoneDenied = denied }
        }
    }
    /// Called when recording starts, stops or pauses, for the Live Activity and the watch.
    @ObservationIgnored var onChange: (() -> Void)?

    @ObservationIgnored private let recordings: Recordings
    @ObservationIgnored private let speech: SpeechRecorder
    @ObservationIgnored private let nearby = MacNearby(every: 30)
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    /// Clips finish a moment after stop, and still belong to the recording.
    @ObservationIgnored private var lastSessionId: UUID?
    @ObservationIgnored private var hapticsOff: Task<Void, Never>?

    private static let log = Logger(subsystem: "dev.moulik.hobola.ios", category: "recorder")

    init(recordings: Recordings) {
        self.recordings = recordings
        var tuning = SpeechRecorder.Tuning()
        #if DEBUG
            // `HOBOLA_KEEP_QUIET` keeps silence too, so a recording in the
            // simulator makes a clip without anyone talking.
            if ProcessInfo.processInfo.environment["HOBOLA_KEEP_QUIET"] != nil {
                tuning.margin = -100
                tuning.minimumLevel = -200
            }
        #endif
        speech = SpeechRecorder(folder: Recordings.folderURL, tuning: tuning)
        speech.onClip = { [weak self] clip in
            // Stopping finishes the last clip on the main thread. It's handed
            // over before stop returns, because iOS can suspend the app
            // straight after, and then it wouldn't go up until the app opened.
            if Thread.isMainThread {
                MainActor.assumeIsolated { self?.finished(clip) }
            } else {
                Task { @MainActor in self?.finished(clip) }
            }
        }
        speech.onLevel = { [weak self] level in
            Task { @MainActor in self?.level = level }
        }
        speech.onStopped = { [weak self] in
            Task { @MainActor in self?.restartAfterChange() }
        }
        nearby.onChange = { [weak self] isNearby in
            self?.macNearbyChanged(isNearby)
        }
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
                MainActor.assumeIsolated { self?.restartAfterChange() }
            })
    }

    var isRecording: Bool { state != .idle }
    /// Recording and keeping what it hears.
    var isKeeping: Bool { state == .recording && !isMacNearby && !isPaused }

    func toggle() async {
        if isRecording { stop() } else { await start() }
    }

    func start() async {
        guard !isRecording else { return }
        error = nil
        guard await AVAudioApplication.requestRecordPermission() else {
            Self.log.error("No microphone permission")
            microphoneDenied = true
            return
        }
        microphoneDenied = false
        let session = UUID()
        sessionId = session
        lastSessionId = session
        startedAt = Date()
        guard listen() else {
            sessionId = nil
            startedAt = nil
            return
        }
        nearby.watch(key: beaconKey)
        tap(.start)
        onChange?()
    }

    func stop() {
        guard isRecording else { return }
        nearby.watch(key: nil)
        isMacNearby = false
        isPaused = false
        speech.isHolding = false
        speech.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .idle
        startedAt = nil
        sessionId = nil
        level = 0
        // Sends the last clip and any that failed earlier, and keeps the app
        // running until they're up.
        recordings.uploadWaiting()
        tap(.stop)
        onChange?()
    }

    // MARK: Pausing

    func togglePause() {
        if isPaused { resume() } else { pause() }
    }

    /// Keeps nothing until `resume`. A call or the Mac coming near can pause
    /// it as well, and each of the three is lifted only by what set it.
    func pause() {
        guard isRecording, !isPaused else { return }
        isPaused = true
        hold()
        tap(.pause)
        onChange?()
    }

    func resume() {
        guard isRecording, isPaused else { return }
        isPaused = false
        hold()
        tap(.pause)
        onChange?()
    }

    /// Nothing is kept while the person has paused or the Mac is listening.
    private func hold() {
        speech.isHolding = isPaused || isMacNearby
    }

    // MARK: Haptics

    private enum Haptic {
        case start, stop, pause
    }

    /// A tap when recording starts, a double one when it stops, and a light
    /// one for pause and resume. iOS mutes haptics while the microphone is
    /// on, so they're let through for a moment and muted again, which keeps
    /// other apps' sounds and buzzes out of the recording.
    private func tap(_ haptic: Haptic) {
        guard UIApplication.shared.applicationState == .active else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        switch haptic {
        case .start: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .stop: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .pause: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        hapticsOff?.cancel()
        hapticsOff = Task {
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            try? session.setAllowHapticsAndSystemSoundsDuringRecording(false)
        }
    }

    // MARK: Listening

    /// Activates the session and the microphone. Returns false when they won't start.
    @discardableResult
    private func listen() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.allowBluetoothHFP, .mixWithOthers])
            try session.setActive(true)
            try speech.start()
            state = .recording
            Self.log.info("Listening")
            return true
        } catch {
            Self.log.error("Couldn't start recording: \(error, privacy: .public)")
            self.error = error.localizedDescription
            return false
        }
    }

    private func finished(_ clip: SpeechRecorder.Clip) {
        guard let session = sessionId ?? lastSessionId else { return }
        recordings.add(id: clip.id, sessionId: session, startedAt: clip.startedAt, duration: clip.duration)
    }

    private func macNearbyChanged(_ isNearby: Bool) {
        guard isRecording else { return }
        isMacNearby = isNearby
        hold()
        Self.log.info("Mac nearby: \(isNearby)")
        onChange?()
    }

    // MARK: Interruptions

    private func interrupted(_ type: AVAudioSession.InterruptionType?) {
        guard isRecording else { return }
        switch type {
        case .began:
            // The system has stopped the microphone; keep what was heard.
            speech.stop()
            state = .interrupted
            onChange?()
        case .ended:
            // Keep recording after a call even when the system doesn't
            // suggest it: the person never stopped it.
            if state == .interrupted { listenAgain() }
        default:
            break
        }
    }

    /// After a call. The session can refuse to start again for a moment, so
    /// it's tried a few times before giving up.
    private func listenAgain(attempt: Int = 0) {
        guard state == .interrupted else { return }
        if listen() {
            error = nil
            onChange?()
        } else if attempt < 5 {
            Task {
                try? await Task.sleep(for: .seconds(2))
                listenAgain(attempt: attempt + 1)
            }
        } else {
            stop()
        }
    }

    /// The microphone changed, such as AirPods connecting, or audio restarted.
    private func restartAfterChange() {
        guard state == .recording else { return }
        speech.stop()
        do {
            try speech.start()
        } catch {
            state = .interrupted
            listenAgain()
        }
    }
}
