import Foundation

/// Lightweight metadata for a workspace note kept in memory for lists, palette
/// rows, and sync version checks. Full bodies and transcripts stay on disk in
/// `Workspace/notes/<id>.json` and are read only when opened or searched.
struct SharedNoteMeta: Codable, Hashable, Identifiable, Sendable {
    let id: String
    let title: String
    let ownerId: String
    let ownerName: String
    let spaceId: String?
    let spaceName: String?
    let folderId: String?
    let startedAt: Date
    let durationSeconds: Int
    let people: [SharedNote.Person]
    var sourceKey: String? = nil
    var unsorted: Bool? = nil
    var version: String? = nil

    init(_ note: SharedNote) {
        self.id = note.id
        self.title = note.title
        self.ownerId = note.ownerId
        self.ownerName = note.ownerName
        self.spaceId = note.spaceId
        self.spaceName = note.spaceName
        self.folderId = note.folderId
        self.startedAt = note.startedAt
        self.durationSeconds = note.durationSeconds
        self.people = note.people
        self.sourceKey = note.sourceKey
        self.unsorted = note.unsorted
        self.version = note.version
    }

    func moved(to spaceId: String?, folderId: String?, in space: ServerSpace?) -> SharedNoteMeta {
        SharedNoteMeta(
            id: id, title: title, ownerId: ownerId, ownerName: ownerName,
            spaceId: spaceId, spaceName: space?.name, folderId: folderId, startedAt: startedAt,
            durationSeconds: durationSeconds, people: people, sourceKey: sourceKey,
            unsorted: unsorted, version: version)
    }

    init(
        id: String, title: String, ownerId: String, ownerName: String, spaceId: String?, spaceName: String?,
        folderId: String?, startedAt: Date, durationSeconds: Int, people: [SharedNote.Person],
        sourceKey: String? = nil, unsorted: Bool? = nil, version: String? = nil
    ) {
        self.id = id
        self.title = title
        self.ownerId = ownerId
        self.ownerName = ownerName
        self.spaceId = spaceId
        self.spaceName = spaceName
        self.folderId = folderId
        self.startedAt = startedAt
        self.durationSeconds = durationSeconds
        self.people = people
        self.sourceKey = sourceKey
        self.unsorted = unsorted
        self.version = version
    }
}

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
    static let metaIndexURL = folderURL.appendingPathComponent("meta-index.json")

    /// Loads lightweight metadata for every saved workspace note without
    /// decoding full note bodies or transcripts into memory.
    static func loadMeta() -> [String: SharedNoteMeta] {
        let files = (try? FileManager.default.contentsOfDirectory(at: notesURL, includingPropertiesForKeys: nil)) ?? []
        let jsonFiles = files.filter { $0.pathExtension == "json" }
        let fileIds = Set(jsonFiles.map { $0.deletingPathExtension().lastPathComponent })

        var index: [String: SharedNoteMeta] = [:]
        if let data = try? Data(contentsOf: metaIndexURL),
            let cached = try? NotesServer.decoder.decode([String: SharedNoteMeta].self, from: data)
        {
            index = cached
        }
        var dirty = false
        for id in Array(index.keys) where !fileIds.contains(id) {
            index.removeValue(forKey: id)
            dirty = true
        }
        for file in jsonFiles {
            let id = file.deletingPathExtension().lastPathComponent
            if index[id] != nil { continue }
            autoreleasepool {
                guard let data = try? Data(contentsOf: file),
                    let meta = try? NotesServer.decoder.decode(SharedNoteMeta.self, from: data)
                else { return }
                index[meta.id] = meta
                dirty = true
            }
        }
        if dirty || (!index.isEmpty && !FileManager.default.fileExists(atPath: metaIndexURL.path)) {
            saveMetaIndex(index)
        }
        return index
    }

    /// Reads one full workspace note (body + transcript) from disk on demand.
    static func loadNote(_ id: String) -> SharedNote? {
        guard let data = try? Data(contentsOf: fileURL(id)) else { return nil }
        return try? NotesServer.decoder.decode(SharedNote.self, from: data)
    }

    private static func saveMetaIndex(_ index: [String: SharedNoteMeta]) {
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(index).write(to: metaIndexURL, options: .atomic)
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
    /// account can no longer see. Returns the metadata now kept.
    static func refresh(_ notes: [String: SharedNoteMeta], from server: NotesServer) async throws -> [String: SharedNoteMeta] {
        struct Versions: Decodable {
            struct Entry: Decodable { let id: String; let version: String }
            let notes: [Entry]
        }
        struct Request: Encodable { let ids: [String] }

        let versions: Versions = try await server.get("/api/mac/library")
        let fm = FileManager.default
        try fm.createDirectory(at: notesURL, withIntermediateDirectories: true)
        var notes = notes
        var dirty = false

        let listed = Set(versions.notes.map(\.id))
        for id in notes.keys where !listed.contains(id) {
            notes[id] = nil
            try? fm.removeItem(at: fileURL(id))
            dirty = true
        }

        let changed = versions.notes.filter { notes[$0.id]?.version != $0.version }.map(\.id)
        for start in stride(from: 0, to: changed.count, by: 50) {
            let batch = Array(changed[start..<min(start + 50, changed.count)])
            let data = try await server.data("POST", "/api/mac/library", body: Request(ids: batch))
            guard let items = try JSONSerialization.jsonObject(with: data) as? [Any] else { continue }
            for item in items {
                let json = try JSONSerialization.data(withJSONObject: item)
                guard let meta = try? NotesServer.decoder.decode(SharedNoteMeta.self, from: json) else { continue }
                try json.write(to: fileURL(meta.id), options: .atomic)
                notes[meta.id] = meta
                dirty = true
            }
        }
        if dirty { saveMetaIndex(notes) }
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
    init(_ note: SharedNoteMeta) {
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
