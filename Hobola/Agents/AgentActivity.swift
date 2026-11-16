import Foundation
import Observation

/// The changes agents made on this Mac, newest first, so the owner can see
/// what Claude or another connected app did. Kept on disk with the notes.
@MainActor
@Observable
final class AgentActivity {
    struct Entry: Codable, Hashable, Identifiable {
        let id: UUID
        let at: Date
        /// The connected app, such as "Claude", or "hobola" for the command.
        let app: String
        let tool: String
        /// What the tool said it did.
        let text: String
    }

    static let limit = 200
    nonisolated static let fileURL = TranscriptStore.dataURL.appendingPathComponent("agent-activity.json")

    private(set) var entries: [Entry] = []

    init() {
        if let data = try? Data(contentsOf: Self.fileURL),
            let stored = try? JSONDecoder().decode([Entry].self, from: data)
        {
            entries = stored
        }
    }

    func add(app: String, tool: String, text: String) {
        entries.insert(Entry(id: UUID(), at: Date(), app: app, tool: tool, text: text), at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        let entries = entries
        // One queue, in order, so an older copy never lands after a newer one.
        Self.writes.async {
            try? FileManager.default.createDirectory(
                at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(entries).write(to: Self.fileURL, options: .atomic)
        }
    }

    nonisolated private static let writes = DispatchQueue(label: "hobola.agent-activity", qos: .utility)
}
