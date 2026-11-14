import Foundation
import Observation
import SwiftUI

// Search over notes and what was said, for the ⌘K palette's slow tier.
//
// Notes and every transcript line are kept in two in-memory full-text
// indexes, built off the main thread and reused until something they hold
// changes. Words are stemmed, the word being typed matches as a prefix, and a
// word Hobola has learned also matches the ways it was misheard. When no
// note has every word, notes with some of them are shown.
//
// Search by meaning was tried with macOS's sentence embeddings and left out:
// on real notes the right one came first for only 4 of 9 reworded queries.

/// Where a result opens.
enum SearchTarget: Hashable {
    case note(Int)
    case shared(String)
    case person(UUID)
}

/// One thing search can find, built on the main thread and handed to the engine.
struct SearchSource {
    struct Note {
        let target: SearchTarget
        let title: String
        /// Markdown as saved, with `@S2` handles and `[[T42]]` links.
        let body: String
        let description: String
        /// Full names, for matching.
        let people: [String]
        /// What the row's second line calls them.
        let names: [String]
        let faces: [FaceStack.Face]
        let date: Date
    }

    struct Line {
        /// Index into `notes`.
        let note: Int
        let text: String
        let speakerName: String
        let speaker: SpeakerProfile?
        let color: Color
        let time: Date
        let focus: Navigation.LineFocus?
    }

    var notes: [Note] = []
    var lines: [Line] = []
    /// `S2` to the person's name now.
    var names: [String: String] = [:]
    var titles: [Int: String] = [:]
    var vocabulary: [VocabularyTerm] = []

    @MainActor
    init(model: AppModel, library: Library) {
        vocabulary = Vocabulary.load()
        for speaker in model.speakers.values {
            guard let number = speaker.number, let current = model.speaker(for: speaker.id) else { continue }
            names["S\(number)"] = current.displayName
        }
        for topic in model.topics { titles[topic.id] = model.notes[topic.id]?.title ?? topic.title }

        // Speech not sorted into a note yet is searched too, as its own entry.
        for thread in library.threads {
            let people = thread.people.compactMap { $0 }
            let threadNames = model.names(for: thread)
            notes.append(
                Note(
                    target: .note(thread.id), title: thread.title,
                    body: thread.parts.compactMap { $0.note?.body }.joined(separator: "\n"),
                    description: thread.parts.map(\.topic.description).joined(separator: " "),
                    people: people.map(\.displayName), names: people.map(threadNames.name), faces: people.map(FaceStack.Face.init), date: thread.lastStarted))
            let index = notes.count - 1
            for conversation in thread.conversations {
                for line in conversation.lines {
                    lines.append(
                        Line(
                            note: index, text: line.text, speakerName: threadNames.shortName(line.speaker),
                            speaker: line.speaker, color: Theme.nameColor(for: line.speaker), time: line.start,
                            focus: Navigation.LineFocus(segmentId: line.segmentId, turnIndex: line.turnIndex)))
                }
            }
        }

        // Notes from the workspace, without this Mac's own, which are above.
        let mine = Set(model.sharing.published.values.map(\.id))
        for note in model.sharing.copies.values where !mine.contains(note.id) {
            let people = note.people.filter { $0.handle.hasPrefix("S") }
            // Whole handles in one pass, so @S1 never eats the start of @S10.
            let body = note.body.replacing(#/@(S\d+|U-[0-9a-f]{4})/#) { match in
                note.person(String(match.1))?.name ?? "someone"
            }
            notes.append(
                Note(
                    target: .shared(note.id), title: note.title, body: body, description: "",
                    people: people.map { $0.fullName ?? $0.name }, names: people.map(\.name),
                    faces: people.map {
                        FaceStack.Face(color: Color(nsColor: .systemGray), initial: String($0.name.prefix(1)).uppercased())
                    },
                    date: note.startedAt))
            let index = notes.count - 1
            for conversation in note.transcript {
                for line in conversation.lines {
                    lines.append(
                        Line(
                            note: index, text: line.text, speakerName: note.person(line.speaker)?.name ?? "Unknown",
                            speaker: nil, color: .secondary, time: line.start, focus: nil))
                }
            }
        }
    }
}

struct SearchResults {
    struct NoteHit: Identifiable {
        let target: SearchTarget
        let title: AttributedString
        /// A piece of the note around the match. Nil when only the title matched.
        let snippet: AttributedString?
        let people: [String]
        let faces: [FaceStack.Face]
        let date: Date
        var id: SearchTarget { target }
    }

    struct LineHit: Identifiable {
        /// Index into the source's lines.
        let id: Int
        let speakerName: String
        let speaker: SpeakerProfile?
        let color: Color
        /// The line cut around its match, to show on one line.
        let text: AttributedString
        /// The whole line, with the match marked.
        let full: AttributedString
        let time: Date
        let focus: Navigation.LineFocus?
    }

    /// The lines one note said that match.
    struct Said: Identifiable {
        let target: SearchTarget
        let title: String
        let date: Date
        let lines: [LineHit]
        /// How many more lines matched than are shown.
        let more: Int
        var id: SearchTarget { target }
    }

    var query = ""
    var notes: [NoteHit] = []
    var said: [Said] = []

    var isEmpty: Bool { notes.isEmpty && said.isEmpty }
}

/// The indexes and the queries on them, off the main thread.
actor SearchEngine {
    private var source: SearchSource?
    private var notes: SearchIndex?
    private var lines: SearchIndex?
    private var alternatives: [String: Set<String>] = [:]

    static let start = "\u{2}"
    static let end = "\u{3}"

    func index(_ source: SearchSource) {
        self.source = source
        alternatives = Vocabulary.alternatives(source.vocabulary)
        notes = try? SearchIndex(columns: [("title", 8), ("people", 3), ("description", 2), ("body", 1)])
        lines = try? SearchIndex(columns: [("text", 1)])
        for (index, note) in source.notes.enumerated() {
            try? notes?.insert(
                id: Int64(index),
                [note.title, note.people.joined(separator: " "), note.description, Self.plain(note.body, source)])
        }
        for (index, line) in source.lines.enumerated() {
            try? lines?.insert(id: Int64(index), [line.text])
        }
    }

    func search(_ query: String) -> SearchResults {
        var results = SearchResults(query: query)
        guard let source, let notes, let lines else { return results }
        let terms = terms(query)
        guard !terms.isEmpty else { return results }
        let all = terms.joined(separator: " AND ")
        let any = terms.joined(separator: " OR ")

        // Notes with every word, or with some of them when none has them all.
        let noteExpressions = [
            "highlight(entries, 0, '\(Self.start)', '\(Self.end)')",
            "snippet(entries, 3, '\(Self.start)', '\(Self.end)', '…', 18)",
        ]
        var rows = (try? notes.rows(matching: all, expressions: noteExpressions, limit: 12)) ?? []
        if rows.isEmpty, terms.count > 1 {
            rows = (try? notes.rows(matching: any, expressions: noteExpressions, limit: 8)) ?? []
        }
        results.notes = rows.prefix(12).map { row in
            let note = source.notes[Int(row.id)]
            let snippet = row.values[1].contains(Self.start) ? Self.attributed(Self.flat(row.values[1])) : nil
            return SearchResults.NoteHit(
                target: note.target, title: Self.attributed(row.values[0]), snippet: snippet, people: note.names,
                faces: note.faces, date: note.date)
        }

        // What was said, grouped by note in the order the best lines came.
        let lineRows =
            (try? lines.rows(
                matching: all, expressions: ["highlight(entries, 0, '\(Self.start)', '\(Self.end)')"], limit: 200))
            ?? []
        var order: [Int] = []
        var grouped: [Int: [SearchResults.LineHit]] = [:]
        for row in lineRows {
            let line = source.lines[Int(row.id)]
            if grouped[line.note] == nil { order.append(line.note) }
            grouped[line.note, default: []].append(
                SearchResults.LineHit(
                    id: Int(row.id), speakerName: line.speakerName, speaker: line.speaker, color: line.color,
                    text: Self.attributed(Self.windowed(row.values[0])), full: Self.attributed(row.values[0]),
                    time: line.time, focus: line.focus))
        }
        results.said = order.prefix(20).map { index in
            let note = source.notes[index]
            let hits = grouped[index] ?? []
            return SearchResults.Said(
                target: note.target, title: note.title, date: note.date, lines: Array(hits.prefix(3)),
                more: max(hits.count - 3, 0))
        }
        return results
    }

    /// The query as FTS5 terms: each word quoted, the last one a prefix while
    /// it's being typed, and a learned word joined with its misheard spellings.
    private func terms(_ query: String) -> [String] {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let typing = query.last.map { $0.isLetter || $0.isNumber } ?? false
        return words.enumerated().map { index, word in
            // The whole word is stemmed, so "repay" finds "repayment". The
            // prefix isn't, so both are asked for while a word is being typed.
            var forms = ["\"\(word)\""]
            if typing && index == words.count - 1 { forms.append("\"\(word)\"*") }
            forms += (alternatives[word] ?? []).sorted().map { "\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
            return forms.count == 1 ? forms[0] : "(\(forms.joined(separator: " OR ")))"
        }
    }

    /// A note's body as plain text: names for handles, titles for links.
    private static func plain(_ body: String, _ source: SearchSource) -> String {
        var text = body
        if text.contains("@") {
            text = text.replacing(#/@(S\d+|U-[0-9a-f]{4})/#) { match in source.names[String(match.1)] ?? "someone" }
        }
        if text.contains("[[T") {
            text = text.replacing(#/\[\[T(\d+)\]\]/#) { match in Int(match.1).flatMap { source.titles[$0] } ?? "" }
        }
        return text
    }

    /// A snippet on one line, without Markdown's headings, bullets and emphasis.
    private static func flat(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline)
            .map { line in
                line.trimmingCharacters(in: .whitespaces)
                    .replacing(#/^(#+|[-*+])\s+/#, with: "")
                    .replacingOccurrences(of: "**", with: "")
            }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    /// A marked line cut so its first match shows in a one-line row.
    static func windowed(_ marked: String) -> String {
        guard let first = marked.range(of: start), let close = marked.range(of: end, range: first.upperBound..<marked.endIndex)
        else { return marked }
        let before = marked.distance(from: marked.startIndex, to: first.lowerBound)
        let length = marked.distance(from: first.upperBound, to: close.lowerBound)
        let plain = String(marked[..<first.lowerBound])
        let drop = Snippet.cut(plain + "x", matchStart: before, matchEnd: before + length)
        return drop == 0 ? marked : "…" + String(marked.dropFirst(drop))
    }

    /// Text with the matched words marked.
    static func attributed(_ marked: String) -> AttributedString {
        var result = AttributedString()
        for (index, part) in marked.components(separatedBy: start).enumerated() {
            guard index > 0 else {
                result += AttributedString(part)
                continue
            }
            let pieces = part.components(separatedBy: end)
            var match = AttributedString(pieces[0])
            match.backgroundColor = Theme.highlight
            result += match
            if pieces.count > 1 { result += AttributedString(pieces.dropFirst().joined()) }
        }
        return result
    }
}

/// Runs the palette's slow tier: each query as it's typed, newest answer kept.
@MainActor
final class PaletteSearch {
    /// What the index was built from, for showing the lines around a hit.
    private(set) var source: SearchSource?
    /// How long the last search took to answer, in seconds.
    private(set) var lastDuration: TimeInterval = 0

    private let engine = SearchEngine()
    private var task: Task<Void, Never>?
    /// The library, the workspace's notes and the learned words the index was built from.
    private var indexedKey = ""

    private func key(_ model: AppModel) -> String {
        _ = model.library
        let learned = (try? Vocabulary.fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return "\(model.libraryVersion)|\(model.sharing.copiesVersion)|\(learned?.timeIntervalSince1970 ?? 0)"
    }

    /// Builds the index when what it holds has changed, off the main thread.
    func prepare(_ model: AppModel) {
        let key = key(model)
        guard key != indexedKey else { return }
        indexedKey = key
        let sourceStarted = DispatchTime.now().uptimeNanoseconds
        let source = SearchSource(model: model, library: model.library)
        HangWatch.markIfSlow("search source", since: sourceStarted)
        self.source = source
        let earlier = task
        task = Task { [engine] in
            await earlier?.value
            await engine.index(source)
        }
    }

    /// Searches for `query` and hands the answer back on the main thread.
    func search(_ query: String, model: AppModel, done: @escaping (SearchResults) -> Void) {
        prepare(model)
        let indexing = task
        Task { [engine] in
            await indexing?.value
            let started = Date()
            let found = await engine.search(query)
            lastDuration = Date().timeIntervalSince(started)
            done(found)
        }
    }
}

extension Navigation {
    func open(_ target: SearchTarget, focus: LineFocus?) {
        switch target {
        case .note(let id): push(.note(id), focus: focus)
        case .shared(let id): push(.sharedNote(id))
        case .person(let id): push(.person(id))
        }
    }
}
