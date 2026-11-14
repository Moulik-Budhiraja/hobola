import Foundation

/// The notes opened most recently, for the palette's Recent rows. Kept as
/// `opens.json` beside the rest of the saved data: the last 50, newest first.
struct OpensLog {
    struct Open: Codable, Equatable {
        /// "note:42" for one of this Mac's notes, "shared:<id>" for one from the notes server.
        let key: String
        let at: Date
    }

    static let limit = 50

    private(set) var opens: [Open] = []
    private let url: URL?

    /// With no `url`, nothing is read or saved.
    init(url: URL? = TranscriptStore.dataURL.appendingPathComponent("opens.json")) {
        self.url = url
        guard let url, let data = try? Data(contentsOf: url) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        opens = (try? decoder.decode([Open].self, from: data)) ?? []
    }

    static func key(_ target: SearchTarget) -> String? {
        switch target {
        case .note(let id): id == Library.unsortedId ? nil : "note:\(id)"
        case .shared(let id): "shared:\(id)"
        case .person: nil
        }
    }

    static func target(_ key: String) -> SearchTarget? {
        if key.hasPrefix("note:") { return Int(key.dropFirst(5)).map { .note($0) } }
        if key.hasPrefix("shared:") { return .shared(String(key.dropFirst(7))) }
        return nil
    }

    /// Moves a note to the front. Opening the same note again keeps one entry.
    mutating func record(_ target: SearchTarget, at date: Date = Date()) {
        guard let key = Self.key(target) else { return }
        opens.removeAll { $0.key == key }
        opens.insert(Open(key: key, at: date), at: 0)
        if opens.count > Self.limit { opens.removeLast(opens.count - Self.limit) }
        save()
    }

    private func save() {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(opens) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
