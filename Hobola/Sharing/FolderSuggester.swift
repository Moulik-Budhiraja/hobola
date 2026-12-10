import Foundation

/// Where the agent thinks a private note belongs, and what came of it. Kept
/// in `suggestions.json` next to the notes, by thread ID, so a note is looked
/// at once and a suggestion the owner dismissed never comes back.
struct FolderSuggestion: Codable, Hashable {
    enum State: String, Codable {
        /// Shown on the note until the owner moves or dismisses it.
        case suggested
        /// Looked at, and it belongs in none of the folders there were.
        case none
        case accepted
        case dismissed
    }

    var state: State
    var spaceId: String?
    /// Nil with a space is the top of the space.
    var folderId: String?
    var checkedAt: Date
    /// The folders there were to choose from, as `FolderSuggester.fingerprint`
    /// has them. A note that belonged in none is looked at again once there
    /// are others.
    var choices: String?

    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("suggestions.json")

    static func load() -> [Int: FolderSuggestion] {
        guard let data = try? Data(contentsOf: fileURL),
            let stored = try? TopicStore.decoder.decode([String: FolderSuggestion].self, from: data)
        else { return [:] }
        return Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in Int(key).map { ($0, value) } })
    }

    static func save(_ suggestions: [Int: FolderSuggestion]) {
        let stored = Dictionary(uniqueKeysWithValues: suggestions.map { (String($0.key), $0.value) })
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? TopicStore.encoder.encode(stored).write(to: fileURL, options: .atomic)
    }
}

/// Asks a Codex agent which existing folder, if any, each newly written
/// private note belongs in.
///
/// A folder is only offered once it holds a few notes, since that's all the
/// agent has to go on: the titles, people and openings of what's already
/// there. An empty folder, or one with a note or two, says too little about
/// what it's for. Everything the agent needs is in the prompt and its answer
/// is its final message, so it runs no commands.
enum FolderSuggester {
    /// A folder needs this many notes before notes are suggested for it.
    static let minimumNotes = 3
    /// The most notes decided in one run.
    static let batch = 12
    /// Notes last talked about longer ago than this aren't looked at.
    static let recent: TimeInterval = 14 * 24 * 3600
    /// What came of a note is kept this long. By then it's too old to be looked at again.
    static let kept: TimeInterval = 90 * 24 * 3600
    /// The newest notes of each folder shown to the agent, and the most folders.
    static let examples = 6
    /// How much of each of those notes it reads.
    static let excerptLength = 280
    static let maximumFolders = 40
    static let runTimeout: TimeInterval = 5 * 60
    static let retryDelay: TimeInterval = 30 * 60

    static let runsURL = TranscriptStore.dataURL.appendingPathComponent("Runs/folders", isDirectory: true)

    /// A note already in a folder, as the agent sees it.
    struct Example: Hashable {
        let title: String
        let date: Date
        let people: [String]
        let excerpt: String
    }

    /// A folder, or the top of a space, with enough notes to go on.
    struct Folder: Hashable {
        /// "F3". Numbered per run.
        var label: String
        let spaceId: String
        let folderId: String?
        /// "Proletic / Hobola".
        let path: String
        let noteCount: Int
        let examples: [Example]
        /// Titles of notes the owner declined to move here.
        var declined: [String] = []

        var key: String { "\(spaceId)/\(folderId ?? "")" }
    }

    /// A private note to decide on.
    struct Candidate: Hashable {
        /// "N2". Numbered per run.
        let label: String
        let threadId: Int
        let title: String
        let date: Date
        let people: [String]
        let body: String
    }

    /// The folders with enough notes, the ones with most notes first.
    /// `example` says how a note already in a folder is shown to the agent,
    /// or nil to leave it out.
    static func folders(
        spaces: [ServerSpace], notes: [SharedNote], example: (SharedNote) -> Example? = FolderSuggester.example
    ) -> [Folder] {
        var all: [Folder] = []
        for space in spaces {
            let inSpace = notes.filter { $0.spaceId == space.id }
            let places: [(id: String?, path: String)] =
                [(nil, "\(space.name) (top of the space, in no folder)")]
                + space.folders.map { ($0.id, space.path(to: $0.id)) }
            for place in places {
                let inside = inSpace.filter { $0.folderId == place.id }.sorted { $0.startedAt > $1.startedAt }
                guard inside.count >= minimumNotes else { continue }
                all.append(
                    Folder(
                        label: "", spaceId: space.id, folderId: place.id, path: place.path, noteCount: inside.count,
                        examples: Array(inside.lazy.compactMap(example).prefix(examples))))
            }
        }
        let kept = all.sorted { ($0.noteCount, $1.key) > ($1.noteCount, $0.key) }.prefix(maximumFolders)
        return kept.enumerated().map { index, folder in
            var folder = folder
            folder.label = "F\(index + 1)"
            return folder
        }
    }

    static func folders(
        spaces: [ServerSpace], notes: [SharedNoteMeta], example: (SharedNoteMeta) -> Example?
    ) -> [Folder] {
        var all: [Folder] = []
        for space in spaces {
            let inSpace = notes.filter { $0.spaceId == space.id }
            let places: [(id: String?, path: String)] =
                [(nil, "\(space.name) (top of the space, in no folder)")]
                + space.folders.map { ($0.id, space.path(to: $0.id)) }
            for place in places {
                let inside = inSpace.filter { $0.folderId == place.id }.sorted { $0.startedAt > $1.startedAt }
                guard inside.count >= minimumNotes else { continue }
                all.append(
                    Folder(
                        label: "", spaceId: space.id, folderId: place.id, path: place.path, noteCount: inside.count,
                        examples: Array(inside.lazy.compactMap(example).prefix(examples))))
            }
        }
        let kept = all.sorted { ($0.noteCount, $1.key) > ($1.noteCount, $0.key) }.prefix(maximumFolders)
        return kept.enumerated().map { index, folder in
            var folder = folder
            folder.label = "F\(index + 1)"
            return folder
        }
    }

    static func hasEligibleFolders(spaces: [ServerSpace], notes: [SharedNoteMeta]) -> Bool {
        for space in spaces {
            let inSpace = notes.filter { $0.spaceId == space.id }
            if inSpace.filter({ $0.folderId == nil }).count >= minimumNotes { return true }
            for folder in space.folders where inSpace.filter({ $0.folderId == folder.id }).count >= minimumNotes {
                return true
            }
        }
        return false
    }

    /// Changes when the folders there are to choose from do.
    static func fingerprint(_ folders: [Folder]) -> String {
        folders.map(\.key).sorted().joined(separator: ",")
    }

    /// A note as the server's copy of it has it.
    static func example(_ note: SharedNote) -> Example {
        let numbered = note.people.filter { $0.handle.hasPrefix("S") }
        return Example(
            title: note.title, date: note.startedAt, people: numbered.map(\.name),
            excerpt: excerpt(named(note.body, in: note), limit: excerptLength))
    }

    /// A published note's Markdown with its `@S2` handles written out as names.
    private static func named(_ body: String, in note: SharedNote) -> String {
        body.replacing(#/@(S\d+|U-[0-9a-f]{4})/#) { match in
            note.person(String(match.1))?.name ?? "someone"
        }
    }

    /// The start of a note's Markdown on one line.
    static func excerpt(_ body: String, limit: Int) -> String {
        let flat = body.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
    }

    // MARK: The prompt

    static func prompt(folders: [Folder], notes: [Candidate]) -> String {
        let base = Bundle.main.url(forResource: "folder-suggester", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        var text = base + "\n\n## This run\n\n### Folders\n"
        for folder in folders {
            text += "\n#### \(folder.label): \(folder.path) (\(folder.noteCount) notes)\n"
            for example in folder.examples {
                text += "- \(day(example.date)) \"\(example.title)\"\(with(example.people)): \(example.excerpt)\n"
            }
            if !folder.declined.isEmpty {
                text += "The owner declined to move these here: "
                    + folder.declined.map { "\"\($0)\"" }.joined(separator: ", ") + "\n"
            }
        }
        text += "\n### Notes to decide\n"
        for note in notes {
            text += "\n#### \(note.label): \"\(note.title)\"\n\(day(note.date))\(with(note.people))\n\n"
            text += excerpt(note.body, limit: 1500) + "\n"
        }
        text += "\nAnswer for \(notes.map(\.label).joined(separator: ", ")).\n"
        return text
    }

    private static func with(_ people: [String]) -> String {
        people.isEmpty ? "" : " with \(people.joined(separator: ", "))"
    }

    private static func day(_ date: Date) -> String {
        date.formatted(.dateTime.year().month(.abbreviated).day())
    }

    // MARK: The answer

    private struct Answer: Decodable {
        struct Item: Decodable {
            let note: String
            let folder: String?
        }
        let notes: [Item]
    }

    /// The folder chosen for each note, by thread ID: nil for a note that
    /// belongs in none, or that the agent left out. Nil altogether when the
    /// answer can't be read.
    static func parse(_ report: String, folders: [Folder], notes: [Candidate]) -> [Int: Folder?]? {
        guard let open = report.firstIndex(of: "{"), let close = report.lastIndex(of: "}"), open < close,
            let answer = try? JSONDecoder().decode(Answer.self, from: Data(report[open...close].utf8))
        else { return nil }
        var chosen: [Int: Folder?] = [:]
        for note in notes { chosen[note.threadId] = .some(nil) }
        for item in answer.notes {
            guard let note = notes.first(where: { $0.label == item.note.uppercased() }) else { continue }
            let folder = item.folder.flatMap { label in folders.first { $0.label == label.uppercased() } }
            chosen[note.threadId] = .some(folder)
        }
        return chosen
    }

    // MARK: Running

    private static let codex = CodexRunner()

    /// Runs the agent on a prompt and returns its final message. The working
    /// folder holds a copy of the notes it read, so it goes as soon as the
    /// run is over.
    static func run(_ prompt: String) async -> String {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let folder = runsURL.appendingPathComponent(stamp, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return ""
        }
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = await codex.run(prompt: prompt, in: folder, timeout: runTimeout, effort: "medium")
        if !result.summary.isEmpty { print("Folder suggester: \(result.summary)") }
        return result.exitCode == 0 ? result.report : ""
    }
}
