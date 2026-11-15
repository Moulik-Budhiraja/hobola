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
// Notes named for the words come first, then notes about them, then ones that
// only mention them. Within those, and among lines, a match counts for less
// the longer ago it was: bm25 alone put a passing mention in a short note
// from a month ago above one from yesterday.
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
        /// Tokens for everyone in it, for narrowing a search to a person: see `token(_:)`.
        var who: Set<String> = []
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
        /// A token for who said it, or "" when nobody is known.
        var by = ""
    }

    var notes: [Note] = []
    var lines: [Line] = []
    /// `S2` to the person's name now.
    var names: [String: String] = [:]
    var titles: [Int: String] = [:]
    var vocabulary: [VocabularyTerm] = []

    init() {}

    /// A word the index holds for one of this Mac's people, so a search can
    /// be narrowed to notes they were in or lines they said.
    ///
    /// Tokens end in a digit: the index's stemmer only takes letters off
    /// the end of a word, so it leaves them as they are. Without it, Alex
    /// Cooke's token would lose its "e" and be Alex Cook's.
    static func token(_ id: UUID) -> String {
        "p" + id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") + "0"
    }

    /// The same for someone in a note from the workspace, who is known only
    /// by name. The name's words, spaces kept, as hex: Ann Alee and Anna Lee
    /// stay two people, and nothing in a name can make it another's token.
    static func token(name: String) -> String {
        let folded = PaletteMatch.words(name).joined(separator: " ")
        return "n" + folded.utf8.map { String(format: "%02x", $0) }.joined() + "0"
    }

    /// What the index is built from, copied on the main thread. Only
    /// people's faces need the main thread, for their contact pictures, so
    /// they're made here once per person; every note and line is gone
    /// through off the main thread, in `init(_:)`, since with weeks of
    /// speech that held up typing the first letter of a search.
    /// Contact pictures are only read once made, so it's safe to hand over.
    struct Snapshot: @unchecked Sendable {
        let library: Library
        let speakers: [UUID: SpeakerProfile]
        let faces: [UUID: FaceStack.Face]
        let titles: [Int: String]
        let mine: Set<String>
        let copies: [SharedNote]
    }

    @MainActor
    static func snapshot(model: AppModel, library: Library) -> Snapshot {
        var faces: [UUID: FaceStack.Face] = [:]
        for speaker in model.speakers.values {
            guard let current = model.speaker(for: speaker.id), faces[current.id] == nil else { continue }
            faces[current.id] = FaceStack.Face(current)
        }
        var titles: [Int: String] = [:]
        for topic in model.topics { titles[topic.id] = model.notes[topic.id]?.title ?? topic.title }
        return Snapshot(
            library: library, speakers: model.speakers, faces: faces, titles: titles,
            mine: Set(model.sharing.published.values.map(\.id)), copies: Array(model.sharing.copies.values))
    }

    init(_ snapshot: Snapshot) {
        vocabulary = Vocabulary.load()
        for speaker in snapshot.speakers.values {
            guard let number = speaker.number, let current = AppModel.speaker(for: speaker.id, in: snapshot.speakers)
            else { continue }
            names["S\(number)"] = current.displayName
        }
        titles = snapshot.titles

        // Speech not sorted into a note yet is searched too, as its own entry.
        for thread in snapshot.library.threads {
            let people = thread.people.compactMap { $0 }
            let threadNames = AppModel.names(for: thread, speakers: snapshot.speakers)
            let who = Set(thread.talk.compactMap { $0.speaker.map { Self.token($0.id) } })
            notes.append(
                Note(
                    target: .note(thread.id), title: thread.title,
                    body: thread.parts.compactMap { $0.note?.body }.joined(separator: "\n"),
                    description: thread.parts.map(\.topic.description).joined(separator: " "),
                    people: people.map(\.displayName), names: people.map(threadNames.name),
                    faces: people.map { snapshot.faces[$0.id] ?? FaceStack.Face(color: Theme.color(for: $0), initial: $0.initial) },
                    date: thread.lastStarted, who: who))
            let index = notes.count - 1
            for conversation in thread.conversations {
                for line in conversation.lines {
                    lines.append(
                        Line(
                            note: index, text: line.text, speakerName: threadNames.shortName(line.speaker),
                            speaker: line.speaker, color: Theme.nameColor(for: line.speaker), time: line.start,
                            focus: Navigation.LineFocus(segmentId: line.segmentId, turnIndex: line.turnIndex),
                            by: line.speaker.map { Self.token($0.id) } ?? ""))
                }
            }
        }

        // Notes from the workspace, without this Mac's own, which are above.
        for note in snapshot.copies where !snapshot.mine.contains(note.id) {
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
                    date: note.startedAt, who: Set(people.map { Self.token(name: $0.fullName ?? $0.name) })))
            let index = notes.count - 1
            for conversation in note.transcript {
                for line in conversation.lines {
                    let person = note.person(line.speaker)
                    lines.append(
                        Line(
                            note: index, text: line.text, speakerName: person?.name ?? "Unknown",
                            speaker: nil, color: .secondary, time: line.start, focus: nil,
                            by: person.map { Self.token(name: $0.fullName ?? $0.name) } ?? ""))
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
    /// Every word the search matched, folded, for marking them in the preview.
    var found: Set<String> = []

    var isEmpty: Bool { notes.isEmpty && said.isEmpty }
}

/// People a search is narrowed to, as the index's tokens for them. Each
/// person is a list of tokens, any of which is them.
struct SearchFilter: Equatable, Sendable {
    /// People every note found has to have been in.
    var with: [[String]] = []
    /// People whose lines are the only ones found.
    var said: [[String]] = []

    var isEmpty: Bool { with.isEmpty && said.isEmpty }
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
        // `who` and `speaker` hold the tokens `SearchFilter` asks for, and count nothing towards ranking.
        notes = try? SearchIndex(columns: [("title", 8), ("people", 3), ("description", 2), ("body", 1), ("who", 0)])
        lines = try? SearchIndex(columns: [("text", 1), ("speaker", 0), ("who", 0)])
        let who = source.notes.map { $0.who.sorted().joined(separator: " ") }
        for (index, note) in source.notes.enumerated() {
            try? notes?.insert(
                id: Int64(index),
                [note.title, note.people.joined(separator: " "), note.description, Self.plain(note.body, source), who[index]])
        }
        for (index, line) in source.lines.enumerated() {
            try? lines?.insert(id: Self.lineRow(index, line.time), [line.text, line.by, who[line.note]])
        }
    }

    func search(_ query: String, filter: SearchFilter = SearchFilter(), now: Date = Date()) -> SearchResults {
        var results = SearchResults(query: query)
        guard let source, let notes, let lines else { return results }
        let terms = terms(query)
        guard !terms.isEmpty else { return filter.said.isEmpty ? results : said(filter, source) }
        // Typed words match only text, never the people tokens, which a
        // word being typed ("p", "n") would otherwise match by prefix.
        let text = terms.map { "{title people description body} : \($0)" }
        // Each person in a chip is one more term every row has to match.
        let with = filter.with.map { Self.any(of: $0, in: "who") }
        let said = filter.said.isEmpty ? [] : [Self.any(of: filter.said.flatMap { $0 }, in: "speaker")]
        let all = (text + with).joined(separator: " AND ")
        let any = (["(\(text.joined(separator: " OR ")))"] + with).joined(separator: " AND ")

        // Notes with every word, or with some of them when none has them all.
        // "… said" finds only what was said.
        var noteQuery = all
        var found = filter.said.isEmpty ? Self.relevance(notes, all) : []
        var count = 12
        if found.isEmpty, terms.count > 1, filter.said.isEmpty {
            noteQuery = any
            found = Self.relevance(notes, any)
            count = 8
        }
        let shown = Self.ranked(found, terms: terms, with: with, in: notes, now: now) { source.notes[Int($0)].date }
            .prefix(count)
        let marked = "'\(Self.start)', '\(Self.end)'"
        let noteExpressions = [
            "highlight(entries, 0, \(marked))",
            "snippet(entries, 3, \(marked), '…', 18)",
            "highlight(entries, 1, \(marked))",
            "highlight(entries, 3, \(marked))",
        ]
        let noteRows = Self.rows(notes, noteQuery, noteExpressions, among: Array(shown))
        results.notes = shown.compactMap { id in
            guard let values = noteRows[id] else { return nil }
            let note = source.notes[Int(id)]
            let snippet = values[1].contains(Self.start) ? Self.attributed(Self.flat(values[1])) : nil
            for value in [values[0], values[2], values[3]] { results.found.formUnion(Self.found(in: value)) }
            return SearchResults.NoteHit(
                target: note.target, title: Self.attributed(values[0]), snippet: snippet, people: note.names,
                faces: note.faces, date: note.date)
        }

        // What was said: the lines that match best and were said most
        // recently, grouped by note in the order their best lines came.
        // `freshness` is worked out in the query, from the time in each row's
        // ID, so only the lines kept are marked.
        let when = "(\(Self.lastSecond) - (rowid >> \(Self.indexBits)))"
        let fresh = "\(lines.bm25) / (1 + max(\(Int64(now.timeIntervalSince1970)) - \(when), 0) / \(Self.fortnight))"
        let lineRows =
            (try? lines.rows(
                matching: (terms.map { "text : \($0)" } + with + said).joined(separator: " AND "),
                expressions: ["highlight(entries, 0, \(marked))"], limit: 200, order: fresh))
            ?? []
        var spoken = lineRows.map { (index: Self.lineIndex($0.id), marked: $0.values[0]) }
        // With someone in a chip, their own lines come first.
        let theirs = Set(filter.with.flatMap { $0 })
        if !theirs.isEmpty {
            spoken = spoken.filter { theirs.contains(source.lines[$0.index].by) }
                + spoken.filter { !theirs.contains(source.lines[$0.index].by) }
        }
        let marks = Dictionary(spoken.map { ($0.index, $0.marked) }, uniquingKeysWith: { first, _ in first })
        results.said = Self.grouped(spoken.map(\.index), source, perNote: 3).map { group in
            let hits = group.lines.map { id in
                let line = source.lines[id]
                let value = marks[id] ?? line.text
                results.found.formUnion(Self.found(in: value))
                return SearchResults.LineHit(
                    id: id, speakerName: line.speakerName, speaker: line.speaker, color: line.color,
                    text: Self.attributed(Self.windowed(value)), full: Self.attributed(value), time: line.time,
                    focus: line.focus)
            }
            return Self.said(group, hits, source)
        }
        return results
    }

    /// Every row matching `query` with how well it matches, best first.
    private static func relevance(_ index: SearchIndex, _ query: String, limit: Int = 500) -> [(id: Int64, score: Double)] {
        ((try? index.rows(matching: query, expressions: [index.bm25], limit: limit)) ?? [])
            .map { ($0.id, -(Double($0.values[0]) ?? 0)) }
    }

    /// The rows `ids` with `expressions` worked out for each, by ID.
    private static func rows(
        _ index: SearchIndex, _ query: String, _ expressions: [String], among ids: [Int64]
    ) -> [Int64: [String]] {
        guard !ids.isEmpty else { return [:] }
        let rows = (try? index.rows(matching: query, expressions: expressions, limit: ids.count, among: ids)) ?? []
        return Dictionary(rows.map { ($0.id, $0.values) }, uniquingKeysWith: { first, _ in first })
    }

    /// The notes to show, best first. A note named for every word comes
    /// before one about them (in its people or summary), and that before
    /// one that only mentions them. Within each, how well it matches is
    /// weighed against how long ago it was.
    private static func ranked(
        _ found: [(id: Int64, score: Double)], terms: [String], with: [String], in index: SearchIndex, now: Date,
        date: (Int64) -> Date
    ) -> [Int64] {
        guard !found.isEmpty else { return [] }
        func ids(_ columns: String) -> Set<Int64> {
            let query = (terms.map { "\(columns) : \($0)" } + with).joined(separator: " AND ")
            return (try? index.ids(matching: query)) ?? []
        }
        let named = ids("title")
        let about = ids("{title people description}")
        let tiers = found.map { hit in
            (id: hit.id, tier: named.contains(hit.id) ? 0 : about.contains(hit.id) ? 1 : 2,
             score: hit.score * freshness(date(hit.id), now: now))
        }
        return tiers.sorted { ($0.tier, -$0.score) < ($1.tier, -$1.score) }.map(\.id)
    }

    /// How much a match from `date` counts: all of it today, half two weeks
    /// on, a quarter six weeks on.
    static func freshness(_ date: Date, now: Date) -> Double {
        1 / (1 + max(now.timeIntervalSince(date), 0) / fortnight)
    }

    private static let fortnight: TimeInterval = 14 * 86_400

    /// A line's row ID: the seconds from when it was said to `lastSecond`,
    /// above its index in the source's lines. A query weighs how long ago a
    /// line was from its ID, which costs nothing, where reading a column for
    /// every match doubled the time a search took. And FTS5 goes through
    /// matches by ID, so it meets the newest first: once it has the best 200,
    /// an older line gets in only by matching much better, so few are marked
    /// for nothing.
    static func lineRow(_ index: Int, _ time: Date) -> Int64 {
        precondition(index < 1 << indexBits, "More lines than a row ID has room for")
        let second = min(max(Int64(time.timeIntervalSince1970), 0), lastSecond)
        return (lastSecond - second) << indexBits | Int64(index)
    }

    static func lineIndex(_ row: Int64) -> Int { Int(row & (1 << indexBits - 1)) }

    private static let indexBits = 24
    /// The year 2242: room for every second before it under the index's bits.
    private static let lastSecond: Int64 = 1 << 33

    /// With no words typed and someone in an "said" chip: the longer things
    /// they said, newest first, grouped by note.
    private func said(_ filter: SearchFilter, _ source: SearchSource) -> SearchResults {
        var results = SearchResults()
        let speakers = Set(filter.said.flatMap { $0 })
        let with = filter.with.map(Set.init)
        let found = source.lines.indices
            .filter { index in
                let line = source.lines[index]
                return speakers.contains(line.by) && line.text.count >= 40
                    && with.allSatisfy { !$0.isDisjoint(with: source.notes[line.note].who) }
            }
            .sorted { source.lines[$0].time > source.lines[$1].time }
            .prefix(80)
        results.said = Self.grouped(Array(found), source, perNote: 3).map { group in
            let hits = group.lines.map { index in
                let line = source.lines[index]
                return SearchResults.LineHit(
                    id: index, speakerName: line.speakerName, speaker: line.speaker, color: line.color,
                    text: AttributedString(line.text), full: AttributedString(line.text), time: line.time,
                    focus: line.focus)
            }
            return Self.said(group, hits, source)
        }
        return results
    }

    /// Lines under their notes: the first 20 notes in the order their first
    /// line came, each with its first `perNote` lines and how many more there were.
    private static func grouped(
        _ lines: [Int], _ source: SearchSource, perNote: Int
    ) -> [(note: Int, lines: [Int], more: Int)] {
        var order: [Int] = []
        var grouped: [Int: [Int]] = [:]
        for line in lines {
            let note = source.lines[line].note
            if grouped[note] == nil { order.append(note) }
            grouped[note, default: []].append(line)
        }
        return order.prefix(20).map { note in
            let lines = grouped[note] ?? []
            return (note, Array(lines.prefix(perNote)), max(lines.count - perNote, 0))
        }
    }

    private static func said(
        _ group: (note: Int, lines: [Int], more: Int), _ hits: [SearchResults.LineHit], _ source: SearchSource
    ) -> SearchResults.Said {
        let note = source.notes[group.note]
        return SearchResults.Said(target: note.target, title: note.title, date: note.date, lines: hits, more: group.more)
    }

    /// An FTS5 term matching any of `tokens` in one column.
    private static func any(of tokens: [String], in column: String) -> String {
        "(" + tokens.map { "\(column) : \"\($0.replacingOccurrences(of: "\"", with: ""))\"" }.joined(separator: " OR ") + ")"
    }

    /// The words FTS5 marked in a highlighted value.
    private static func found(in marked: String) -> Set<String> {
        guard marked.contains(start) else { return [] }
        var words = Set<String>()
        for part in marked.components(separatedBy: start).dropFirst() {
            guard let match = part.components(separatedBy: end).first else { continue }
            words.formUnion(PaletteMatch.words(match))
        }
        return words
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
    /// Builds the newest index. Every search waits for it, so none runs on
    /// an index that's still being built, and builds go in the order they
    /// were asked for, skipping any a newer one replaced before it began.
    private var task: Task<Void, Never>?
    private var indexRequests = 0
    /// The library, the workspace's notes and the learned words the newest index is built from.
    private var indexedKey = ""

    private func key(_ model: AppModel) -> String {
        _ = model.library
        let learned = (try? Vocabulary.fileURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        return "\(model.libraryVersion)|\(model.sharing.copiesVersion)|\(learned?.timeIntervalSince1970 ?? 0)"
    }

    /// Builds the index when what it holds has changed. Only the snapshot is
    /// taken on the main thread; going through every line happens off it.
    func prepare(_ model: AppModel) {
        let key = key(model)
        guard key != indexedKey else { return }
        indexedKey = key
        let started = DispatchTime.now().uptimeNanoseconds
        let snapshot = SearchSource.snapshot(model: model, library: model.library)
        HangWatch.markIfSlow("search source", since: started)
        indexRequests += 1
        let request = indexRequests
        let earlier = task
        task = Task { [weak self, engine] in
            await earlier?.value
            guard self?.indexRequests == request else { return }
            let source = await Task.detached(priority: .userInitiated) { SearchSource(snapshot) }.value
            // Set on the main thread just before the engine has it, as before.
            self?.source = source
            await engine.index(source)
        }
    }

    /// Searches for `query` and hands the answer back on the main thread.
    func search(
        _ query: String, filter: SearchFilter = SearchFilter(), model: AppModel, done: @escaping (SearchResults) -> Void
    ) {
        prepare(model)
        let indexing = task
        Task { [engine] in
            await indexing?.value
            let started = Date()
            let found = await engine.search(query, filter: filter)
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

extension SearchMarks {
    /// `text` with the marked words on the search highlight.
    func mark(_ text: String) -> AttributedString {
        var result = AttributedString(text)
        for range in ranges(in: text) {
            guard let lower = AttributedString.Index(range.lowerBound, within: result),
                let upper = AttributedString.Index(range.upperBound, within: result)
            else { continue }
            result[lower..<upper].backgroundColor = Theme.highlight
        }
        return result
    }
}
