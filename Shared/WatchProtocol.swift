import Foundation

/// What the iPhone and Apple Watch tell each other over WatchConnectivity.
enum WatchProtocol {
    // The iPhone's application context.
    /// Whether the iPhone is recording now.
    static let phoneRecording = "phoneRecording"
    /// When the iPhone last said so, as seconds since 1970. The iPhone says it
    /// again every few minutes while recording, so a watch that stops hearing
    /// it, because it's out of range, starts recording again.
    static let updatedAt = "updatedAt"

    /// How long the iPhone's word lasts. Each message wakes the watch, so the
    /// iPhone repeats itself rarely, and the watch waits a little over two
    /// repeats before deciding the iPhone is gone.
    static let freshFor: TimeInterval = 25 * 60
    static let heartbeat: TimeInterval = 10 * 60

    // A recording file's metadata, from the watch.
    static let clipId = "id"
    static let sessionId = "session"
    static let startedAt = "startedAt"
    static let duration = "duration"
}
