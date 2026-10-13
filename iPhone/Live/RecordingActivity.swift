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
}
