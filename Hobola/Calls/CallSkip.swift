import AppKit
import Foundation

/// Which call isn't recorded: one the owner stopped recording, or one on an
/// app they never want recorded. Nothing at all is heard for the rest of that
/// call, the microphone included, since half a call is still the call. Pure,
/// so it can be tested with made-up calls.
struct CallSkip: Equatable {
    /// When the call that isn't being recorded was detected. A call keeps
    /// that time as it moves between apps (`CallDetection.endGrace`), so
    /// recording doesn't start again until the call has really ended.
    private(set) var skippedCall: Date?

    func isSkipping(_ call: CallDetection.Call?) -> Bool {
        call.map { $0.startedAt == skippedCall } ?? false
    }

    /// The owner stopped recording this call.
    mutating func stop(_ call: CallDetection.Call) {
        skippedCall = call.startedAt
    }

    /// Follows a call starting, changing apps and ending. Returns whether the
    /// call going on now is left unrecorded. `neverRecord` holds `CallApp` IDs.
    mutating func handle(_ event: CallDetection.Event, neverRecord: Set<String>) -> Bool {
        switch event {
        case .started(let call), .changed(let call):
            if Self.excludes(call, neverRecord: neverRecord) { skippedCall = call.startedAt }
            return isSkipping(call)
        case .ended:
            skippedCall = nil
            return false
        }
    }

    /// Whether an app that's never recorded is on the call now.
    static func excludes(_ call: CallDetection.Call, neverRecord: Set<String>) -> Bool {
        call.activeApps.contains { neverRecord.contains($0.id) }
    }

    /// The apps to offer for never recording: the ones calls were recorded
    /// from, most recent first, then the rest of the call apps on this Mac by
    /// name. `recorded` holds the bundle IDs of recorded calls, newest first.
    static func choices(
        known: [CallApp], recorded: [String], excluded: Set<String>, isInstalled: (CallApp) -> Bool
    ) -> (recent: [CallApp], others: [CallApp]) {
        var recent: [CallApp] = []
        for bundleID in recorded {
            guard let app = known.first(where: { $0.matches(bundleID) }), !recent.contains(app), !excluded.contains(app.id)
            else { continue }
            recent.append(app)
        }
        let others = known
            .filter { !recent.contains($0) && !excluded.contains($0.id) && ($0.kind == .system || isInstalled($0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return (recent, others)
    }
}

extension AppModel {
    static let neverRecordAppsKey = "neverRecordCallApps"

    /// Whether the call going on now is left unrecorded.
    var isSkippingCall: Bool { pauseReasons.contains(.callNotRecorded) }

    /// Whether a call is being recorded that the owner could stop.
    var canStopRecordingCall: Bool { isOnCall && detectedCall != nil }

    /// Stops recording the call going on now. What was recorded so far
    /// becomes its note, and nothing more is heard until the call ends.
    func stopRecordingCall() {
        guard let call = detectedCall else { return }
        callSkip.stop(call)
        setPaused(true, reason: .callNotRecorded)
    }

    /// Run with every call event, before it's acted on. With "Record calls"
    /// off, calls are in-person listening and no app is left out.
    func followCallSkip(_ event: CallDetection.Event) {
        let skipping = callSkip.handle(event, neverRecord: recordCalls ? Set(neverRecordApps) : [])
        if skipping != isSkippingCall { setPaused(skipping, reason: .callNotRecorded) }
    }

    /// The apps whose calls are never recorded, as shown in Settings.
    var neverRecordedApps: [CallApp] {
        let known = CallApp.all()
        return neverRecordApps.map { id in
            known.first { $0.id == id } ?? CallApp(id: id, name: id.replacing("custom:", with: ""), kind: .app, bundleIDs: [])
        }
    }

    func setNeverRecord(_ app: CallApp, _ never: Bool) {
        if never {
            if !neverRecordApps.contains(app.id) { neverRecordApps.append(app.id) }
        } else {
            neverRecordApps.removeAll { $0 == app.id }
        }
    }

    func neverRecordAppsChanged() {
        UserDefaults.standard.set(neverRecordApps, forKey: Self.neverRecordAppsKey)
        skipCallIfNeverRecorded()
    }

    /// An app added to the list during its own call, or "Record calls"
    /// turned on during one, stops that call being recorded too.
    func skipCallIfNeverRecorded() {
        if let call = detectedCall, recordCalls, CallSkip.excludes(call, neverRecord: Set(neverRecordApps)) {
            stopRecordingCall()
        }
    }

    /// The apps the "Add" menu offers. Reads the saved calls, so off the main thread.
    nonisolated static func neverRecordChoices(excluded: Set<String>) -> (recent: [CallApp], others: [CallApp]) {
        let recorded = CallStore.load().sorted { $0.startedAt > $1.startedAt }.flatMap(\.appIDs)
        return CallSkip.choices(known: CallApp.all(), recorded: recorded, excluded: excluded) { app in
            app.bundleIDs.contains { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil }
        }
    }
}
