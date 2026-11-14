import Foundation

/// How long a pause from the menu bar lasts.
enum PauseLength: Hashable, CaseIterable {
    case halfHour
    case hour
    case untilTomorrow
    case untilResumed

    var title: String {
        switch self {
        case .halfHour: "30 Minutes"
        case .hour: "1 Hour"
        case .untilTomorrow: "Until Tomorrow"
        case .untilResumed: "Until I Resume"
        }
    }

    /// The ones that end by themselves.
    static let timed: [PauseLength] = [.halfHour, .hour, .untilTomorrow]
}

/// When a pause for a while ends, and how it's worded. Pure, so it can be
/// tested with made-up clocks.
enum PauseSchedule {
    /// "Tomorrow" starts at 6 AM, before anyone is likely to be talking.
    static let morningHour = 6
    /// Before 4 AM the night before is still going, so "tomorrow" is the
    /// morning a few hours away. From 4 AM it's the morning after: someone
    /// pausing at 5:50 AM doesn't mean for ten minutes.
    static let nightEndsHour = 4

    /// Nil for a pause that lasts until it's resumed by hand.
    static func resumeDate(for length: PauseLength, now: Date, calendar: Calendar = .current) -> Date? {
        switch length {
        case .halfHour: return now.addingTimeInterval(30 * 60)
        case .hour: return now.addingTimeInterval(60 * 60)
        case .untilResumed: return nil
        case .untilTomorrow:
            let today = calendar.startOfDay(for: now)
            let isStillNight = calendar.component(.hour, from: now) < nightEndsHour
            let day = isStillNight ? today : calendar.date(byAdding: .day, value: 1, to: today) ?? today
            return calendar.date(bySettingHour: morningHour, minute: 0, second: 0, of: day)
        }
    }

    /// "Until 3:40 PM", or "Until tomorrow" when it ends on a later day. A
    /// short pause that runs past midnight still shows its time.
    static func label(until: Date, now: Date, calendar: Calendar = .current) -> String {
        if calendar.isDate(until, inSameDayAs: now) || until.timeIntervalSince(now) <= 60 * 60 {
            return "Until \(Format.time(until))"
        }
        return "Until tomorrow"
    }

    /// The pause to start with at launch: one whose time passed while the
    /// app wasn't running is over.
    static func restored(paused: Bool, until: Date?, now: Date) -> (paused: Bool, until: Date?) {
        guard paused else { return (false, nil) }
        if let until, until <= now { return (false, nil) }
        return (true, until)
    }
}

extension AppModel {
    static let pauseUntilKey = "userPausedUntil"

    /// The pause saved by the last run, if it's still on.
    static func savedPause(now: Date = Date()) -> (paused: Bool, until: Date?) {
        let defaults = UserDefaults.standard
        return PauseSchedule.restored(
            paused: defaults.bool(forKey: userPausedKey), until: defaults.object(forKey: pauseUntilKey) as? Date, now: now)
    }

    /// Pauses listening for a while, or until resumed.
    func pause(for length: PauseLength) {
        pauseUntil = PauseSchedule.resumeDate(for: length, now: Date())
        setPaused(true, reason: .user)
        savePause()
        schedulePauseEnd()
    }

    func resume() {
        pauseUntil = nil
        setPaused(false, reason: .user)
        savePause()
        schedulePauseEnd()
    }

    private func savePause() {
        #if DEBUG
            // An offline run sits beside the installed app and shares its settings.
            if DebugRun.isOffline { return }
        #endif
        UserDefaults.standard.set(isUserPaused, forKey: Self.userPausedKey)
        UserDefaults.standard.set(pauseUntil, forKey: Self.pauseUntilKey)
    }

    /// Resumes when a pause for a while runs out. Also run at launch, for a
    /// pause the last run left on.
    func schedulePauseEnd() {
        pauseEndTask?.cancel()
        pauseEndTask = nil
        guard isUserPaused, let until = pauseUntil else {
            // Nothing to wait for. A pause that ran out while the app was
            // closed is cleared from the saved settings here.
            if !isUserPaused { savePause() }
            return
        }
        pauseEndTask = Task { [weak self] in
            // The continuous clock keeps counting while the Mac sleeps, so
            // this ends on time after a night with the lid closed. The loop
            // covers the clock being set back.
            while Date() < until {
                try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow), clock: .continuous)
                if Task.isCancelled { return }
            }
            self?.resume()
        }
    }

    /// What the menu bar and the sidebar say while nothing is being heard:
    /// "Paused" and why, such as "Until 3:40 PM" or "Screen is locked".
    /// Pausing until resumed needs no reason. A call that isn't recorded
    /// says so instead, since Resume wouldn't bring it back.
    var pausedStatus: (title: String, detail: String?) {
        if isUserPaused {
            return ("Paused", pauseUntil.map { PauseSchedule.label(until: $0, now: Date()) })
        }
        if isSkippingCall { return ("Not recording this call", nil) }
        if pauseReasons.contains(.battery) { return ("Paused", "Battery is low") }
        if pauseReasons.contains(.screenLocked) { return ("Paused", "Screen is locked") }
        return ("Paused", "Asleep")
    }
}
