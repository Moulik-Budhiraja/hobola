import Foundation
import Observation
import SwiftUI

// Search over notes, what was said, and people, with results as you type.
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
        /// Names, for matching and for the row's second line.
        let people: [String]
        let faces: [FaceStack.Face]
        let date: Date
    }

    struct Line {
        /// Index into `notes`.
        let note: Int
        let text: String
        let speakerName: String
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
            notes.append(
                Note(
                    target: .note(thread.id), title: thread.title,
                    body: thread.parts.compactMap { $0.note?.body }.joined(separator: "\n"),
                    description: thread.parts.map(\.topic.description).joined(separator: " "),
                    people: people.map(\.displayName), faces: people.map(FaceStack.Face.init), date: thread.lastStarted))
            let index = notes.count - 1
            for conversation in thread.conversations {
                for line in conversation.lines {
                    lines.append(
                        Line(
                            note: index, text: line.text, speakerName: line.speaker?.shortName ?? "Unknown",
                            color: Theme.nameColor(for: line.speaker), time: line.start,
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
                    people: people.map(\.name),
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
                            color: .secondary, time: line.start, focus: nil))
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
        let id: Int
        let speakerName: String
        let color: Color
        let text: AttributedString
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

    private static let start = "\u{2}"
    private static let end = "\u{3}"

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
                target: note.target, title: Self.attributed(row.values[0]), snippet: snippet, people: note.people,
                faces: note.faces, date: note.date)
        }

        // What was said, grouped by note in the order the best lines came.
        let lineRows =
            (try? lines.rows(
                matching: all, expressions: ["snippet(entries, 0, '\(Self.start)', '\(Self.end)', '…', 28)"], limit: 200))
            ?? []
        var order: [Int] = []
        var grouped: [Int: [SearchResults.LineHit]] = [:]
        for row in lineRows {
            let line = source.lines[Int(row.id)]
            if grouped[line.note] == nil { order.append(line.note) }
            grouped[line.note, default: []].append(
                SearchResults.LineHit(
                    id: Int(row.id), speakerName: line.speakerName, color: line.color,
                    text: Self.attributed(row.values[0]), time: line.time, focus: line.focus))
        }
        results.said = order.prefix(10).map { index in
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

    /// Text with the matched words marked.
    private static func attributed(_ marked: String) -> AttributedString {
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

/// The search on screen: runs each query as it's typed and keeps the newest answer.
@MainActor
@Observable
final class SearchModel {
    private(set) var results = SearchResults()
    /// People whose names match, found here since there are only a few.
    private(set) var people: [SpeakerProfile] = []
    /// The row the arrow keys are on.
    var selection = 0

    @ObservationIgnored private let engine = SearchEngine()
    @ObservationIgnored private var task: Task<Void, Never>?
    /// What the index was built from: the library, the workspace's notes and the learned words.
    @ObservationIgnored private var indexedKey = ""

    /// Everything Return and the arrow keys can reach, in the order shown.
    var rows: [(target: SearchTarget, focus: Navigation.LineFocus?)] {
        people.map { (.person($0.id), nil) } + results.notes.map { ($0.target, nil) }
            + results.said.flatMap { group in group.lines.map { (group.target, $0.focus) } }
    }

    func update(_ query: String, model: AppModel) {
        task?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            results = SearchResults()
            people = []
            return
        }
        let words = trimmed.lowercased().split(separator: " ")
        people = model.activeSpeakers
            .filter { speaker in
                guard speaker.number != nil, speaker.name != nil || speaker.isMe else { return false }
                let names = speaker.displayName.lowercased().split(separator: " ")
                return words.allSatisfy { word in names.contains { $0.hasPrefix(word) } }
            }
            .prefix(4).map { $0 }

        // The index is rebuilt only after the library changed.
        let library = model.library
        let learned = (try? Vocabulary.fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let key = "\(model.libraryVersion)|\(model.sharing.copiesVersion)|\(learned?.timeIntervalSince1970 ?? 0)"
        let source = key == indexedKey ? nil : SearchSource(model: model, library: library)
        indexedKey = key
        task = Task { [engine] in
            if let source { await engine.index(source) }
            let found = await engine.search(query)
            guard !Task.isCancelled else { return }
            // The same search run again keeps the arrow keys where they were.
            let isSame = found.query == self.results.query
            self.results = found
            self.selection = isSame ? min(self.selection, max(self.rows.count - 1, 0)) : 0
        }
    }

    func move(_ step: Int) {
        let count = rows.count
        guard count > 0 else { return }
        selection = min(max(selection + step, 0), count - 1)
    }
}

// MARK: - Results

struct SearchView: View {
    let model: AppModel
    let search: SearchModel

    @Environment(Navigation.self) private var navigation

    var body: some View {
        let results = search.results
        let people = search.people
        let selected = search.selection
        ScrollViewReader { proxy in
            Page(centered: true) {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if results.isEmpty && people.isEmpty {
                        Text(results.query.isEmpty ? "Searching…" : "No results")
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                    }
                    if !people.isEmpty {
                        heading("People", first: true)
                        ForEach(Array(people.enumerated()), id: \.element.id) { index, person in
                            ResultRow(selected: selected == index) {
                                open(.person(person.id), nil)
                            } content: {
                                HStack(spacing: 12) {
                                    Avatar(speaker: person, size: 24)
                                        .frame(width: FaceStack.width, alignment: .leading)
                                    Text(person.displayName).font(Theme.headline)
                                    Spacer()
                                }
                                .frame(height: 36)
                            }
                            .id(RowKey.person(person.id))
                        }
                    }
                    if !results.notes.isEmpty {
                        heading("Notes", first: people.isEmpty)
                        ForEach(Array(results.notes.enumerated()), id: \.element.id) { offset, hit in
                            let index = people.count + offset
                            ResultRow(selected: selected == index) {
                                open(hit.target, nil)
                            } content: {
                                NoteHitRow(hit: hit)
                            }
                            .id(RowKey.note(hit.target))
                        }
                    }
                    if !results.said.isEmpty {
                        heading("Said", first: people.isEmpty && results.notes.isEmpty)
                        let starts = saidStarts(results, from: people.count + results.notes.count)
                        ForEach(Array(results.said.enumerated()), id: \.element.id) { offset, group in
                            SaidHeader(group: group) { open(group.target, nil) }
                                .padding(.top, offset == 0 ? 0 : 12)
                                .id(RowKey.said(group.target))
                            ForEach(Array(group.lines.enumerated()), id: \.element.id) { lineOffset, line in
                                let index = starts[offset] + lineOffset
                                ResultRow(selected: selected == index) {
                                    open(group.target, line.focus)
                                } content: {
                                    LineHitRow(line: line)
                                }
                                .id(RowKey.line(line.id))
                            }
                        }
                    }
                }
                .padding(.top, 48)
            }
            .onChange(of: selected) { _, index in
                let keys = rowKeys(results, people)
                if keys.indices.contains(index) { proxy.scrollTo(keys[index]) }
            }
        }
    }

    /// Who each row is. Rows are known by what they show rather than where
    /// they are: as a search narrows, rows trade places, and a row known by
    /// its place kept showing what the row before it there had.
    private enum RowKey: Hashable {
        case person(UUID)
        case note(SearchTarget)
        case said(SearchTarget)
        case line(Int)
    }

    /// The rows the arrow keys move through, in order.
    private func rowKeys(_ results: SearchResults, _ people: [SpeakerProfile]) -> [RowKey] {
        people.map { RowKey.person($0.id) } + results.notes.map { RowKey.note($0.target) }
            + results.said.flatMap { $0.lines.map { RowKey.line($0.id) } }
    }

    /// The row number each note's first line has, after the rows above it.
    private func saidStarts(_ results: SearchResults, from first: Int) -> [Int] {
        var starts: [Int] = []
        var next = first
        for group in results.said {
            starts.append(next)
            next += group.lines.count
        }
        return starts
    }

    private func heading(_ title: String, first: Bool) -> some View {
        Text(title)
            .font(Theme.headline)
            .foregroundStyle(.secondary)
            .padding(.top, first ? 0 : 28)
            .padding(.bottom, 4)
    }

    private func open(_ target: SearchTarget, _ focus: Navigation.LineFocus?) {
        navigation.open(target, focus: focus)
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

/// A result that lights up under the pointer and when the arrow keys are on it.
private struct ResultRow<Content: View>: View {
    let selected: Bool
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            content()
                .padding(.horizontal, 8)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    selected ? Theme.selection : isHovering ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -8)
        .onHover { isHovering = $0 }
    }
}

private struct NoteHitRow: View {
    let hit: SearchResults.NoteHit

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Group {
                if hit.faces.isEmpty {
                    Image(systemName: "text.alignleft")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Theme.fill, in: Circle())
                        .frame(width: FaceStack.width, alignment: .leading)
                } else {
                    FaceStack(faces: hit.faces)
                }
            }
            .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(hit.title)
                    .font(Theme.headline)
                    .lineLimit(1)
                if let snippet = hit.snippet {
                    Text(snippet)
                        .font(Theme.body)
                        .lineSpacing(2)
                        .foregroundStyle(.primary.opacity(0.75))
                        .lineLimit(2)
                } else if !hit.people.isEmpty {
                    Text(hit.people.joined(separator: ", "))
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 16)
            Text(Format.lastTalked(hit.date))
                .font(Theme.body)
                .foregroundStyle(.secondary)
                .padding(.top, 1)
        }
    }
}

private struct SaidHeader: View {
    let group: SearchResults.Said
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text(group.title)
                    .font(Theme.subheadlineBold)
                    .lineLimit(1)
                Text("· \(Format.lastTalked(group.date))" + (group.more > 0 ? " · \(group.more) more" : ""))
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct LineHitRow: View {
    let line: SearchResults.LineHit

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(line.speakerName)
                .font(Theme.subheadlineBold)
                .foregroundStyle(line.color)
                .lineLimit(1)
                .frame(width: FaceStack.width, alignment: .leading)
                .padding(.top, 1)
            Text(line.text)
                .font(Theme.body)
                .lineSpacing(2)
                .lineLimit(3)
            Spacer(minLength: 16)
            Text(Format.time(line.time))
                .font(Theme.body)
                .foregroundStyle(.secondary)
        }
    }
}
