import AVFoundation
import Observation
import WatchKit
import os

/// Records on the watch all day, built to last on a Series 4:
///
/// - Only talking is kept (see `SpeechRecorder`), at 16 kHz and 24 kbps, so
///   the quiet most of the day costs no encoding, storage or sending.
/// - The microphone is read in the largest buffers it allows, so the watch
///   wakes rarely.
/// - Nothing is kept while the iPhone is recording or this account's Mac is
///   listening nearby; they're already hearing it.
/// - Clips are sent to the iPhone in batches (see `PhoneLink`), not one by one.
/// - The screen only updates while it's being looked at.
@MainActor
@Observable
final class WatchRecorder {
    enum State: Equatable {
        case off
        case listening
        /// A call or Siri took the microphone.
        case interrupted
    }

    private(set) var state: State = .off
    private(set) var isPhoneRecording = false
    private(set) var isMacNearby = false
    /// 0 to 1, only updated while the screen is on.
    private(set) var level: Float = 0
    private(set) var error: String?
    /// Seconds of talking kept today.
    private(set) var keptToday: TimeInterval = UserDefaults.standard.double(forKey: "keptToday")

    /// Whether the level meter is on screen, so levels are worth passing on.
    var isVisible = false

    @ObservationIgnored let phone: PhoneLink
    @ObservationIgnored private let speech: SpeechRecorder
    @ObservationIgnored private let nearby = MacNearby(every: 90)
    @ObservationIgnored private var sessionId = UUID()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var clock: Task<Void, Never>?

    private static let log = Logger(subsystem: "dev.moulik.hobola.ios.watchkitapp", category: "recorder")
    /// Recording was on when the app last ran, so it starts again on launch.
    private static let wasOnKey = "recordingOn"

    init(phone: PhoneLink) {
        self.phone = phone
        var tuning = SpeechRecorder.Tuning()
        tuning.bitRate = 24_000
        speech = SpeechRecorder(folder: PhoneLink.folderURL, tuning: tuning)
        speech.onClip = { [weak self] clip in
            Task { @MainActor in self?.finished(clip) }
        }
        speech.onLevel = { [weak self] level in
            Task { @MainActor in
                guard let self, self.isVisible else { return }
                self.level = level
            }
        }
        speech.onStopped = { [weak self] in
            Task { @MainActor in self?.restartAfterChange() }
        }
        nearby.onChange = { [weak self] isNearby in
            self?.isMacNearby = isNearby
            self?.updateHolding()
        }
        phone.onContext = { [weak self] in self?.contextChanged() }
        let center = NotificationCenter.default
        observers.append(
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) {
                [weak self] note in
                let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                    .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                MainActor.assumeIsolated { self?.interrupted(type) }
            })
        if UserDefaults.standard.bool(forKey: Self.wasOnKey) {
            start()
        }
    }

    var isOn: Bool { state != .off }
    /// Listening and keeping what it hears.
    var isKeeping: Bool { state == .listening && !isPhoneRecording && !isMacNearby }

    func toggle() {
        if isOn { stop() } else { start() }
    }

    func start() {
        guard !isOn else { return }
        error = nil
        sessionId = UUID()
        guard listen() else { return }
        UserDefaults.standard.set(true, forKey: Self.wasOnKey)
        contextChanged()
        clock = Task { [weak self] in
            // The iPhone's word goes stale when it's out of range, and the
            // day's total starts again at midnight.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.contextChanged()
                self?.rollDay()
                self?.phone.sendIfDue()
            }
        }
    }

    func stop() {
        guard isOn else { return }
        clock?.cancel()
        clock = nil
        nearby.watch(account: nil)
        isMacNearby = false
        speech.isHolding = false
        speech.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .off
        level = 0
        UserDefaults.standard.set(false, forKey: Self.wasOnKey)
        // A stop is a good moment to send what's waiting.
        phone.sendIfDue(force: true)
    }

    private func listen() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .default, options: [])
            try session.setActive(true)
            try speech.start()
            state = .listening
            Self.log.info("Listening")
            return true
        } catch {
            Self.log.error("Couldn't start: \(error, privacy: .public)")
            self.error = error.localizedDescription
            return false
        }
    }

    private func finished(_ clip: SpeechRecorder.Clip) {
        rollDay()
        keptToday += clip.duration
        UserDefaults.standard.set(keptToday, forKey: "keptToday")
        phone.queue(clip, sessionId: sessionId)
    }

    private func rollDay() {
        let today = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        if UserDefaults.standard.double(forKey: "keptDay") != today {
            UserDefaults.standard.set(today, forKey: "keptDay")
            keptToday = 0
            UserDefaults.standard.set(0, forKey: "keptToday")
        }
    }

    // MARK: Pausing for the iPhone and the Mac

    private func contextChanged() {
        isPhoneRecording = phone.isPhoneRecording
        if isOn { nearby.watch(account: phone.account) }
        updateHolding()
    }

    private func updateHolding() {
        let holding = isPhoneRecording || isMacNearby
        if speech.isHolding != holding {
            speech.isHolding = holding
            Self.log.info("Holding: \(holding) (iPhone \(self.isPhoneRecording), Mac \(self.isMacNearby))")
        }
    }

    // MARK: Interruptions

    private func interrupted(_ type: AVAudioSession.InterruptionType?) {
        guard isOn else { return }
        switch type {
        case .began:
            speech.stop()
            state = .interrupted
        case .ended:
            if state == .interrupted { resume() }
        default:
            break
        }
    }

    private func resume(attempt: Int = 0) {
        guard state == .interrupted else { return }
        if listen() {
            error = nil
        } else if attempt < 5 {
            Task {
                try? await Task.sleep(for: .seconds(2))
                resume(attempt: attempt + 1)
            }
        }
    }

    private func restartAfterChange() {
        guard state == .listening else { return }
        speech.stop()
        do {
            try speech.start()
        } catch {
            state = .interrupted
            resume()
        }
    }
}
