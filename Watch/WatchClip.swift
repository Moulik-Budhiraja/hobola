import Foundation

/// A recording file the watch hands the iPhone, described in the transfer's
/// metadata so the iPhone can queue it like one of its own.
struct WatchClip: Codable, Hashable {
    let id: UUID
    /// The recording it's part of, from pressing record to pressing stop.
    let sessionId: UUID
    let startedAt: Date
    let duration: TimeInterval

    var metadata: [String: Any] {
        [
            "id": id.uuidString,
            "sessionId": sessionId.uuidString,
            "startedAt": startedAt.timeIntervalSince1970,
            "duration": duration,
        ]
    }

    init(id: UUID, sessionId: UUID, startedAt: Date, duration: TimeInterval) {
        self.id = id
        self.sessionId = sessionId
        self.startedAt = startedAt
        self.duration = duration
    }

    init?(metadata: [String: Any]?) {
        guard let metadata,
            let id = (metadata["id"] as? String).flatMap(UUID.init(uuidString:)),
            let sessionId = (metadata["sessionId"] as? String).flatMap(UUID.init(uuidString:)),
            let startedAt = metadata["startedAt"] as? TimeInterval,
            let duration = metadata["duration"] as? TimeInterval
        else { return nil }
        self.init(
            id: id, sessionId: sessionId, startedAt: Date(timeIntervalSince1970: startedAt), duration: duration)
    }
}
