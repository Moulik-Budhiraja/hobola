import AppKit
import CoreGraphics
import Darwin
import Foundation

/// When a downloaded update can be installed without anyone noticing.
/// Installing quits and relaunches Hobola, which drops whatever it was
/// hearing or working on, so it waits until all of this holds:
///
/// - No call is being recorded, paused or saved, and none is going on.
/// - No words for `quietFor`, and none being heard now.
/// - No backlog or iPhone recording being transcribed, no speaker recheck,
///   and no speaker or language pass running: each saves a batch at its end.
/// - The last conversation's closing speaker pass has run. It runs 15 minutes
///   after the last words and is what teaches the voices.
/// - No note writing or segmenting: those are the only work Hobola runs in
///   child processes, so any child process counts.
/// - The owner is away: no key press, click or mouse movement for `awayFor`,
///   or the screen locked. The relaunch can bring back the window and briefly
///   make Hobola the active app, which shouldn't happen under someone's hands.
///   A Mac that sleeps whenever its owner leaves may never be seen idle, so
///   after `awayNoLongerNeededAfter` of waiting this one is dropped.
@MainActor
enum UpdateIdleRule {
    static var quietFor: TimeInterval { setting("HOBOLA_UPDATE_QUIET_SECONDS", default: 10 * 60) }
    static var awayFor: TimeInterval { setting("HOBOLA_UPDATE_AWAY_SECONDS", default: 5 * 60) }
    static let awayNoLongerNeededAfter: TimeInterval = 24 * 3600
    static var checkEvery: TimeInterval { setting("HOBOLA_UPDATE_CHECK_SECONDS", default: 60) }
    /// How often the feed is read for the update button.
    static var readFeedEvery: TimeInterval { setting("HOBOLA_UPDATE_FEED_SECONDS", default: 600) }

    /// A speaker pass that should have run this long ago isn't coming, and
    /// mustn't hold up updates forever.
    private static let speakerPassGiveUp: TimeInterval = 60 * 60

    /// Why now isn't a good time, or nil when Hobola is idle.
    static func busyReason(_ model: AppModel, waitingSince: Date, now: Date = Date()) -> String? {
        if model.isRecordingCall { return "recording a call" }
        if model.isOnCall || model.detectedCall != nil { return "on a call" }
        if model.partialText != nil || model.status == .hearingSpeech { return "hearing speech" }
        let lastWords = model.segments.last?.end ?? .distantPast
        if now.timeIntervalSince(lastWords) < quietFor { return "heard speech recently" }
        if model.backfillRemaining > 0 { return "transcribing a backlog" }
        if model.sharing.inbox.current != nil { return "transcribing an iPhone recording" }
        if model.speakerRecheckProgress != nil { return "rechecking speakers" }
        if model.isPassRunning { return "checking speakers or languages" }
        if speakerPassDue(model, now: now) { return "speaker pass due" }
        if childProcessCount > 0 { return "writing notes" }
        #if DEBUG
            // HOBOLA_UPDATE_HOLD_FILE=<path>: busy while that file exists, for update tests.
            if let hold = ProcessInfo.processInfo.environment["HOBOLA_UPDATE_HOLD_FILE"],
                FileManager.default.fileExists(atPath: hold)
            {
                return "held by test"
            }
        #endif
        if now.timeIntervalSince(waitingSince) < awayNoLongerNeededAfter, !isScreenLocked,
            secondsSinceInput < awayFor
        {
            return "owner at the Mac"
        }
        return nil
    }

    /// Seconds since the last key press, click, scroll or mouse movement.
    static var secondsSinceInput: TimeInterval {
        guard let any = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
    }

    static var isScreenLocked: Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        return session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// The last conversation hasn't had its closing pass yet. AppModel keeps
    /// how far the passes have got in this default.
    private static func speakerPassDue(_ model: AppModel, now: Date) -> Bool {
        guard model.canRecheckSpeakers,
            let last = model.segments.last(where: { $0.track != .mic }),
            now.timeIntervalSince(last.end) < speakerPassGiveUp
        else { return false }
        let finished = UserDefaults.standard.object(forKey: ServerProfile.current.key("speakerPassFinishedThrough")) as? Date ?? .distantPast
        return last.end > finished
    }

    /// Hobola's own child processes still running: Codex, for the segmenter,
    /// note writer and brief writer.
    static var childProcessCount: Int {
        var pids = [pid_t](repeating: 0, count: 64)
        let count = proc_listchildpids(getpid(), &pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return max(Int(count), 0)
    }

    static func setting(_ name: String, default value: TimeInterval) -> TimeInterval {
        #if DEBUG
            if let override = ProcessInfo.processInfo.environment[name].flatMap(TimeInterval.init) { return override }
        #endif
        return value
    }
}

/// Carries whether the main window was showing across the relaunch that
/// installs an update, so Hobola comes back the way it was.
@MainActor
enum UpdateRelaunch {
    private static let key = "relaunchAfterUpdate"
    /// A flag older than this is from an install that didn't happen.
    private static let expiry: TimeInterval = 10 * 60

    static func save(showWindow: Bool) {
        UserDefaults.standard.set(["at": Date(), "showWindow": showWindow], forKey: key)
    }

    /// Whether the window was showing, when this launch is the relaunch
    /// after an update. Nil otherwise. Clears the flag.
    static func take() -> Bool? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key) else { return nil }
        UserDefaults.standard.removeObject(forKey: key)
        guard let at = saved["at"] as? Date, Date().timeIntervalSince(at) < expiry else { return nil }
        return saved["showWindow"] as? Bool
    }

    static var isWindowShowing: Bool {
        NSApp.windows.contains { $0.isVisible && $0.delegate === MainWindowController.shared }
    }

    /// Sparkle relaunches through Launch Services, which makes Hobola the
    /// active app. With no window to show, focus goes back where it was.
    static func stayInBackground() {
        if NSApp.isActive {
            print("Updater: relaunch made Hobola active; handing focus back")
            NSApp.deactivate()
        }
        let observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            print("Updater: relaunch made Hobola active; handing focus back")
            NSApp.deactivate()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// Sparkle installs the release it downloaded, even when newer ones have come
/// out while it waited. Installing one that's behind leaves a note for the
/// relaunched Hobola to go straight on to the newest.
@MainActor
enum UpdateChain {
    private static let key = "updateToNewest"
    /// A note older than this is from an install that didn't happen.
    private static let expiry: TimeInterval = 10 * 60

    /// Whether the relaunch after installing `build` should look again.
    nonisolated static func isNeeded(installing build: Int, newest: Int) -> Bool {
        build > 0 && newest > build
    }

    /// `asked` is whether the owner asked for this install, which the next
    /// one then needn't wait for Hobola to be idle.
    static func save(installing build: Int, newest: Int, asked: Bool) {
        guard isNeeded(installing: build, newest: newest) else {
            UserDefaults.standard.removeObject(forKey: key)
            return
        }
        UserDefaults.standard.set(["at": Date(), "asked": asked], forKey: key)
    }

    /// Whether the owner asked for the install, when this launch is the
    /// relaunch into a release that was behind. Nil otherwise. Clears the note.
    static func take() -> Bool? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key) else { return nil }
        UserDefaults.standard.removeObject(forKey: key)
        guard let at = saved["at"] as? Date, Date().timeIntervalSince(at) < expiry else { return nil }
        return saved["asked"] as? Bool ?? false
    }
}
