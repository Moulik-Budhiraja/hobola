import ActivityKit
import AppIntents
import Foundation

/// The Live Activity, kept on the lock screen whether or not the iPhone is
/// recording, so recording is one tap away. Shared by the app, which starts
/// and updates it, and the widget extension, which draws it.
struct RecordingActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        /// When recording started. Nil while not recording.
        var startedAt: Date?
        /// Why nothing is being kept right now, such as "Mac nearby". Nil while recording.
        var paused: String?
    }
}

/// Record on the Live Activity. As an audio recording intent it may turn the
/// microphone on from the lock screen, without opening the app.
struct StartRecordingIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Start Recording"

    @MainActor
    func perform() async throws -> some IntentResult {
        await RecordingControl.start?()
        return .result()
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

/// Set by the app, so the intents can reach the recorder.
@MainActor
enum RecordingControl {
    static var start: (() async -> Void)?
    static var stop: (() -> Void)?
}
