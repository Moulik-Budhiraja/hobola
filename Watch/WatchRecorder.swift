import AVFoundation
import Observation
import WatchKit
import os

/// Records on the watch all day, built to last on a Series 4:
///
/// - Only talking is kept (see `SpeechRecorder`), at 16 kHz and 24 kbps, so
///   the quiet most of the day costs no encoding, storage or sending.
/// - Nothing runs on a timer and Bluetooth is never used. Everything happens
///   in the audio callback that has to run anyway, or when a clip finishes.
/// - Nothing is kept while the iPhone says it's recording; the hold runs out
///   by itself if the iPhone goes quiet (see `WatchProtocol.freshFor`).
/// - Clips go to the iPhone in batches (see `PhoneLink`), not one by one.
/// - The level meter only runs while the screen is being looked at.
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
    /// 0 to 1, only updated while the screen is on.
    private(set) var level: Float = 0
    private(set) var error: String?
    /// Seconds of talking kept today.
    private(set) var keptToday: TimeInterval = UserDefaults.standard.double(forKey: "keptToday")
    /// Battery drain and time without audio while recording, for checking
    /// how well it lasts. Refreshed when the screen comes on.
    private(set) var battery: String?

    /// Whether the level meter is on screen, so levels are worth passing on.
    var isVisible = false {
        didSet {
            speech.reportsLevel = isVisible
            if isVisible {
                rollDay()
                BatteryLog.note(missed: speech.missed)
                battery = isOn ? BatteryLog.summary() : nil
            } else {
                level = 0
            }
        }
    }

    @ObservationIgnored let phone: PhoneLink
    @ObservationIgnored private let speech: SpeechRecorder
    @ObservationIgnored private var sessionId = UUID()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private static let log = Logger(subsystem: "dev.moulik.hobola.ios.watchkitapp", category: "recorder")
    /// Recording was on when the app last ran, so it starts again on launch.
    private static let wasOnKey = "recordingOn"

    init(phone: PhoneLink) {
        self.phone = phone
        var tuning = SpeechRecorder.Tuning()
        tuning.bitRate = 24_000
        speech = SpeechRecorder(folder: PhoneLink.folderURL, tuning: tuning)
        speech.onClip = { [weak self] clip in
            // Stopping finishes the last clip on the main thread. It's queued
            // before stop goes on to send what's waiting, or it would miss
            // that and wait for the next batch.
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
            BatteryLog.relaunched()
            start(fresh: false)
        }
    }

    var isOn: Bool { state != .off }
    /// The iPhone is recording, so nothing is kept here.
    var isPhoneRecording: Bool { phone.isPhoneRecording }
    /// Listening and keeping what it hears.
    var isKeeping: Bool { state == .listening && !isPhoneRecording }

    func toggle() {
        if isOn { stop() } else { start() }
    }

    func start(fresh: Bool = true) {
        guard !isOn else { return }
        error = nil
        sessionId = UUID()
        guard listen() else { return }
        if fresh { BatteryLog.begin() }
        battery = nil
        UserDefaults.standard.set(true, forKey: Self.wasOnKey)
        contextChanged()
    }

    func stop() {
        guard isOn else { return }
        speech.holdsUntil = nil
        speech.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        state = .off
        level = 0
        battery = nil
        UserDefaults.standard.set(false, forKey: Self.wasOnKey)
        // A stop is a good moment to send what's waiting.
        phone.sendIfDue(force: true)
    }

    private func listen() -> Bool {
        let session = AVAudioSession.sharedInstance()
        do {
            // Measurement mode turns off the system's own processing of the
            // microphone, such as gain control and noise reduction, which
            // the Mac doesn't need and costs power all day.
            try session.setCategory(.record, mode: .measurement, options: [])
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
        BatteryLog.note(missed: speech.missed)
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

    // MARK: Pausing for the iPhone

    /// Holds while the iPhone's latest word says it's recording, until that
    /// word goes stale. The recorder lets go by itself, so nothing has to wake
    /// up to check.
    private func contextChanged() {
        speech.holdsUntil = phone.phoneHoldsUntil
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
