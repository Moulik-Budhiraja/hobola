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
    /// The signed-in account's ID, which picks the Mac beacon to look for.
    static let account = "account"

    /// How long the iPhone's word lasts.
    static let freshFor: TimeInterval = 15 * 60
    static let heartbeat: TimeInterval = 5 * 60

    // A recording file's metadata, from the watch.
    static let clipId = "id"
    static let sessionId = "session"
    static let startedAt = "startedAt"
    static let duration = "duration"
}
