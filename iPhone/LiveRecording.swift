import ActivityKit
import Foundation

/// Shows a recording on the lock screen and in the Dynamic Island: how long
/// it's run and whether it's paused, then, after Stop, that it's uploading.
/// It goes once everything is up. If the app runs out of time first it stays
/// on the lock screen as "Waiting to upload", where a tap opens the app,
/// which sends the rest.
@MainActor
final class LiveRecording {
    private var activity: Activity<RecordingActivity>?
    private var state: RecordingActivity.ContentState?
    /// An ended activity may still be on the lock screen.
    private var mayLinger = true
    /// The last change asked of iOS, which takes a moment to reach it.
    private var last: Task<Void, Never>?

    func update(recorder: Recorder, recordings: Recordings) {
        if recorder.isRecording, let startedAt = recorder.startedAt {
            show(RecordingActivity.ContentState(
                startedAt: startedAt, paused: pauseReason(recorder), pausedByPerson: recorder.isPaused))
        } else if recordings.hasUnsent {
            // With nothing showing, one may be waiting on the lock screen, and stays.
            guard var state else { return }
            state.paused = nil
            state.pausedByPerson = nil
            state.stoppedAt = state.stoppedAt ?? Date()
            state.isWaiting = !recordings.isSending
            if state.isWaiting { leave(state) } else { show(state) }
        } else {
            clear()
        }
    }

    /// Ends one still running from a recording the app was killed during.
    func endStale() {
        let stale = Activity<RecordingActivity>.activities.filter { $0.activityState == .active || $0.activityState == .stale }
        guard !stale.isEmpty else { return }
        enqueue {
            for activity in stale {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// Returns once iOS has everything asked of it, so the app isn't
    /// suspended with the activity still saying "Uploading".
    func settle() async {
        await last?.value
    }

    private func pauseReason(_ recorder: Recorder) -> String? {
        if recorder.isPaused { return "Paused" }
        if recorder.state == .interrupted { return "Paused for a call" }
        if recorder.isMacNearby { return "Mac nearby" }
        return nil
    }

    private func show(_ state: RecordingActivity.ContentState) {
        guard state != self.state else { return }
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity {
            self.state = state
            enqueue { await activity.update(content) }
        } else if state.stoppedAt == nil, ActivityAuthorizationInfo().areActivitiesEnabled {
            // One left on the lock screen by the last recording goes first.
            clear()
            activity = try? Activity.request(attributes: RecordingActivity(), content: content)
            self.state = activity == nil ? nil : state
        }
    }

    /// Ends the activity but leaves it on the lock screen as it is.
    private func leave(_ state: RecordingActivity.ContentState) {
        guard let activity else { return }
        self.activity = nil
        self.state = nil
        mayLinger = true
        let content = ActivityContent(state: state, staleDate: nil)
        enqueue { await activity.end(content, dismissalPolicy: .default) }
    }

    /// Removes the activity, and any left over: on the lock screen from
    /// earlier, or from a recording the app was killed during.
    private func clear() {
        guard activity != nil || mayLinger else { return }
        activity = nil
        state = nil
        mayLinger = false
        let activities = Activity<RecordingActivity>.activities
        guard !activities.isEmpty else { return }
        enqueue {
            for activity in activities {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
    }

    /// One at a time and in order, so an update can't land after the end.
    private func enqueue(_ change: @escaping () async -> Void) {
        let previous = last
        last = Task {
            await previous?.value
            await change()
        }
    }
}
