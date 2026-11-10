import Foundation

/// A finished topic's note, written by the note writer agent.
struct Note: Codable, Identifiable, Hashable {
    var id: Int { topicId }
    let topicId: Int
    var title: String
    /// Markdown after the title line: `###` sections and `-` bullets. People
    /// appear as `@S2` handles and other notes as `[[T42]]` links, so names and
    /// titles render as they are now.
    var body: String
    var writtenAt: Date
}

/// A speaker label the note writer thought was wrong.
struct SpeakerFlag: Codable, Hashable {
    let topicId: Int
    let segmentId: UUID
    let reason: String
    let flaggedAt: Date
}

/// Notes and speaker flags, saved in `notes.json` next to the recordings.
actor NoteStore {
    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("notes.json")

    struct Stored: Codable {
        var notes: [Note] = []
        var speakerFlags: [SpeakerFlag] = []
    }

    private(set) var data: Stored

    init() {
        if let raw = try? Data(contentsOf: Self.fileURL),
            let stored = try? TopicStore.decoder.decode(Stored.self, from: raw)
        {
            data = stored
        } else {
            data = Stored()
        }
    }

    /// Reloads from disk, for readers that run beside the writer.
    func reload() {
        if let raw = try? Data(contentsOf: Self.fileURL),
            let stored = try? TopicStore.decoder.decode(Stored.self, from: raw)
        {
            data = stored
        }
    }

    func note(for topicId: Int) -> Note? {
        data.notes.first { $0.topicId == topicId }
    }

    /// Deletes these topics' notes, so they're written again from the
    /// transcript as it is now.
    func remove(_ topicIds: Set<Int>) throws {
        let before = data.notes.count
        data.notes.removeAll { topicIds.contains($0.topicId) }
        data.speakerFlags.removeAll { topicIds.contains($0.topicId) }
        guard data.notes.count != before else { return }
        try TopicStore.encoder.encode(data).write(to: Self.fileURL, options: .atomic)
    }

    func save(_ note: Note, flags: [SpeakerFlag]) throws {
        data.notes.removeAll { $0.topicId == note.topicId }
        data.notes.append(note)
        data.notes.sort { $0.topicId < $1.topicId }
        data.speakerFlags.removeAll { $0.topicId == note.topicId }
        data.speakerFlags += flags
        try FileManager.default.createDirectory(
            at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TopicStore.encoder.encode(data).write(to: Self.fileURL, options: .atomic)
    }
}
