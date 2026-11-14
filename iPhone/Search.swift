import SwiftUI

/// What the server's `notes.search` found: notes, best first, and lines
/// people said, grouped by the note they're in.
struct SearchResults: Decodable {
    /// A note's row as lists show it, with text from the note around the match.
    struct NoteHit: Decodable {
        let note: SharedNoteSummary
        let snippet: String?

        private enum CodingKeys: String, CodingKey { case snippet }

        init(from decoder: Decoder) throws {
            note = try SharedNoteSummary(from: decoder)
            snippet = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(String.self, forKey: .snippet)
        }
    }

    struct Line: Decodable, Hashable {
        let speaker: String?
        let start: Date
        let text: String
    }

    struct Said: Decodable {
        let note: SharedNoteSummary
        let lines: [Line]
        /// How many more lines matched than are shown.
        let more: Int

        var saidId: String { "said:\(note.id)" }

        private enum CodingKeys: String, CodingKey { case note, lines, more }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            note = try container.decode(SharedNoteSummary.self, forKey: .note)
            lines = try container.decodeIfPresent([Line].self, forKey: .lines) ?? []
            more = try container.decodeIfPresent(Int.self, forKey: .more) ?? 0
        }
    }

    var notes: [NoteHit] = []
    var said: [Said] = []

    var isEmpty: Bool { notes.isEmpty && said.isEmpty }

    private enum CodingKeys: String, CodingKey { case notes, said }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        notes = try container.decodeIfPresent([NoteHit].self, forKey: .notes) ?? []
        said = try container.decodeIfPresent([Said].self, forKey: .said) ?? []
    }
}

/// Marks the words searched for in a title, a snippet or a line. The server
/// sends plain text, so the words are found again here.
enum Highlight {
    /// The words of what was typed, ready to compare.
    static func words(_ query: String) -> [String] {
        let words = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { fold(String($0)) }
        // A lone letter marks half the text, unless it's all that was typed.
        let long = words.filter { $0.count > 1 }
        return long.isEmpty ? words : long
    }

    static func mark(_ text: String, _ words: [String]) -> AttributedString {
        var result = AttributedString(text)
        guard !words.isEmpty else { return result }
        var found = false
        var index = text.startIndex
        while index < text.endIndex {
            guard isWord(text[index]) else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, isWord(text[end]) { end = text.index(after: end) }
            let word = fold(String(text[index..<end]))
            if words.contains(where: { matches(word, $0) }) {
                paint(index..<end, of: text, in: &result)
                found = true
            }
            index = end
        }
        // Writing without spaces between words has nothing to split on.
        if !found {
            for word in words {
                var rest = text.startIndex..<text.endIndex
                while let range = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive], range: rest) {
                    paint(range, of: text, in: &result)
                    rest = range.upperBound..<text.endIndex
                }
            }
        }
        return result
    }

    private static func paint(_ range: Range<String.Index>, of text: String, in result: inout AttributedString) {
        guard let lower = AttributedString.Index(range.lowerBound, within: result),
            let upper = AttributedString.Index(range.upperBound, within: result)
        else { return }
        result[lower..<upper].backgroundColor = Theme.highlight
    }

    private static func isWord(_ character: Character) -> Bool {
        character.isLetter || character.isNumber
    }

    private static func fold(_ word: String) -> String {
        word.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }

    /// Whether a word in the text is the one searched for: it starts with
    /// what was typed, or the two differ only in their ending, as "meeting"
    /// and "meetings" do, which the server counts as the same word.
    private static func matches(_ word: String, _ typed: String) -> Bool {
        if word.hasPrefix(typed) { return true }
        let shared = word.commonPrefix(with: typed).count
        return shared >= max(4, max(word.count, typed.count) - 3)
    }
}

/// Search over every note the viewer can see and what was said in them,
/// with results as you type.
struct SearchView: View {
    @Environment(Library.self) private var library
    @State private var query: String
    @State private var isSearching = true
    @State private var results: SearchResults?
    /// The words the results on screen were found with.
    @State private var words: [String] = []
    @State private var failed = false
    @State private var retries = 0

    private struct Request: Hashable {
        let text: String
        let retries: Int
    }

    init(query: String = "") {
        _query = State(initialValue: query)
    }

    var body: some View {
        let typed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                content(typed)
            }
            .padding(.horizontal, 20)
            // Room for the record button.
            .padding(.bottom, 120)
        }
        .background(Theme.background)
        .scrollDismissesKeyboard(.immediately)
        // The field says what the page is, so the bar keeps the title only for the back button.
        .navigationTitle("Search")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
        }
        .searchable(text: $query, isPresented: $isSearching, placement: .navigationBarDrawer(displayMode: .always))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        // Typing again cancels the search before, and its request.
        .task(id: Request(text: typed, retries: retries)) {
            guard !typed.isEmpty else {
                results = nil
                failed = false
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            let found = await library.search(typed)
            guard !Task.isCancelled else { return }
            results = found
            failed = found == nil
            words = Highlight.words(typed)
        }
    }

    @ViewBuilder
    private func content(_ typed: String) -> some View {
        if typed.isEmpty {
            EmptyView()
        } else if failed {
            LoadFailed { retries += 1 }
                .padding(.top, 40)
        } else if let results {
            if results.isEmpty {
                Text("No results")
                    .foregroundStyle(.secondary)
                    .padding(.top, 24)
            }
            if !results.notes.isEmpty {
                FeedHeader("Notes")
                ForEach(results.notes, id: \.note.id) { hit in
                    NoteRow(note: hit.note, snippet: hit.snippet, words: words, showsDay: true)
                }
            }
            if !results.said.isEmpty {
                FeedHeader("Said")
                // Their own IDs: a note found in both sections would otherwise
                // be the same row twice to the lazy stack, which then shows
                // the note's row in place of what was said.
                ForEach(results.said, id: \.saidId) { group in
                    SaidGroup(group: group, words: words)
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        }
    }
}

/// A note's title, then the lines in it that matched. The title opens the
/// note, and a line opens its transcript at that line.
private struct SaidGroup: View {
    let group: SearchResults.Said
    let words: [String]

    @Environment(Library.self) private var library

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavigationLink(value: Route.note(group.note.id)) {
                HStack(spacing: 6) {
                    Text(group.note.title)
                        .font(Theme.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Text(meta)
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            ForEach(Array(group.lines.enumerated()), id: \.offset) { _, line in
                NavigationLink(value: Route.said(noteId: group.note.id, at: line.start)) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(name(line))
                                .font(Theme.footnoteBold)
                                .foregroundStyle(color(line))
                            Text(Format.time(line.start))
                                .font(Theme.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Text(Highlight.mark(line.text, words))
                            .font(Theme.body)
                            .lineLimit(3)
                            .multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .padding(.bottom, 12)
    }

    /// "· Thu 8 Oct · 2 more".
    private var meta: String {
        let day = "· \(Format.lastTalked(group.note.startedAt))"
        return group.more > 0 ? "\(day) · \(group.more) more" : day
    }

    /// The server sends the name. If it sent a handle, the note says whose it is once it's been opened.
    private func name(_ line: SearchResults.Line) -> String {
        guard let speaker = line.speaker, !speaker.isEmpty else { return "Unknown" }
        return library.notes[group.note.id]?.person(speaker)?.name ?? speaker
    }

    /// The speaker's hue, when they're one of the note's faces.
    private func color(_ line: SearchResults.Line) -> Color {
        let name = name(line)
        let first = name.split(separator: " ").first.map(String.init)
        let face = group.note.faces?.first { $0.name == name || $0.name.split(separator: " ").first.map(String.init) == first }
        guard let slot = face?.slot else { return .secondary }
        return Theme.color(slot: slot)
    }
}
