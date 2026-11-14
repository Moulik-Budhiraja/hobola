import SwiftUI

/// Finding words in the transcript beside a note: what's being looked for,
/// where it was found, and which match Return last stopped on.
@MainActor
@Observable
final class TranscriptFind {
    /// One place the words were found.
    struct Match: Hashable {
        let lineId: String
        /// Which of the line's matches this is, counted from 0.
        let occurrence: Int
        /// The row the line is drawn in and its conversation, for scrolling there.
        let rowId: String
        let conversationId: String
    }

    private(set) var isOpen = false
    var query = ""
    private(set) var matches: [Match] = []
    /// The conversations with a match, so the collapsed ones can open.
    private(set) var matchedConversations: Set<String> = []
    private(set) var position = 0
    /// Goes up each time the field should take the keyboard.
    private(set) var focusRequests = 0

    /// The match Return last stopped on, stronger than the rest.
    static let currentColor = Theme.live.opacity(0.45)

    private var needle: String { query.trimmingCharacters(in: .whitespaces) }
    var isActive: Bool { isOpen && !needle.isEmpty }
    var current: Match? { matches.indices.contains(position) ? matches[position] : nil }

    /// "3 of 12".
    var count: String? {
        guard isActive else { return nil }
        return matches.isEmpty ? "No matches" : "\(position + 1) of \(matches.count)"
    }

    func open() {
        isOpen = true
        focusRequests += 1
    }

    func close() {
        isOpen = false
        query = ""
        matches = []
        matchedConversations = []
        position = 0
    }

    /// Moves to the next match, or the one before with -1, going round at the ends.
    func step(_ by: Int) {
        guard !matches.isEmpty else { return }
        position = ((position + by) % matches.count + matches.count) % matches.count
    }

    /// Finds the words again, as they're typed and when lines change. The
    /// current match stays the current one while it's still a match.
    func search(_ conversations: [Library.Conversation]) {
        let previous = current
        var found: [Match] = []
        if isActive {
            for conversation in conversations {
                for row in ConversationRows.groups(conversation) {
                    for line in row {
                        for occurrence in Self.ranges(of: needle, in: line.text).indices {
                            found.append(
                                Match(lineId: line.id, occurrence: occurrence, rowId: row[0].id, conversationId: conversation.id))
                        }
                    }
                }
            }
        }
        matches = found
        matchedConversations = Set(found.map(\.conversationId))
        position = previous.flatMap { found.firstIndex(of: $0) } ?? 0
    }

    /// A line's text with every match marked.
    func marked(_ line: Library.Line) -> AttributedString {
        var text = AttributedString(line.text)
        for (occurrence, range) in Self.ranges(of: needle, in: line.text).enumerated() {
            guard let lower = AttributedString.Index(range.lowerBound, within: text),
                let upper = AttributedString.Index(range.upperBound, within: text)
            else { continue }
            let isCurrent = current?.lineId == line.id && current?.occurrence == occurrence
            text[lower..<upper].backgroundColor = isCurrent ? Self.currentColor : Theme.highlight
        }
        return text
    }

    /// Where `needle` is in `text`, whatever its case or accents.
    nonisolated static func ranges(of needle: String, in text: String) -> [Range<String.Index>] {
        guard !needle.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var from = text.startIndex
        while from < text.endIndex,
            let range = text.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: from..<text.endIndex)
        {
            ranges.append(range)
            from = range.isEmpty ? text.index(after: range.lowerBound) : range.upperBound
        }
        return ranges
    }

    /// The scroll position of one line, apart from its row's.
    nonisolated static func anchor(_ lineId: String) -> String { "line-\(lineId)" }
}

/// The find field in the transcript's header. Return and ⇧Return step
/// through the matches, and Escape closes it.
struct TranscriptFindField: View {
    let find: TranscriptFind

    @FocusState private var isFocused: Bool

    var body: some View {
        @Bindable var find = find
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            TextField("Find", text: $find.query)
                .textFieldStyle(.plain)
                .font(Theme.body)
                .focused($isFocused)
                .onKeyPress(.return, phases: .down) { press in
                    find.step(press.modifiers.contains(.shift) ? -1 : 1)
                    return .handled
                }
                .onSubmit { find.step(1) }
                .onExitCommand { find.close() }
            if let count = find.count {
                Text(count)
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
                    .fixedSize()
            }
            Button {
                find.close()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Done")
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 7))
        // After the field is in the header.
        .onAppear { DispatchQueue.main.async { isFocused = true } }
        .onChange(of: find.focusRequests) { isFocused = true }
    }
}

/// A transcript line being corrected in place. Return saves, Escape puts it
/// back, and clicking away keeps what was typed.
struct LineEditor: View {
    let text: String
    let save: (String) -> Void
    let done: () -> Void

    @State private var draft = ""
    @State private var isDone = false
    @FocusState private var isFocused: Bool

    var body: some View {
        TextField("", text: $draft, axis: .vertical)
            .textFieldStyle(.plain)
            .font(Theme.body)
            .lineSpacing(3)
            .focused($isFocused)
            .onKeyPress(.return) {
                finish(saving: true)
                return .handled
            }
            .onSubmit { finish(saving: true) }
            .onExitCommand { finish(saving: false) }
            .padding(.horizontal, 4)
            .background(Theme.fill, in: RoundedRectangle(cornerRadius: 4))
            .padding(.horizontal, -4)
            .onAppear {
                draft = text
                // After the menu that started it has closed.
                DispatchQueue.main.async { isFocused = true }
            }
            .onChange(of: isFocused) { _, focused in if !focused { finish(saving: true) } }
            .onClickAway { finish(saving: true) }
    }

    private func finish(saving: Bool) {
        guard !isDone else { return }
        isDone = true
        if saving { save(draft) }
        done()
    }
}
