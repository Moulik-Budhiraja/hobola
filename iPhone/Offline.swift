import CryptoKit
import Foundation

/// The last account, lists and notes the server sent, kept on disk so the app
/// has something to show before the network answers, or without one. Each
/// account has its own folder, named from its token, and signing out deletes
/// them all.
final class Offline: Sendable {
    /// What `/api/mac/me` and `notes.count` last said.
    struct SavedAccount: Codable {
        var me: ServerMe
        var myCount: Int?
    }

    private struct SavedList: Codable {
        let kind: String
        let spaceId: String?
        let folderId: String?
        let notes: [SharedNoteSummary]
    }

    let token: String
    private let folder: URL

    /// Writes and deletions happen here, in the order they were asked for.
    private static let queue = DispatchQueue(label: "dev.moulik.hobola.ios.offline", qos: .utility)
    /// The notes kept, newest opened first. Older ones are deleted at launch.
    private static let notesKept = 300

    private static let root: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Offline", isDirectory: true)
    }()

    init(token: String) {
        self.token = token
        let digest = SHA256.hash(data: Data("\(NotesServer.baseURL.absoluteString) \(token)".utf8))
        let name = digest.prefix(12).map { String(format: "%02x", $0) }.joined()
        folder = Self.root.appendingPathComponent(name, isDirectory: true)
    }

    /// Deletes every account's copy.
    static func removeAll() {
        queue.async { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: Reading

    func account() -> SavedAccount? {
        read(SavedAccount.self, from: "account.json")
    }

    func lists() -> [NoteScope: [SharedNoteSummary]] {
        let files = (try? FileManager.default.contentsOfDirectory(at: listsFolder, includingPropertiesForKeys: nil)) ?? []
        var lists: [NoteScope: [SharedNoteSummary]] = [:]
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                let saved = try? Self.decoder.decode(SavedList.self, from: data),
                let scope = NoteScope(kind: saved.kind, spaceId: saved.spaceId, folderId: saved.folderId)
            else { continue }
            lists[scope] = saved.notes
        }
        return lists
    }

    func note(_ id: String) -> SharedNote? {
        read(SharedNote.self, from: "notes/\(Self.fileName(id)).json")
    }

    // MARK: Writing

    func save(_ account: SavedAccount) {
        write(account, to: "account.json")
    }

    func save(_ notes: [SharedNoteSummary], for scope: NoteScope) {
        let saved = SavedList(kind: scope.kind, spaceId: scope.spaceId, folderId: scope.folderId, notes: notes)
        write(saved, to: "lists/\(Self.fileName(scope.fileKey)).json")
    }

    func save(_ note: SharedNote) {
        write(note, to: "notes/\(Self.fileName(note.id)).json")
    }

    func remove(noteId: String) {
        let url = folder.appendingPathComponent("notes/\(Self.fileName(noteId)).json")
        Self.queue.async { try? FileManager.default.removeItem(at: url) }
    }

    /// Deletes what an earlier sign-in left behind, and all but the notes
    /// opened most recently.
    func trim() {
        let mine = self.folder.lastPathComponent
        let folder = notesFolder
        Self.queue.async {
            let accounts = (try? FileManager.default.contentsOfDirectory(at: Self.root, includingPropertiesForKeys: nil)) ?? []
            for account in accounts where account.lastPathComponent != mine {
                try? FileManager.default.removeItem(at: account)
            }
            let keys: [URLResourceKey] = [.contentModificationDateKey]
            guard let files = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys),
                files.count > Self.notesKept
            else { return }
            let dated = files.map { file in
                (file, (try? file.resourceValues(forKeys: Set(keys)))?.contentModificationDate ?? .distantPast)
            }
            for (file, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(Self.notesKept) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: Files

    private var listsFolder: URL { folder.appendingPathComponent("lists", isDirectory: true) }
    private var notesFolder: URL { folder.appendingPathComponent("notes", isDirectory: true) }

    private func read<Value: Decodable>(_ type: Value.Type, from path: String) -> Value? {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(path)) else { return nil }
        return try? Self.decoder.decode(Value.self, from: data)
    }

    private func write<Value: Encodable>(_ value: Value, to path: String) {
        guard let data = try? Self.encoder.encode(value) else { return }
        let url = folder.appendingPathComponent(path)
        Self.queue.async {
            let manager = FileManager.default
            if !manager.fileExists(atPath: Self.root.path) {
                try? manager.createDirectory(at: Self.root, withIntermediateDirectories: true)
                // The server has it all, so it isn't backed up.
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                var root = Self.root
                try? root.setResourceValues(values)
            }
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// Server IDs are letters, digits and dashes. Anything else is left out of the name.
    private static func fileName(_ id: String) -> String {
        String(id.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" })
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }()
}

extension NoteScope {
    fileprivate var kind: String {
        switch self {
        case .recent: "recent"
        case .mine: "mine"
        case .folder: "folder"
        }
    }

    fileprivate var spaceId: String? {
        if case .folder(let spaceId, _) = self { return spaceId }
        return nil
    }

    fileprivate var folderId: String? {
        if case .folder(_, let folderId) = self { return folderId }
        return nil
    }

    fileprivate var fileKey: String {
        switch self {
        case .recent: "recent"
        case .mine: "mine"
        case .folder(let spaceId, let folderId): "folder_\(spaceId)_\(folderId ?? "top")"
        }
    }

    fileprivate init?(kind: String, spaceId: String?, folderId: String?) {
        switch kind {
        case "recent": self = .recent
        case "mine": self = .mine
        case "folder":
            guard let spaceId else { return nil }
            self = .folder(spaceId: spaceId, folderId: folderId)
        default: return nil
        }
    }
}
