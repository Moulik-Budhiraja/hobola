import ActivityKit
import AppIntents
import Foundation

/// The Live Activity while the iPhone records. Shared by the app, which
/// starts and updates it, and the widget extension, which draws it.
struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var startedAt: Date
        /// Why nothing is being kept right now, such as "Mac nearby". Nil while recording.
        var paused: String?
        /// The person paused it, so the button beside Stop resumes. Optional
        /// so an activity left by a build from before pausing still reads.
        var pausedByPerson: Bool?
        /// When recording stopped. From then the activity shows the upload,
        /// and goes once everything is up.
        var stoppedAt: Date?
        /// After stopping: the app ran out of time, and iOS sends the rest
        /// when it chooses, or when the app is opened.
        var isWaiting = false

        var title: String {
            if stoppedAt != nil { return isWaiting ? "Waiting to upload" : "Uploading" }
            return paused ?? "Recording"
        }
    }
}

/// Stop on the Live Activity. It runs in the app, which owns the recorder.
struct StopRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop Recording"

    @MainActor
    func perform() async throws -> some IntentResult {
        RecordingControl.stop?()
        return .result()
    }
}

/// Pause on the Live Activity, which is Resume once it's paused. It runs in
/// the app, which owns the recorder.
struct PauseRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause or Resume Recording"

    @MainActor
    func perform() async throws -> some IntentResult {
        RecordingControl.togglePause?()
        return .result()
    }
}

/// The Record control, on the lock screen or in Control Center: starts
/// recording, or stops it if it's on. As an audio recording intent it may
/// turn the microphone on without opening the app.
struct ToggleRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Record"

    @MainActor
    func perform() async throws -> some IntentResult {
        await RecordingControl.toggle?()
        return .result()
    }
}

/// Set by the app, so the intents can reach the recorder.
@MainActor
enum RecordingControl {
    static var toggle: (() async -> Void)?
    static var stop: (() -> Void)?
    static var togglePause: (() -> Void)?
}
