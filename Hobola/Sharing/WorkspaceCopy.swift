import Foundation

/// This Mac's copy of everything the account can see on the notes server:
/// its own notes from every Mac, the notes in its spaces, and the spaces,
/// folders and members. The app and the `hobola` command read the copy, so
/// both work offline. The server is the backup, and sync keeps the two the same.
///
/// Each note is the server's JSON as it came, in `Workspace/notes/<id>.json`.
enum WorkspaceCopy {
    static let folderURL = TranscriptStore.dataURL.appendingPathComponent("Workspace", isDirectory: true)
    static let notesURL = folderURL.appendingPathComponent("notes", isDirectory: true)
    static let meURL = folderURL.appendingPathComponent("me.json")

    static func loadNotes() -> [String: SharedNote] {
        let files = (try? FileManager.default.contentsOfDirectory(at: notesURL, includingPropertiesForKeys: nil)) ?? []
        var notes: [String: SharedNote] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                let note = try? NotesServer.decoder.decode(SharedNote.self, from: data)
            else { continue }
            notes[note.id] = note
        }
        return notes
    }

    static func loadMe() -> ServerMe? {
        guard let data = try? Data(contentsOf: meURL) else { return nil }
        return try? NotesServer.decoder.decode(ServerMe.self, from: data)
    }

    /// Fetches who's signed in, with their spaces and folders, and keeps it.
    static func fetchMe(_ server: NotesServer) async throws -> ServerMe {
        let data = try await server.data("GET", "/api/mac/me", body: nil as NotesServer.Empty?)
        let me = try NotesServer.decoder.decode(ServerMe.self, from: data)
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try? data.write(to: meURL, options: .atomic)
        return me
    }

    /// Fetches the notes that changed since `notes` and drops the ones this
    /// account can no longer see. Returns the notes now kept.
    static func refresh(_ notes: [String: SharedNote], from server: NotesServer) async throws -> [String: SharedNote] {
        struct Versions: Decodable {
            struct Entry: Decodable { let id: String; let version: String }
            let notes: [Entry]
        }
        struct Request: Encodable { let ids: [String] }

        let versions: Versions = try await server.get("/api/mac/library")
        let fm = FileManager.default
        try fm.createDirectory(at: notesURL, withIntermediateDirectories: true)
        var notes = notes

        let listed = Set(versions.notes.map(\.id))
        for id in notes.keys where !listed.contains(id) {
            notes[id] = nil
            try? fm.removeItem(at: fileURL(id))
        }

        let changed = versions.notes.filter { notes[$0.id]?.version != $0.version }.map(\.id)
        for start in stride(from: 0, to: changed.count, by: 50) {
            let batch = Array(changed[start..<min(start + 50, changed.count)])
            let data = try await server.data("POST", "/api/mac/library", body: Request(ids: batch))
            guard let items = try JSONSerialization.jsonObject(with: data) as? [Any] else { continue }
            for item in items {
                let json = try JSONSerialization.data(withJSONObject: item)
                guard let note = try? NotesServer.decoder.decode(SharedNote.self, from: json) else { continue }
                try json.write(to: fileURL(note.id), options: .atomic)
                notes[note.id] = note
            }
        }
        return notes
    }

    /// Everything the copy holds, for signing out.
    /// Deletes one kept note, for a note that Forget removed.
    static func removeNote(_ id: String) {
        try? FileManager.default.removeItem(at: fileURL(id))
    }

    static func remove() {
        try? FileManager.default.removeItem(at: folderURL)
    }

    private static func fileURL(_ id: String) -> URL {
        // IDs are UUIDs. Anything else is kept out of the path.
        let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return notesURL.appendingPathComponent("\(safe).json")
    }
}

extension SharedNoteSummary {
    /// A list row for a kept note, the same as the server's lists: everyone
    /// else first and the owner last, coloured by speaker number.
    init(_ note: SharedNote) {
        let numbered = note.people.filter { $0.handle.hasPrefix("S") }
        let shown = numbered.filter { !$0.isOwner } + numbered.filter(\.isOwner)
        self.init(
            id: note.id, title: note.title, spaceId: note.spaceId, folderId: note.folderId, ownerId: note.ownerId,
            ownerName: note.ownerName, startedAt: note.startedAt, durationSeconds: note.durationSeconds,
            people: shown.map(\.name),
            faces: shown.map { Face(name: $0.name, slot: $0.isOwner ? nil : Self.slot($0.handle)) })
    }

    /// The server's `speakerSlot`: S1 is the first of seven hues.
    private static func slot(_ handle: String) -> Int? {
        guard handle.hasPrefix("S"), let number = Int(handle.dropFirst()), number > 0 else { return nil }
        return (number - 1) % 7 + 1
    }
}
