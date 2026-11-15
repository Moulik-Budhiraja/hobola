import Foundation

// The parts of ⌘K that decide what is listed, in what order, and what Return
// does. None of it knows about the app's data, so it can be tested on its own.

/// How a name is matched against what was typed, for the tier that answers
/// in the same event as the keystroke.
enum PaletteMatch {
    /// A name ready for matching.
    struct Name {
        let words: [String]
        let folded: String
        let initials: String

        init(_ name: String) {
            words = PaletteMatch.words(name)
            folded = words.joined(separator: " ")
            initials = String(words.compactMap(\.first))
        }
    }

    static let exact = 4
    static let namePrefix = 3
    static let wordPrefix = 2
    static let initials = 1

    static func words(_ text: String) -> [String] {
        fold(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// Lower case, without accents.
    static func fold<S: StringProtocol>(_ text: S) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).lowercased()
    }

    /// How well the typed words fit a name: the whole name, its start, the
    /// start of its words, or its initials ("jz"). Nil when they don't fit.
    static func score(_ typed: [String], in name: Name) -> Int? {
        guard !typed.isEmpty else { return nil }
        let joined = typed.joined(separator: " ")
        if joined == name.folded { return exact }
        if name.folded.hasPrefix(joined) { return namePrefix }
        if typed.allSatisfy({ word in name.words.contains { $0.hasPrefix(word) } }) { return wordPrefix }
        if typed.count == 1, typed[0].count >= 2, name.words.count >= 2, name.initials.hasPrefix(typed[0]) { return initials }
        return nil
    }
}

/// A person the search is narrowed to, shown as a chip in the field.
struct PaletteChip: Equatable, Identifiable {
    enum Kind: Equatable {
        /// Notes they were in, and their own lines first among what was said.
        case with
        /// Only what they said.
        case said
    }

    var person: UUID
    /// The name the person has now.
    var name: String
    var isMe: Bool
    var kind: Kind
    /// Whether they have a name someone gave them. Speaker numbers are
    /// each Mac's own, so only a real name can find them in notes from
    /// other Macs, which know people by name alone.
    var isNamed = true

    var id: UUID { person }

    /// "with Archie", "Archie said", "I said".
    var title: String {
        let short = isMe ? "me" : !isNamed ? name : String(name.split(separator: " ").first ?? Substring(name))
        switch kind {
        case .with: return "with \(short)"
        case .said: return isMe ? "I said" : "\(short) said"
        }
    }
}

/// Picking a person for a chip while typing, as "@arc", "with:arc" or "from:arc".
enum PaletteCompletion {
    static let triggers: [(String, PaletteChip.Kind)] = [("@", .with), ("with:", .with), ("from:", .said)]

    /// The last trigger that starts a word, with the text before it and the
    /// part of a name typed after it. Nil when nothing is being picked.
    static func parse(_ text: String) -> (before: String, kind: PaletteChip.Kind, name: String)? {
        let lower = text.lowercased()
        var best: (start: String.Index, length: Int, kind: PaletteChip.Kind)?
        for (trigger, kind) in triggers {
            var search = lower.startIndex
            while let range = lower.range(of: trigger, range: search..<lower.endIndex) {
                let startsWord = range.lowerBound == lower.startIndex || lower[lower.index(before: range.lowerBound)] == " "
                if startsWord, best.map({ range.lowerBound > $0.start }) ?? true {
                    best = (range.lowerBound, trigger.count, kind)
                }
                search = range.upperBound
            }
        }
        guard let best else { return nil }
        // The same position in the original text: lowercasing keeps the length of these.
        let offset = lower.distance(from: lower.startIndex, to: best.start)
        let start = text.index(text.startIndex, offsetBy: offset)
        let before = String(text[..<start]).trimmingCharacters(in: .whitespaces)
        let name = String(text[start...].dropFirst(best.length)).trimmingCharacters(in: .whitespaces)
        return (before, best.kind, name)
    }

    /// The filters to offer for the field: "with:" and "from:" while the
    /// word being typed starts one of them, and "… said" while the field
    /// starts "said" straight after a "with" chip. Two letters at least, so
    /// a word being searched for rarely brings them up.
    static func filters(_ text: String, canSay: Bool) -> [PaletteFilter] {
        let words = text.lowercased().split(separator: " ")
        guard let last = words.last, last.count >= 2 else { return [] }
        var filters: [PaletteFilter] = []
        if canSay, words.count == 1, "said".hasPrefix(last) { filters.append(.said) }
        if "with".hasPrefix(last) { filters.append(.with) }
        if "from".hasPrefix(last) { filters.append(.from) }
        return filters
    }

    /// The field once "with:" or "from:" is chosen: the word being typed
    /// becomes it, so the people to pick from come up.
    static func choose(_ filter: PaletteFilter, in text: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        if !words.isEmpty { words.removeLast() }
        return (words + [filter == .from ? "from:" : "with:"]).joined(separator: " ")
    }

    /// The text with the words that found a person taken off its end, for
    /// when Tab makes that person a chip: "pricing arc" leaves "pricing".
    static func dropName(_ text: String, matching name: String) -> String {
        var words = text.split(separator: " ").map(String.init)
        let target = PaletteMatch.Name(name)
        while let last = words.last, PaletteMatch.score(PaletteMatch.words(last), in: target) != nil { words.removeLast() }
        return words.joined(separator: " ")
    }
}

/// A way to narrow ⌘K to a person, offered as a row while its word is typed.
enum PaletteFilter: Equatable {
    /// Picks someone for "with": notes they were in.
    case with
    /// Picks someone for "… said": only their lines.
    case from
    /// Makes the last chip "… said".
    case said
}

/// The words a search found, marked wherever a result is shown.
struct SearchMarks: Equatable {
    /// Typed words, each matching the start of a word.
    var prefixes: [String] = []
    /// Whole words: what the full-text search matched, which stemming and
    /// learned spellings make differ from what was typed.
    var words: Set<String> = []
    /// The names of the people in chips, marked whole too.
    var names: Set<String> = []

    var isEmpty: Bool { prefixes.isEmpty && words.isEmpty && names.isEmpty }

    /// Only what the text search matched, without the names: what decides
    /// which part of a note a preview shows. A name near a note's start
    /// would otherwise keep a match further down out of sight.
    var found: SearchMarks { SearchMarks(prefixes: prefixes, words: words) }

    /// How much of a word to mark: all of it, the typed start of it, or none.
    private func length(_ word: Substring) -> Int {
        let folded = PaletteMatch.fold(word)
        if words.contains(folded) || names.contains(folded) { return word.count }
        let typed = prefixes.filter { folded.hasPrefix($0) }.map(\.count).max() ?? 0
        return min(typed, word.count)
    }

    /// Where the marked words are in `text`.
    func ranges(in text: String, first: Bool = false) -> [Range<String.Index>] {
        guard !isEmpty else { return [] }
        var found: [Range<String.Index>] = []
        var index = text.startIndex
        while index < text.endIndex {
            guard text[index].isLetter || text[index].isNumber else {
                index = text.index(after: index)
                continue
            }
            var end = index
            while end < text.endIndex, text[end].isLetter || text[end].isNumber { end = text.index(after: end) }
            let marked = length(text[index..<end])
            if marked > 0 {
                found.append(index..<text.index(index, offsetBy: marked))
                if first { break }
            }
            index = end
        }
        return found
    }

    func contains(_ text: String) -> Bool { !ranges(in: text, first: true).isEmpty }
}

/// What ⌘Z means while a field has the keyboard: the field's own typing, or
/// the last change to a voice.
enum PanelUndo {
    /// A field keeps its own undo. The panel's field gives ⌘Z to the change
    /// while it is empty, and while the change is newer than anything typed,
    /// which is as long as its undo line shows.
    static func undoesChange(fieldCanUndo: Bool, fieldIsEmpty: Bool, isPanelOpen: Bool, hasChange: Bool, changeIsNewest: Bool) -> Bool {
        guard fieldCanUndo else { return true }
        return isPanelOpen && hasChange && (fieldIsEmpty || changeIsNewest)
    }
}

/// Cuts a line so its match shows in a one-line row.
enum Snippet {
    /// Characters of a said line that fit before the row's time.
    static let width = 26
    /// Characters kept before the match once the line is cut.
    static let lead = 10

    /// How many characters to drop from the front of `text` so the match
    /// starting at `matchStart` and ending at `matchEnd` fits in `width`
    /// characters after a leading "…". Zero when it fits as it is. The cut
    /// lands on the start of a word.
    static func cut(_ text: String, matchStart: Int, matchEnd: Int, width: Int = width, lead: Int = lead) -> Int {
        guard matchEnd > width else { return 0 }
        let characters = Array(text)
        var start = max(matchStart - lead, 0)
        // Forward to the start of a word, without passing the match.
        while start < matchStart, start > 0, characters[start - 1] != " " { start += 1 }
        return start
    }

    /// The line from the cut on, with "…" in front when anything was dropped.
    static func window(_ text: String, matchStart: Int, matchEnd: Int, width: Int = width, lead: Int = lead) -> String {
        let drop = cut(text, matchStart: matchStart, matchEnd: matchEnd, width: width, lead: lead)
        return drop == 0 ? text : "…" + String(text.dropFirst(drop))
    }
}

/// The palette's rows and which one is selected.
///
/// Rows come from two tiers. The instant tier is worked out in the same
/// event as the keystroke; the slow tier lands a moment later and may answer
/// an older query. What Return does depends only on the keys typed, so a
/// Return on a row the slow tier hasn't confirmed for the current text waits.
struct PaletteList {
    struct Entry: Equatable {
        let id: String
        let section: String
        var isSlow = false
    }

    enum Selection: Equatable {
        /// Whatever is first, as after a keystroke.
        case top
        /// The row arrowed to, and where it was, for when it leaves the list.
        case pinned(id: String, index: Int)
    }

    /// The fixed order of sections once something is typed.
    static let sections = ["Filters", "People", "Notes", "Said", "Heard as", "Settings", "Commands", "Spaces"]

    private(set) var text = ""
    /// The best instant row across kinds, shown first with no heading.
    private(set) var topHit: Entry?
    private(set) var instant: [Entry] = []
    private(set) var slow: [Entry] = []
    /// The text the slow rows answer. Nil before any have landed.
    private(set) var slowQuery: String?
    private(set) var selection = Selection.top
    private(set) var isWaitingForReturn = false

    /// Every row in the order shown: the top hit, then each section with its
    /// instant rows above its slow ones. With nothing typed, the rows as given.
    var entries: [Entry] {
        guard !text.isEmpty else { return instant }
        var rows = topHit.map { [$0] } ?? []
        let known = Set(rows.map(\.id) + instant.map(\.id))
        let rest = instant.filter { $0.id != topHit?.id } + slow.filter { !known.contains($0.id) }
        var order = Self.sections
        for entry in rest where !order.contains(entry.section) { order.append(entry.section) }
        for section in order { rows += rest.filter { $0.section == section } }
        return rows
    }

    var selectedIndex: Int? {
        let entries = entries
        guard !entries.isEmpty else { return nil }
        switch selection {
        case .top: return 0
        case .pinned(let id, let index): return entries.firstIndex { $0.id == id } ?? min(index, entries.count - 1)
        }
    }

    var selected: Entry? { selectedIndex.map { entries[$0] } }

    /// A keystroke: the instant rows for the new text, the best of them
    /// first. The selection goes back to the top and a waiting Return is
    /// dropped. `asks` is false when the slow tier won't answer this text,
    /// so the rows it gave older text go at once instead of on its answer.
    mutating func type(_ text: String, instant: [Entry], topHit: Entry?, asks: Bool = true) {
        self.text = text
        self.instant = instant
        self.topHit = text.isEmpty ? nil : topHit
        selection = .top
        isWaitingForReturn = false
        if !asks {
            slow = []
            slowQuery = text
        }
    }

    /// The same text over data that changed. The selection stays where it is.
    mutating func refresh(instant: [Entry], topHit: Entry?) {
        let index = selectedIndex
        if case .pinned(let id, _) = selection, let index { selection = .pinned(id: id, index: index) }
        self.instant = instant
        self.topHit = text.isEmpty ? nil : topHit
    }

    /// The slow tier's rows for `query`. An answer to text since typed over
    /// is dropped. Returns the row to act on when Return was waiting.
    @discardableResult
    mutating func land(_ slow: [Entry], for query: String) -> Entry? {
        guard query == text else { return nil }
        // Rows land below; the row the selection is on doesn't change.
        if case .pinned(let id, _) = selection, let index = selectedIndex { selection = .pinned(id: id, index: index) }
        self.slow = slow.map { Entry(id: $0.id, section: $0.section, isSlow: true) }
        slowQuery = query
        guard isWaitingForReturn else { return nil }
        isWaitingForReturn = false
        return selected
    }

    mutating func move(_ step: Int) {
        let entries = entries
        guard !entries.isEmpty else { return }
        let index = min(max((selectedIndex ?? 0) + step, 0), entries.count - 1)
        selection = .pinned(id: entries[index].id, index: index)
    }

    /// To the first row of the next or the previous section.
    mutating func jumpSection(_ step: Int) {
        let entries = entries
        guard let index = selectedIndex else { return }
        // The top hit has no heading, so the row after it starts a section even when it is the same one.
        let starts = entries.indices.filter {
            $0 == 0 || entries[$0].section != entries[$0 - 1].section || ($0 == 1 && entries[0].id == topHit?.id && !text.isEmpty)
        }
        let target = step > 0 ? starts.first { $0 > index } : starts.last { $0 < index }
        guard let target else { return }
        selection = .pinned(id: entries[target].id, index: target)
    }

    mutating func select(_ id: String) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        selection = .pinned(id: id, index: index)
    }

    /// Return. Gives the row to act on now, or nil while it waits for the
    /// slow tier to answer the text as typed.
    mutating func pressReturn() -> Entry? {
        let isCurrent = text.isEmpty || slowQuery == text
        if let selected, !selected.isSlow || isCurrent { return selected }
        if !isCurrent { isWaitingForReturn = true }
        return nil
    }
}
