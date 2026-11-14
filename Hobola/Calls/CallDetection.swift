import Foundation

/// One process Core Audio knows about, with whether it is using the
/// microphone or the speakers right now.
struct AudioProcess: Hashable, Sendable {
    /// The process's Core Audio object, which is what a process tap targets.
    let objectID: UInt32
    let pid: Int32
    let bundleID: String
    /// Bundle ID of the app responsible for the process, such as Safari for
    /// the WebKit process that plays its audio. Nil when it's the process itself.
    let appBundleID: String?
    let isRunningInput: Bool
    let isRunningOutput: Bool

    var callApp: CallApp? { CallApp.matching(bundleID: bundleID, appBundleID: appBundleID) }
}

/// Decides when a call starts and ends. An app that can be on a call holding
/// the microphone is the first sign, and `confirm` checks a second one for
/// apps that also use the microphone for other things: a browser must be on
/// a meeting page and a messenger must be playing audio too. Pure, so it
/// can be tested with made-up process lists and tabs.
///
/// A call starts once a confirmed call app has held the microphone for
/// `startDelay`. The second signal already rules out most things that aren't
/// calls, so this only needs to skip an app checking the microphone for an
/// instant; a short call where nobody spoke is thrown away when it ends
/// (`CallRecord.isBlip`). It ends once no
/// call app has held it for `endGrace`, which covers apps that let go of the
/// microphone briefly, such as when the input device changes, and a call moving
/// from one app to another.
struct CallDetection {
    static let startDelay: TimeInterval = 0.5
    static let endGrace: TimeInterval = 12

    struct Call: Equatable, Sendable {
        let startedAt: Date
        /// Every app that was on the call, in the order they joined it.
        var apps: [CallApp]
        /// Apps holding the microphone now, or last, while none is.
        var activeApps: [CallApp]
    }

    enum Event: Equatable {
        case started(Call)
        /// Apps joined or left the call.
        case changed(Call)
        /// `lastActive` is when a call app last held the microphone.
        case ended(Call, lastActive: Date)
    }

    private(set) var call: Call?
    private var candidateSince: Date?
    private var lastActive: Date?
    /// No call app has held the microphone since `lastActive`.
    private var released = false

    /// What to call the call if `app`, which is using the microphone, is
    /// really on one; nil if not. `tabs` reads a browser's tabs and is only
    /// called for browsers.
    static func confirm(
        _ app: CallApp, processes: [AudioProcess], excludingPID: Int32, tabs: () -> [MeetingPages.Tab]
    ) -> String? {
        switch app.check {
        case .micAlone:
            return app.name
        case .twoWayAudio:
            let playing = processes.contains { $0.pid != excludingPID && $0.callApp == app && $0.isRunningOutput }
            return playing ? app.name : nil
        case .meetingPage:
            return MeetingPages.meeting(in: tabs())
        }
    }

    /// Call apps holding the microphone, in a stable order.
    static func appsOnCall(_ processes: [AudioProcess], excludingPID: Int32) -> [CallApp] {
        var apps: [CallApp] = []
        for process in processes where process.isRunningInput && process.pid != excludingPID {
            if let app = process.callApp, !apps.contains(app) { apps.append(app) }
        }
        return apps.sorted { $0.id < $1.id }
    }

    mutating func update(apps: [CallApp], now: Date) -> [Event] {
        guard var current = call else {
            guard !apps.isEmpty else {
                candidateSince = nil
                return []
            }
            let since = candidateSince ?? now
            candidateSince = since
            guard now.timeIntervalSince(since) >= Self.startDelay else { return [] }
            let started = Call(startedAt: now, apps: apps, activeApps: apps)
            call = started
            lastActive = now
            candidateSince = nil
            return [.started(started)]
        }

        if apps.isEmpty {
            // `update` only runs when something changes, so the first time
            // nobody holds the microphone is when it was let go.
            if !released {
                released = true
                lastActive = now
            }
            let last = lastActive ?? now
            guard now.timeIntervalSince(last) >= Self.endGrace else { return [] }
            call = nil
            lastActive = nil
            released = false
            return [.ended(current, lastActive: last)]
        }
        released = false
        lastActive = now
        guard apps != current.activeApps else { return [] }
        current.activeApps = apps
        for app in apps where !current.apps.contains(app) { current.apps.append(app) }
        call = current
        return [.changed(current)]
    }

    /// When `update` should run again even if nothing changes, to start or end
    /// a call once its delay has passed.
    var nextDeadline: Date? {
        if call == nil { return candidateSince?.addingTimeInterval(Self.startDelay) }
        return lastActive?.addingTimeInterval(Self.endGrace)
    }

    /// Processes to listen to before any call has started, so its first
    /// seconds aren't missed: those of every call app holding the microphone,
    /// confirmed or not, and of FaceTime and Phone while they play anything,
    /// which is them ringing.
    static func leadTargets(_ processes: [AudioProcess], excludingPID: Int32) -> [AudioProcess] {
        var apps = Set(appsOnCall(processes, excludingPID: excludingPID))
        for process in processes where process.isRunningOutput && process.pid != excludingPID {
            if let app = process.callApp, app.kind == .system { apps.insert(app) }
        }
        return tapTargets(processes, apps: Array(apps), excludingPID: excludingPID)
    }

    /// Process objects to capture the other side of the call from: every
    /// process belonging to an app on the call.
    static func tapTargets(_ processes: [AudioProcess], apps: [CallApp], excludingPID: Int32) -> [AudioProcess] {
        processes.filter { process in
            process.pid != excludingPID && process.callApp.map(apps.contains) == true
        }
    }
}
