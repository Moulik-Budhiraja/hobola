import ActivityKit
import Foundation

/// Keeps the Live Activity on the lock screen all the time: Record while
/// idle, and while recording how long it's run, whether it's paused, and
/// Stop. iOS ends a Live Activity after eight hours, and it can only be
/// started again while the app is open or from its own buttons, so it's put
/// back whenever the app comes to the front.
@MainActor
final class LiveRecording {
    private var activity: Activity<RecordingActivity>?

    init() {
        // One may be left from before the app last quit.
        let existing = Activity<RecordingActivity>.activities
        activity = existing.first { $0.activityState == .active }
        for other in existing where other.id != activity?.id {
            Task { await other.end(nil, dismissalPolicy: .immediate) }
        }
    }

    func update(for recorder: Recorder) {
        let state = RecordingActivity.ContentState(
            startedAt: recorder.isRecording ? recorder.startedAt : nil,
            paused: pauseReason(recorder))
        // Above other Live Activities while recording, below them while idle.
        let content = ActivityContent(state: state, staleDate: nil, relevanceScore: recorder.isRecording ? 100 : 0)
        if let activity, activity.activityState == .active {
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
}
