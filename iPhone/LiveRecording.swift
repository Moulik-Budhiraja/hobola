import ActivityKit
import Foundation

/// Shows a recording on the lock screen and in the Dynamic Island, from
/// start to stop, with how long it's run and whether it's paused.
@MainActor
final class LiveRecording {
    private var activity: Activity<RecordingActivity>?

    func update(for recorder: Recorder) {
        guard recorder.isRecording, let startedAt = recorder.startedAt else {
            end()
            return
        }
        let state = RecordingActivity.ContentState(startedAt: startedAt, paused: pauseReason(recorder))
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity {
            Task { await activity.update(content) }
        } else if ActivityAuthorizationInfo().areActivitiesEnabled {
            activity = try? Activity.request(attributes: RecordingActivity(), content: content)
        }
    }

    private func pauseReason(_ recorder: Recorder) -> String? {
        if recorder.state == .interrupted { return "Paused for a call" }
        if recorder.isMacNearby { return "Mac nearby" }
        return nil
    }

    func end() {
        guard let activity else { return }
        self.activity = nil
        Task { await activity.end(nil, dismissalPolicy: .immediate) }
    }

    /// One left over from a recording the app was killed during.
    func endStale() {
        for activity in Activity<RecordingActivity>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }
}
