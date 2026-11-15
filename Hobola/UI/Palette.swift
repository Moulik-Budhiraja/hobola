import Observation
import SwiftUI

// The ⌘K palette, from design/command-palette.md: a fixed two-pane panel over
// the main window. A step (naming a voice, merging, a row's actions) shows as
// a chip in the field; the list holds that step's choices and the preview
// stays on the row in hand. What ⌘K lists is in PaletteRoot.swift.

/// What the keyboard is on, for the menu bar: the highlighted row on People,
/// or the person whose page is open.
@MainActor
@Observable
final class RowFocus {
    /// The highlighted row on the People page.
    var row: UUID?
    /// The person whose page is open.
    var page: UUID?
    /// A field with text in it keeps ⌘⌫ for deleting text.
    var fieldHasText = false

    /// The People page's rows in reading order: cards two to a row, then the tables.
    @ObservationIgnored var grid: [UUID] = []
    @ObservationIgnored var list: [UUID] = []

    /// Moves the highlight. Cards are two across, so up and down there skip two.
    func move(dx: Int, dy: Int) {
        let all = grid + list
        guard !all.isEmpty else { return }
        guard let row, let index = all.firstIndex(of: row) else {
            self.row = dx < 0 || dy < 0 ? all.last : all.first
            return
        }
        var next = index
        if index < grid.count {
            if dx != 0 {
                next = index + dx
            } else if dy > 0 {
                next = index + 2 < grid.count ? index + 2 : (list.isEmpty ? index : grid.count)
            } else {
                next = index - 2 >= 0 ? index - 2 : index
            }
        } else {
            next = index + (dy != 0 ? dy : dx)
        }
        self.row = all[min(max(next, 0), all.count - 1)]
    }
}

@MainActor
@Observable
final class Palette {
    enum Step: Equatable {
        /// ⌘K itself: the list over everything.
        case root
        /// ⌘K again: the actions for one row, which `subject` holds.
        case actions(String)
        /// Going through the voices not named yet, at `index`.
        case naming(queue: [UUID], index: Int)
        /// Giving one person a different name.
        case rename(UUID)
        case merge(UUID)
        /// Giving one line to someone else.
        case speaker(Navigation.LineFocus)
        /// Choosing how much to forget.
        case forget
    }

    struct Row: Identifiable {
        enum Kind {
            case person(SpeakerProfile, distance: Float?)
            case contact(ContactsBook.Person)
            case new(String)
            case skip
            case discard
            case action(PaletteAction)
            case duration(String, TimeInterval)
        }

        let kind: Kind
        /// The heading this row sits under.
        let section: String?

        var id: String {
            switch kind {
            case .person(let person, _): "person-\(person.id.uuidString)"
            case .contact(let contact): "contact-\(contact.id)"
            case .new: "new"
            case .skip: "skip"
            case .discard: "discard"
            case .action(let action): "action-\(action.rawValue)"
            case .duration(_, let seconds): "duration-\(Int(seconds))"
            }
        }
    }

    /// A line that says what just happened and can't be undone, such as "Copied".
    struct Notice: Equatable {
        let text: String
        let at: Date
    }

    /// The steps open, the newest last. Empty while the palette is closed.
    /// A step opened from ⌘K sits on top of `.root` and returns to it.
    private(set) var stack: [Step] = []
    var step: Step? { stack.last }

    var text = "" {
        didSet {
            guard text != oldValue else { return }
            model?.focus.fieldHasText = !text.isEmpty
            guard !isSettingText else { return }
            typedAt = Date()
            if step == .root {
                selectedChip = nil
                flip = nil
                if text.isEmpty { keepsSaid = false }
                return typed()
            }
            let previous = highlightedPerson?.id
            isFiltering = true
            highlight = defaultHighlight()
            isFiltering = false
            // The same row number can be a different person once the list is filtered.
            if case .merge = step, highlightedPerson?.id != previous { playCandidate() }
        }
    }
    /// In a step, the highlighted row, counting the list's rows and then Skip and Discard.
    var highlight: Int? {
        didSet { if highlight != oldValue, !isFiltering, case .merge = step { playCandidate() } }
    }
    /// When the field was last typed in, for telling what ⌘Z should take back.
    @ObservationIgnored private(set) var typedAt = Date.distantPast
    @ObservationIgnored private var isFiltering = false
    @ObservationIgnored private var isSettingText = false
    /// In the merge step, whether the voice being merged is the one playing.
    private(set) var playsSource = false

    /// ⌘K's rows and which one is selected.
    private(set) var list = PaletteList()
    /// People the search is narrowed to.
    private(set) var chips: [PaletteChip] = []
    /// The chip Backspace selected, which Backspace again removes.
    private(set) var selectedChip: Int?
    /// The words the rows answer: the text, or while a person is being
    /// picked after "@", the part of their name typed.
    private(set) var query = ""
    /// While a person is being picked after "@", "with:" or "from:": the chip it makes.
    private(set) var completion: PaletteChip.Kind?
    /// Goes up with every keystroke and chip, so the list goes back to its top.
    private(set) var typedCount = 0
    /// The words the slow tier matched for the current query, folded.
    private(set) var foundWords: Set<String> = []
    /// The row an actions step, and any step opened from it, is about.
    private(set) var subject: PaletteItem?
    private(set) var notice: Notice?
    /// Goes up when a setting is flipped, which nothing else here would notice.
    var settingsChanged = 0
    /// Goes up when the field's text should be selected, so typing replaces it.
    private(set) var selectsText = 0

    @ObservationIgnored private var instantItems: [String: PaletteItem] = [:]
    @ObservationIgnored private var slowItems: [String: PaletteItem] = [:]
    @ObservationIgnored private var index = PaletteIndex()
    @ObservationIgnored private var indexedVersion = ""
    @ObservationIgnored let search = PaletteSearch()
    /// ⌘K's text while a step is open over it.
    @ObservationIgnored private var rootText = ""
    @ObservationIgnored private var closedAt: Date?
    @ObservationIgnored private var lastQuery = ""
    @ObservationIgnored private var lastChips: [PaletteChip] = []
    /// The text before the "@" while a person is being picked.
    @ObservationIgnored private var completionBefore = ""
    /// What typing "said" just did, which Backspace undoes.
    @ObservationIgnored private var flip: Flip?
    /// After Backspace undid a "said", it stays a word until the field is emptied.
    @ObservationIgnored private var keepsSaid = false

    private enum Flip {
        /// The last chip went from "with Archie" to "Archie said".
        case kind
        /// "i said" made an "I said" chip.
        case me
    }
    @ObservationIgnored private var audition: Task<Void, Never>?
    /// Whether the Return that is waiting for results was ⌘Return.
    @ObservationIgnored private var waitingKeepsOpen = false

    @ObservationIgnored weak var model: AppModel?

    var isOpen: Bool { !stack.isEmpty }

    /// The voice the step is about.
    var voiceId: UUID? {
        switch step {
        case .naming(let queue, let index): queue.indices.contains(index) ? queue[index] : nil
        case .rename(let id), .merge(let id): id
        default: nil
        }
    }

    var voice: SpeakerProfile? { voiceId.flatMap { model?.speaker(for: $0) } }

    // MARK: - ⌘K's rows

    func item(_ id: String) -> PaletteItem? { instantItems[id] ?? slowItems[id] }

    var rootRows: [PaletteItem] { list.entries.compactMap { item($0.id) } }

    /// The row the keys act on: the selected one in ⌘K, or the one an actions step is about.
    var selectedItem: PaletteItem? {
        switch step {
        case .root: list.selected.flatMap { item($0.id) }
        case .actions: subject
        default: nil
        }
    }

    /// While closed, the row that was selected last, which the hidden panel keeps showing.
    var restingItem: PaletteItem? {
        guard !isOpen, let item = list.selected.flatMap({ item($0.id) }) else { return nil }
        // Not the conversation going on, which would go on updating out of sight.
        if case .now = item.kind { return nil }
        return item
    }

    /// The instant tier, in the same event as the keystroke, then the slow tier asked for.
    private func typed() {
        guard let model else { return }
        typedCount += 1
        foundWords = []
        if model.clips.clip != nil { model.clips.stop() }
        audition?.cancel()
        let found = instant(text)
        instantItems = Dictionary(found.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        list.type(found.key, instant: found.rows.map(\.entry), topHit: found.top?.entry, asks: found.asks)
        if found.asks { ask(found.key, query: query, filter: filter) }
    }

    /// The instant tier's rows for the field as it is now, what `list` knows
    /// them by, and whether the slow tier has anything to add.
    private func instant(_ field: String) -> (key: String, top: PaletteItem?, rows: [PaletteItem], asks: Bool) {
        guard let model else { return ("", nil, [], false) }
        let typed = field.trimmingCharacters(in: .whitespaces)
        let taken = Set(chips.map(\.person))
        completion = nil
        // Picking a person after "@". A name with a space in it stays a pick only while someone has it.
        if let pick = PaletteCompletion.parse(typed) {
            let people = index.people(matching: pick.name, excluding: taken)
            if !pick.name.contains(" ") || !people.isEmpty {
                completion = pick.kind
                completionBefore = pick.before
                query = pick.name
                return ("\u{1}\(chipsKey)@\(pick.kind)\u{1}\(pick.name)", nil, people, false)
            }
        }
        query = typed
        guard !chips.isEmpty else {
            if typed.isEmpty { return ("", nil, Self.emptyRows(model, now: Self.now), false) }
            let (top, rows) = index.match(typed)
            return (typed, top, filterRows(typed) + rows + chipsForLastWord(typed, besides: rows, taken: taken), true)
        }
        let key = "\u{1}\(chipsKey)\u{1}\(typed)"
        guard !typed.isEmpty else {
            // The people themselves, then the notes they were all in, newest first.
            let people = chips.compactMap { model.speaker(for: $0.person) }.map(Self.personItem)
            return (key, nil, people + index.recent(in: "Notes", limit: 60, where: includes), saysWho)
        }
        let (top, rows) = index.match(typed, where: includes, limits: ["People": 5, "Notes": 30])
        return (key, top, filterRows(typed) + rows + chipsForLastWord(typed, besides: rows, taken: taken), true)
    }

    /// "with:" and "from:" while their word is typed, and "Archie said"
    /// while "said" is, so the filters can be found without knowing them.
    private func filterRows(_ typed: String) -> [PaletteItem] {
        let last = chips.last.flatMap { $0.kind == .with ? $0 : nil }
        return PaletteCompletion.filters(typed, canSay: last != nil).map { filter in
            let title: String
            switch filter {
            case .with: title = "with: someone"
            case .from: title = "from: someone"
            case .said:
                var said = last!
                said.kind = .said
                title = said.title
            }
            return PaletteItem(kind: .filter(filter, title: title), section: "Filters")
        }
    }

    /// A filter row chosen: "with:" or "from:" goes in the field to pick
    /// someone, and "said" makes the last chip "… said".
    func choose(_ filter: PaletteFilter) {
        switch filter {
        case .said:
            guard let last = chips.indices.last else { return }
            chips[last].kind = .said
            flip = .kind
            setText("")
        case .with, .from:
            setText(PaletteCompletion.choose(filter, in: text.trimmingCharacters(in: .whitespaces)))
        }
        typed()
    }

    /// Only the word being typed counts for a chip: "pricing arc" offers
    /// Archie under People, for Tab, though "pricing" isn't in his name.
    private func chipsForLastWord(_ typed: String, besides rows: [PaletteItem], taken: Set<UUID>) -> [PaletteItem] {
        let words = typed.split(separator: " ")
        guard words.count > 1, let last = words.last, last.count >= 2 else { return [] }
        let listed = Set(rows.map(\.id))
        return index.people(matching: String(last), excluding: taken, limit: 3).filter { !listed.contains($0.id) }
    }

    private var saysWho: Bool { chips.contains { $0.kind == .said } }

    private var chipsKey: String {
        chips.map { "\($0.person.uuidString)\($0.kind == .said ? "s" : "w")" }.joined(separator: ",")
    }

    /// With people in chips, only notes they were all in, and other people to add.
    private func includes(_ item: PaletteItem) -> Bool {
        switch item.kind {
        // "… said" finds only what was said.
        case .now(let thread), .note(let thread):
            return !saysWho && chips.allSatisfy { thread.contains($0.person) }
        case .shared(let note):
            return !saysWho && chips.allSatisfy { $0.isNamed && note.people.contains(SearchSource.token(name: $0.name)) }
        case .person(let person), .voice(let person):
            return !chips.contains { $0.person == person.id }
        default:
            return false
        }
    }

    /// The chips as the search index knows them.
    private var filter: SearchFilter {
        func tokens(_ chip: PaletteChip) -> [String] {
            [SearchSource.token(chip.person)] + (chip.isNamed ? [SearchSource.token(name: chip.name)] : [])
        }
        return SearchFilter(with: chips.map(tokens), said: chips.filter { $0.kind == .said }.map(tokens))
    }

    /// Asks the slow tier, after this event, so building its data is never part of a keystroke.
    private func ask(_ key: String, query: String, filter: SearchFilter) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let model = self.model, self.isOpen, self.list.text == key else { return }
            self.search.search(query, filter: filter, model: model) { [weak self] results in self?.land(results, for: key) }
        }
    }

    private func land(_ results: SearchResults, for key: String) {
        guard let model, isOpen, list.text == key else { return }
        let rows = Self.rows(results, model)
        slowItems = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        foundWords = results.found
        // A Return pressed before these landed acts now.
        if let entry = list.land(rows.map(\.entry), for: key), step == .root, let item = item(entry.id) {
            run(item, keepsOpen: waitingKeepsOpen)
        }
    }

    /// What to mark in the preview: the words typed and the words they found,
    /// and the names of the people in chips.
    var marks: SearchMarks {
        var marks = SearchMarks()
        if completion == nil, !query.isEmpty {
            marks.prefixes = PaletteMatch.words(query)
            marks.words = foundWords
        }
        for chip in chips where !chip.isMe && chip.isNamed {
            marks.names.formUnion(PaletteMatch.words(chip.name))
        }
        return marks
    }

    // MARK: - Chips

    /// Tab, or Return while picking after "@": the selected person becomes a
    /// chip and the words that found them leave the field. False when the
    /// selected row isn't a person.
    @discardableResult
    func makeChip() -> Bool {
        guard step == .root, let item = selectedItem else { return false }
        if case .filter(let filter, _) = item.kind {
            choose(filter)
            return true
        }
        guard case .person(let person) = item.kind else {
            guard case .voice(let voice) = item.kind else { return false }
            return makeChip(voice)
        }
        return makeChip(person)
    }

    private func makeChip(_ person: SpeakerProfile) -> Bool {
        let kind = completion ?? .with
        let rest = completion != nil ? completionBefore : PaletteCompletion.dropName(text, matching: person.displayName)
        if let index = chips.firstIndex(where: { $0.person == person.id }) {
            chips[index].kind = kind
        } else {
            chips.append(
                PaletteChip(person: person.id, name: person.displayName, isMe: person.isMe, kind: kind, isNamed: Self.isNamed(person)))
        }
        selectedChip = nil
        flip = nil
        keepsSaid = false
        setText(rest.isEmpty ? "" : rest + " ")
        typed()
        return true
    }

    /// "said" typed straight after a person's chip makes it "… said", and
    /// "i said" with no chip makes "I said".
    ///
    /// It happens on the Space key, before the space is typed: a change to the
    /// text made while the field is writing a keystroke doesn't reach the field.
    func flipSaid() -> Bool {
        guard step == .root, !keepsSaid else { return false }
        let field = text.lowercased()
        if field == "said", let last = chips.indices.last, chips[last].kind == .with {
            chips[last].kind = .said
            flip = .kind
        } else if field == "i said", let me = model?.activeSpeakers.first(where: \.isMe),
            !chips.contains(where: { $0.person == me.id })
        {
            chips.append(PaletteChip(person: me.id, name: me.displayName, isMe: true, kind: .said, isNamed: Self.isNamed(me)))
            flip = .me
        } else {
            return false
        }
        setText("")
        typed()
        return true
    }

    /// Backspace on an empty field: undoes a "said" just typed, then
    /// selects the last chip, then removes it. False when there's no chip.
    func backspaceChip() -> Bool {
        guard step == .root, text.isEmpty, !chips.isEmpty else { return false }
        if let flip {
            self.flip = nil
            switch flip {
            case .kind: chips[chips.count - 1].kind = .with
            case .me: chips.removeLast()
            }
            keepsSaid = true
            setText(flip == .me ? "i said" : "said")
            typed()
            return true
        }
        if let selectedChip {
            removeChip(selectedChip)
        } else {
            selectedChip = chips.count - 1
        }
        return true
    }

    func selectChip(_ index: Int) {
        selectedChip = selectedChip == index ? nil : index
    }

    func removeChip(_ index: Int) {
        guard chips.indices.contains(index) else { return }
        chips.remove(at: index)
        selectedChip = nil
        flip = nil
        typed()
    }

    /// Chips follow their people: someone merged into another person
    /// becomes that person, one renamed shows the new name, and two chips
    /// that are now the same person become one. Someone gone leaves.
    private func resolveChips() {
        guard let model, !chips.isEmpty else { return }
        var resolved: [PaletteChip] = []
        for var chip in chips {
            guard let current = model.speaker(for: chip.person) else { continue }
            chip.person = current.id
            chip.name = current.displayName
            chip.isMe = current.isMe
            chip.isNamed = Self.isNamed(current)
            if let index = resolved.firstIndex(where: { $0.person == chip.person }) {
                // "… said" is the narrower of the two.
                if chip.kind == .said { resolved[index].kind = .said }
            } else {
                resolved.append(chip)
            }
        }
        if resolved != chips {
            chips = resolved
            selectedChip = nil
            flip = nil
        }
    }

    private static func isNamed(_ person: SpeakerProfile) -> Bool { person.name?.isEmpty == false }

    /// Esc: clears the text, then the chips, then leaves the step.
    func escape() {
        if !text.isEmpty {
            text = ""
        } else if step == .root, !chips.isEmpty {
            chips = []
            selectedChip = nil
            flip = nil
            typed()
        } else {
            leaveStep()
        }
    }

    /// The hint beside Tab at the field's right end, when Tab makes a chip.
    var tabHint: String? {
        guard step == .root, completion == nil, let item = selectedItem else { return nil }
        switch item.kind {
        case .person, .voice: return "Filter ⇥"
        default: return nil
        }
    }

    /// Changes whenever anything ⌘K lists does: the library, the workspace's
    /// notes, or its spaces and folders.
    func dataVersion(_ model: AppModel) -> String {
        _ = model.library
        var hasher = Hasher()
        for space in model.sharing.me?.spaces ?? [] {
            hasher.combine(space.id)
            hasher.combine(space.name)
            for folder in space.folders {
                hasher.combine(folder.id)
                hasher.combine(folder.name)
            }
        }
        return "\(model.libraryVersion)|\(model.sharing.copiesVersion)|\(hasher.finalize())"
    }

    /// The same query over data that changed: a voice named, a line heard, a note shared.
    func refresh() {
        guard let model, isOpen else { return }
        let version = dataVersion(model)
        guard version != indexedVersion else { return }
        indexedVersion = version
        index = Self.index(model)
        guard stack.first == .root else { return }
        resolveChips()
        // The field's text while a step is open over ⌘K is the step's own.
        let found = instant(step == .root ? text : rootText)
        instantItems = Dictionary(found.rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        if found.key == list.text {
            list.refresh(instant: found.rows.map(\.entry), topHit: found.top?.entry)
        } else {
            // A chip followed a merge, so this is another search: as after a keystroke, the
            // list takes its new key, and the old slow rows go when the new answer lands.
            list.type(found.key, instant: found.rows.map(\.entry), topHit: found.top?.entry, asks: found.asks)
            foundWords = []
            typedCount += 1
        }
        if found.asks { ask(found.key, query: query, filter: filter) }
        if let subject, let current = item(subject.id) { self.subject = current }
    }

    private static var now: Date {
        #if DEBUG
            DebugRun.now ?? Date()
        #else
            Date()
        #endif
    }

    // MARK: - Opening and closing

    /// ⌘K: opens the palette, and pressed again, the selected row's
    /// actions. Esc is the way out.
    func commandK() {
        guard isOpen else { return openRoot() }
        if step == .root { openActions() }
    }

    /// Whether ⌘K would open the selected row's actions.
    var canOpenActions: Bool {
        guard step == .root, let item = selectedItem else { return false }
        return !actions(for: item).isEmpty
    }

    func openRoot() {
        guard let model, !isOpen else { return }
        MainWindowController.shared.rememberFocus()
        stack = [.root]
        subject = nil
        highlight = nil
        // Opened again within 30 seconds, the last search is back, selected so typing replaces it.
        let isRecent = closedAt.map { Date().timeIntervalSince($0) < 30 } == true
        let restored = isRecent ? lastQuery : ""
        chips = isRecent ? lastChips : []
        resolveChips()
        selectedChip = nil
        flip = nil
        keepsSaid = false
        setText(restored)
        let version = dataVersion(model)
        if version != indexedVersion {
            indexedVersion = version
            index = Self.index(model)
        }
        typed()
        if !restored.isEmpty { selectsText += 1 }
        // The search index is brought up to date once the panel is on screen. Gathering
        // what it holds takes about 10 ms here, so it waits for the first frame to be out.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.isOpen, let model = self.model else { return }
            self.search.prepare(model)
        }
    }

    /// Works out what ⌘K lists first, once, while the panel is still hidden,
    /// so the first open has no more to build than any other.
    func prime() {
        guard let model, !isOpen, list.entries.isEmpty, !model.segments.isEmpty else { return }
        indexedVersion = dataVersion(model)
        index = Self.index(model)
        typed()
        // The first row's voice is looked up now, not on the first open.
        if let item = restingItem { _ = clip(for: item) }
    }

    /// ⌘K in ⌘K: the actions for the selected row. View › Actions… with the
    /// palette closed: the actions for the page.
    func openActions() {
        if step == .root, let item = selectedItem, !actions(for: item).isEmpty {
            subject = item
            push(.actions(item.id))
        } else if !isOpen, let item = pageItem, !actions(for: item).isEmpty {
            subject = item
            push(.actions(item.id))
        }
    }

    /// The note or person the page behind the palette is showing.
    var pageItem: PaletteItem? {
        guard let model else { return nil }
        switch MainWindowController.shared.currentRoute {
        case .note(let id):
            return model.library.thread(id).map { PaletteItem(kind: $0.isLive ? .now($0) : .note($0), section: "Notes") }
        case .person(let id):
            return model.speaker(for: id).map(Self.personItem)
        case .people:
            return model.focus.row.flatMap { model.speaker(for: $0) }.map(Self.personItem)
        default:
            return nil
        }
    }

    private static func personItem(_ person: SpeakerProfile) -> PaletteItem {
        PaletteItem(kind: person.name == nil && !person.isMe ? .voice(person) : .person(person), section: "People")
    }

    private func setText(_ text: String) {
        isSettingText = true
        self.text = text
        isSettingText = false
    }

    /// The voices not named yet, most heard first, as the People page shows them.
    static func unnamed(_ model: AppModel, _ library: Library) -> [SpeakerProfile] {
        func seconds(_ speaker: SpeakerProfile) -> TimeInterval { library.people[speaker.id]?.seconds ?? speaker.speechSeconds }
        return model.activeSpeakers
            .filter { $0.number != nil && $0.name == nil && !$0.isMe && seconds($0) > 0 }
            .sorted { seconds($0) > seconds($1) }
    }

    func openNaming(at id: UUID? = nil) {
        guard let model else { return }
        let queue = Self.unnamed(model, model.library).map(\.id)
        if let id, let index = queue.firstIndex(of: id) {
            push(.naming(queue: queue, index: index))
        } else if let id {
            push(.naming(queue: [id], index: 0))
        } else if !queue.isEmpty {
            push(.naming(queue: queue, index: 0))
        }
    }

    func openRename(_ id: UUID) { push(.rename(id)) }

    func openMerge(_ id: UUID) { push(.merge(id)) }

    /// Opens a step on top of whatever is open. One voice's naming replaces the last one's.
    func push(_ step: Step) {
        if stack.isEmpty { MainWindowController.shared.rememberFocus() }
        if self.step == .root { rootText = text }
        if case .naming = self.step, case .naming = step { stack.removeLast() }
        audition?.cancel()
        stack.append(step)
        setText("")
        playsSource = false
        highlight = defaultHighlight()
        switch step {
        case .naming:
            ContactsBook.shared.requestAccess()
            playVoice()
        case .merge:
            if highlight == nil { playVoice() } else { playCandidate() }
        case .rename:
            ContactsBook.shared.requestAccess()
        case .root, .actions, .speaker, .forget:
            break
        }
    }

    /// Esc, or Backspace on an empty field: back one step, to the same row.
    func leaveStep() {
        guard stack.count > 1 else { return close() }
        model?.clips.stop()
        stack.removeLast()
        if step == .root {
            subject = nil
            highlight = nil
            setText(rootText)
        } else {
            setText("")
            highlight = defaultHighlight()
        }
    }

    /// A step did what it was for. Opened from ⌘K, that goes back to the
    /// results: the same row, or the next one when the row is gone.
    func finish() {
        guard stack.first == .root else { return close() }
        // Straight from a row of ⌘K, nothing was opened and the text is as it was.
        if stack.count > 1 {
            stack = [.root]
            setText(rootText)
        }
        subject = nil
        highlight = nil
        refresh()
        // A clip goes on only while its row is the selected one: a voice that was merged or discarded stops.
        if let model, model.clips.clip != nil {
            let line = selectedItem.flatMap { clip(for: $0) }?.line
            if line.map({ model.clips.isPlaying($0.segmentId, $0.turnIndex) }) != true { model.clips.stop() }
        }
    }

    func close() {
        guard isOpen else { return }
        if stack.first == .root {
            closedAt = Date()
            lastQuery = step == .root ? text : rootText
            lastChips = chips
        }
        stack = []
        subject = nil
        setText("")
        highlight = nil
        audition?.cancel()
        model?.clips.stop()
        MainWindowController.shared.restoreFocus()
    }

    /// Makes a row the one the open step is about.
    func keep(_ item: PaletteItem) { subject = item }

    /// Shows one line for two seconds.
    func show(_ text: String) {
        let notice = Notice(text: text, at: Date())
        self.notice = notice
        Task {
            try? await Task.sleep(for: .seconds(2))
            if self.notice == notice { self.notice = nil }
        }
    }

    // MARK: - A step's rows

    var isNaming: Bool {
        switch step {
        case .naming, .rename: true
        default: false
        }
    }

    /// The rows above Skip and Discard.
    func rows() -> [Row] {
        guard let model else { return [] }
        let typed = text.trimmingCharacters(in: .whitespaces)
        let words = typed.lowercased().split(separator: " ")
        func matches(_ name: String) -> Bool {
            let parts = name.lowercased().split(separator: " ")
            return words.allSatisfy { word in parts.contains { $0.hasPrefix(word) } }
        }

        switch step {
        case .actions:
            guard let subject else { return [] }
            return actions(for: subject).filter { typed.isEmpty || matches($0.title) }.map { Row(kind: .action($0), section: nil) }

        case .forget:
            let choices: [(String, TimeInterval)] = [("5 Minutes", 5 * 60), ("15 Minutes", 15 * 60), ("Hour", 60 * 60)]
            return choices.filter { typed.isEmpty || matches($0.0) }.map { Row(kind: .duration($0.0, $0.1), section: nil) }

        case .speaker:
            return model.activeSpeakers
                .filter { $0.number != nil && (typed.isEmpty || matches($0.displayName)) }
                .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
                .map { Row(kind: .person($0, distance: nil), section: "Everyone") }

        case .merge:
            guard let voice else { return [] }
            let everyone = model.activeSpeakers.filter { $0.number != nil && $0.id != voice.id }
            let ranked = VoiceRanking.nearest(to: voice, among: everyone).filter { typed.isEmpty || matches($0.person.displayName) }
            let alike = ranked.filter { ($0.distance ?? 1) < VoiceRanking.alike }.prefix(5)
            let alikeIds = Set(alike.map(\.person.id))
            let rest = ranked.filter { !alikeIds.contains($0.person.id) }
                .sorted { $0.person.displayName.localizedCaseInsensitiveCompare($1.person.displayName) == .orderedAscending }
            return alike.map { Row(kind: .person($0.person, distance: $0.distance), section: "Sounds alike") }
                + rest.map { Row(kind: .person($0.person, distance: nil), section: "Everyone") }

        case .naming, .rename:
            guard let voice else { return [] }
            let people = model.activeSpeakers.filter { $0.number != nil && ($0.name != nil || $0.isMe) && $0.id != voice.id }
            let ranked = VoiceRanking.nearest(to: voice, among: people)
            guard !typed.isEmpty else {
                let alike = ranked.filter { ($0.distance ?? 1) < VoiceRanking.alike }.prefix(3)
                let taken = Set(people.map { $0.displayName.lowercased() })
                let said = namesSaid(around: voice.id).filter { !taken.contains($0.name.lowercased()) }.prefix(3)
                return alike.map { Row(kind: .person($0.person, distance: $0.distance), section: "Merge into") }
                    + said.map { Row(kind: .contact($0), section: "Name as") }
            }
            let merging = ranked.filter { matches($0.person.displayName) }.prefix(4)
            // A contact who is already a person is offered as that person, not again as a name.
            let taken = Set(people.map { $0.displayName.lowercased() })
            let contacts = ContactsBook.shared.matches(typed, limit: 4).filter { !taken.contains($0.name.lowercased()) }
            var rows = merging.map { Row(kind: .person($0.person, distance: $0.distance), section: "Merge into") }
            rows += contacts.map { Row(kind: .contact($0), section: "Name as") }
            let isKnown = taken.contains(typed.lowercased()) || contacts.contains { $0.name.lowercased() == typed.lowercased() }
            // A name typed all in lower case gets its capitals.
            let name = typed == typed.lowercased() ? typed.capitalized : typed
            if !isKnown { rows.append(Row(kind: .new(name), section: "Name as")) }
            return rows

        case .root, nil:
            return []
        }
    }

    /// Skip and Discard, the last rows while going through several voices.
    func footRows() -> [Row] {
        guard case .naming(let queue, _) = step else { return [] }
        return (queue.count > 1 ? [Row(kind: .skip, section: nil)] : []) + [Row(kind: .discard, section: nil)]
    }

    private func allRows() -> [Row] { rows() + footRows() }

    /// What Return does on the highlighted row, for the field's right end.
    var verb: String? {
        if step == .root {
            if completion != nil { return selectedItem == nil ? nil : "Filter" }
            return selectedItem.flatMap { verb(for: $0) }
        }
        guard let highlight, let row = allRows()[safe: highlight] else { return nil }
        switch row.kind {
        case .person:
            if case .speaker = step { return nil }
            return "Merge"
        case .contact, .new: return isNaming ? "Name" : nil
        case .skip, .discard, .action, .duration: return nil
        }
    }

    /// With text, the first row. With none, only a strong voice match, so
    /// Return can't name by accident; and never a length of time to forget.
    private func defaultHighlight() -> Int? {
        let rows = rows()
        guard let first = rows.first else { return nil }
        if case .actions = step { return 0 }
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { return 0 }
        if case .person(_, let distance?) = first.kind {
            if case .merge = step { return 0 }
            return distance < VoiceRanking.strong ? 0 : nil
        }
        return nil
    }

    func move(_ step: Int) {
        if self.step == .root {
            list.move(step)
            return selectionMoved()
        }
        let count = allRows().count
        guard count > 0 else { return }
        guard let highlight else {
            self.highlight = step > 0 ? 0 : count - 1
            return
        }
        self.highlight = min(max(highlight + step, 0), count - 1)
    }

    /// ⌘↑ and ⌘↓: to the next section's first row.
    func jumpSection(_ step: Int) {
        guard self.step == .root else { return }
        list.jumpSection(step)
        selectionMoved()
    }

    func select(_ item: PaletteItem) {
        guard step == .root else { return }
        list.select(item.id)
    }

    /// ⌘1 to ⌘9: Return on that row.
    func runRow(_ number: Int) {
        guard step == .root, let item = rootRows[safe: number - 1] else { return }
        list.select(item.id)
        commit()
    }

    /// The row that was playing is no longer the selected one, so it stops.
    /// With Audition While Browsing on, the new row plays after a pause.
    private func selectionMoved() {
        guard let model else { return }
        audition?.cancel()
        if model.clips.clip != nil { model.clips.stop() }
        guard UserDefaults.standard.bool(forKey: AppModel.auditionKey), let item = selectedItem, let clip = clip(for: item)
        else { return }
        let id = item.id
        audition = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, selectedItem?.id == id else { return }
            model.play(clip.line.segmentId, turnIndex: clip.line.turnIndex, limit: clip.limit)
        }
    }

    // MARK: - Names said

    @ObservationIgnored private var saidCache: [UUID: [ContactsBook.Person]] = [:]

    /// Contacts whose first name was said in the conversations a voice
    /// spoke in: often the voice's own name. Worked out once per voice.
    private func namesSaid(around id: UUID) -> [ContactsBook.Person] {
        if let known = saidCache[id] { return known }
        guard let model else { return [] }
        let contacts = ContactsBook.shared.people
        guard !contacts.isEmpty else { return [] }
        // The times the voice spoke, then everything said within a conversation's gap of them.
        let spoke = model.segments.filter { segment in
            segment.turns?.contains { model.speaker(for: $0.speakerId)?.id == id } ?? false
        }
        guard let first = spoke.first?.start, let last = spoke.last?.end else { return [] }
        var words = Set<String>()
        for segment in model.segments
        where segment.end > first.addingTimeInterval(-Library.conversationGap)
            && segment.start < last.addingTimeInterval(Library.conversationGap)
            && spoke.contains(where: { abs($0.start.timeIntervalSince(segment.start)) < Library.conversationGap })
        {
            for word in segment.text.lowercased().split(whereSeparator: { !$0.isLetter }) { words.insert(String(word)) }
        }
        let said = contacts.filter { contact in
            guard let name = contact.name.split(separator: " ").first?.lowercased(), name.count >= 3 else { return false }
            return words.contains(name)
        }
        saidCache[id] = Array(said.prefix(5))
        return saidCache[id] ?? []
    }

    // MARK: - Acting

    /// Return. `keepsOpen` is ⌘Return in ⌘K, which opens the row behind the palette.
    func commit(keepsOpen: Bool = false) {
        guard let model else { return }
        if step == .root {
            // Picking a person after "@": Return makes the chip.
            if completion != nil {
                makeChip()
                return
            }
            waitingKeepsOpen = keepsOpen
            if let entry = list.pressReturn(), let item = item(entry.id) { run(item, keepsOpen: keepsOpen) }
            return
        }
        guard let highlight, let row = allRows()[safe: highlight] else { return }
        switch row.kind {
        case .action(let action):
            if let subject { perform(action, on: subject) }
            return
        case .duration(_, let seconds):
            model.forget(last: seconds)
            return close()
        case .person(let person, _):
            if case .speaker(let focus) = step {
                model.assign(segmentId: focus.segmentId, turnIndex: focus.turnIndex, to: person.id)
                show("Changed to \(person.displayName)")
                return finish()
            }
            guard let voice else { return }
            model.merge(voice.id, into: person.id)
            if case .merge = step { return finish() }
        case .contact(let contact):
            guard let voice else { return }
            model.rename(voice.id, to: contact.name, contactId: contact.id)
        case .new(let name):
            guard let voice else { return }
            model.rename(voice.id, to: name)
        case .skip:
            break
        case .discard:
            guard let voice else { return }
            model.setDiscarded(voice.id, true)
        }
        advance()
    }

    func skip() { advance() }

    /// Back to the voice before this one that still needs a name. One that
    /// was named, merged or discarded on the way is passed over: reopening
    /// it would act on whoever it became.
    func back() {
        guard let model, case .naming(let queue, let index) = step else { return }
        guard let previous = queue[..<index].lastIndex(where: { id in
            guard let voice = model.speakers[id] else { return false }
            return voice.mergedInto == nil && voice.name == nil && !voice.discarded && !voice.isMe
        }) else { return }
        push(.naming(queue: queue, index: previous))
    }

    func discard() {
        guard let model, let voice else { return }
        model.setDiscarded(voice.id, true)
        advance()
    }

    private func advance() {
        guard case .naming(let queue, let index) = step, index + 1 < queue.count else { return finish() }
        push(.naming(queue: queue, index: index + 1))
    }

    // MARK: - Playing

    /// A line to hear a voice by.
    func sample(_ id: UUID?) -> Library.Line? {
        guard let model, let id else { return nil }
        return model.sample(for: id) ?? recentLines(id).first
    }

    @ObservationIgnored private var recentCache: [UUID: [Library.Line]] = [:]
    @ObservationIgnored private var recentVersion = -1

    /// The last few things a voice said, found once for each state of the
    /// library: a row's preview, its Play item and ⌘Y all ask, and for a
    /// voice that said little the search reads back through every line.
    /// While the panel is closed what was found stays as it is.
    func recentLines(_ id: UUID) -> [Library.Line] {
        guard let model else { return [] }
        let library = model.library
        if let known = recentCache[id], !isOpen || model.libraryVersion == recentVersion { return known }
        if model.libraryVersion != recentVersion {
            recentVersion = model.libraryVersion
            recentCache = [:]
        }
        // A voice the library has no lines for has none to find.
        guard library.people[id] != nil else {
            recentCache[id] = []
            return []
        }
        let lines = model.recentLines(for: id, limit: 3)
        recentCache[id] = lines
        return lines
    }

    /// Whether ⌘Y or Space has anything to play here.
    var canPlay: Bool {
        if let item = selectedItem { return clip(for: item) != nil }
        return voiceId != nil
    }

    /// ⌘Y: in the merge step, the other voice from its start; otherwise the row or voice in hand, or stop.
    func playOrFlip() {
        guard let model else { return }
        if let item = selectedItem {
            if let clip = clip(for: item) { model.togglePlay(clip.line, limit: clip.limit) }
        } else if case .merge = step, highlightedPerson != nil {
            playsSource.toggle()
            if let line = sample(playsSource ? voiceId : highlightedPerson?.id) {
                model.play(line.segmentId, turnIndex: line.turnIndex, limit: Library.sampleSeconds)
            }
        } else {
            model.togglePlay(sample(voiceId))
        }
    }

    private func playVoice() {
        guard let model, let line = sample(voiceId) else { return }
        playsSource = true
        model.play(line.segmentId, turnIndex: line.turnIndex, limit: Library.sampleSeconds)
    }

    private func playCandidate() {
        guard let model else { return }
        guard let line = sample(highlightedPerson?.id) else {
            // The candidate that was playing has left the list, or this one has nothing to play.
            if !playsSource { model.clips.stop() }
            return
        }
        playsSource = false
        model.play(line.segmentId, turnIndex: line.turnIndex, limit: Library.sampleSeconds)
    }

    var highlightedPerson: SpeakerProfile? {
        guard let highlight, case .person(let person, _)? = allRows()[safe: highlight]?.kind else { return nil }
        return person
    }
}

extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Panel

/// The panel over the main window, with the page dimmed behind it. It is
/// built with the window and kept hidden, so opening it draws nothing new.
struct PaletteOverlay: View {
    let model: AppModel
    let library: Library

    @Environment(\.colorScheme) private var colorScheme

    static let size = CGSize(width: 880, height: 520)

    var body: some View {
        let isOpen = model.palette.isOpen
        GeometryReader { geometry in
            let width = min(Self.size.width, geometry.size.width - 80)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(colorScheme == .dark ? 0.38 : 0.2)
                    .contentShape(Rectangle())
                    .onTapGesture { model.palette.close() }
                PalettePanel(model: model, library: library)
                    .frame(width: width, height: Self.size.height)
                    .offset(
                        x: (geometry.size.width - width) / 2,
                        y: min(140, max(16, (geometry.size.height - Self.size.height) / 2)))
            }
        }
        .ignoresSafeArea()
        .opacity(isOpen ? 1 : 0)
        .allowsHitTesting(isOpen)
        .accessibilityHidden(!isOpen)
    }
}

private struct PalettePanel: View {
    let model: AppModel
    let library: Library

    @FocusState private var isTyping: Bool

    private var palette: Palette { model.palette }

    var body: some View {
        // While closed the last search stays built, so opening lays out nothing new.
        let isRoot = palette.step == .root || palette.step == nil
        let rows = palette.rows()
        let foot = palette.footRows()
        let line = palette.notice.map { ($0.text, false) } ?? model.undoLine.map { ($0.text, true) }
        VStack(spacing: 0) {
            field
            Theme.separator.frame(height: 1)
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    Group {
                        if isRoot {
                            PaletteRootList(model: model, palette: palette, inset: line == nil ? 0 : 44)
                        } else {
                            stepList(rows, inset: line == nil ? 0 : 44)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let line { UndoLineView(text: line.0, canUndo: line.1).padding(8) }
                    }
                    if !foot.isEmpty {
                        Theme.separator.frame(height: 1).padding(.horizontal, 16)
                        VStack(spacing: 1) {
                            ForEach(Array(foot.enumerated()), id: \.element.id) { offset, row in
                                let index = rows.count + offset
                                PaletteRow(row: row, text: "", selected: palette.highlight == index) {
                                    palette.highlight = index
                                    palette.commit()
                                }
                            }
                        }
                        .padding(8)
                    }
                }
                .frame(width: 360)
                Theme.separator.frame(width: 1)
                // Always there, so the list keeps its place when nothing is selected.
                ZStack(alignment: .topLeading) {
                    Theme.paneBackground
                    preview
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            }
        }
        .background(Theme.menuBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1) }
        .shadow(color: .black.opacity(0.35), radius: 20, y: 12)
        // The library is read here so a change to it brings the rows up to date.
        .onChange(of: palette.isOpen ? dataVersion : "") { palette.refresh() }
        .onChange(of: model.segments.isEmpty, initial: true) { _, isEmpty in if !isEmpty { palette.prime() } }
        .onChange(of: palette.stack) { focus() }
        .onChange(of: palette.selectsText) { selectText() }
    }

    private var dataVersion: String {
        _ = library
        return palette.dataVersion(model)
    }

    /// Puts the typing in the panel's field. Asked for again a moment later:
    /// straight after the panel shows, the focus can still go elsewhere.
    private func focus() {
        guard palette.isOpen else { return }
        isTyping = true
        Task {
            try? await Task.sleep(for: .milliseconds(80))
            if palette.isOpen { isTyping = true }
        }
    }

    /// Selects a search that was brought back, so typing replaces it.
    private func selectText() {
        let restored = palette.text
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            // Not what was typed in the meantime, which the next key would then replace.
            guard palette.isOpen, palette.text == restored else { return }
            (NSApp.keyWindow?.firstResponder as? NSTextView)?.selectAll(nil)
        }
    }

    private func stepList(_ rows: [Palette.Row], inset: CGFloat) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if rows.isEmpty, !palette.text.isEmpty { SectionLabel(title: "No results", isFirst: true) }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        if row.section != (index > 0 ? rows[index - 1].section : nil), let section = row.section {
                            SectionLabel(title: section, isFirst: index == 0)
                        }
                        PaletteRow(
                            row: row, text: palette.text, selected: palette.highlight == index, isPlaying: isPlaying(row)
                        ) {
                            palette.highlight = index
                            palette.commit()
                        }
                        .id(index)
                    }
                }
                .padding(8)
            }
            .scrollIndicators(.never)
            // Room for the undo line, so it never hides the last row.
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: inset) }
            .onChange(of: palette.highlight) { _, index in if let index { proxy.scrollTo(index) } }
        }
    }

    /// Whether a Play row's clip is the one playing, so the row can show it.
    private func isPlaying(_ row: Palette.Row) -> Bool {
        guard case .action(let action) = row.kind, action == .playVoice || action == .playClip,
            let subject = palette.subject, let clip = palette.clip(for: subject)
        else { return false }
        return model.clips.isPlaying(clip.line.segmentId, clip.line.turnIndex)
    }

    // MARK: Field

    private var field: some View {
        @Bindable var palette = palette
        // Read so the verb follows a setting that was just flipped.
        _ = palette.settingsChanged
        return HStack(spacing: 10) {
            if let chip {
                Text(chip)
                    .font(Theme.body)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(Theme.selection, in: RoundedRectangle(cornerRadius: 6))
                    // A long line leaves the field room to type in.
                    .frame(maxWidth: 360, alignment: .leading)
                    .fixedSize(horizontal: true, vertical: false)
            } else {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 14))
                    .foregroundStyle(.tertiary)
                if palette.step == .root {
                    ForEach(Array(palette.chips.enumerated()), id: \.element.id) { index, chip in
                        ChipView(title: chip.title, isSelected: palette.selectedChip == index) {
                            palette.selectChip(index)
                        } remove: {
                            palette.removeChip(index)
                        }
                    }
                }
            }
            TextField(placeholder, text: $palette.text)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($isTyping)
                .disabled(!palette.isOpen)
                .onSubmit { palette.commit() }
                // Esc clears the text, then the chips, then leaves the step, then closes.
                .onExitCommand { palette.escape() }
                .onKeyPress(.downArrow) {
                    palette.move(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    palette.move(-1)
                    return .handled
                }
                // Shift-Tab arrives as its own key, not as Tab with Shift held.
                .onKeyPress(keys: [.tab, KeyEquivalent("\u{19}")], phases: .down) { press in
                    // In ⌘K, Tab makes the selected person a chip.
                    if palette.step == .root, press.key == .tab, !press.modifiers.contains(.shift) {
                        return palette.makeChip() ? .handled : .ignored
                    }
                    guard case .naming = palette.step else { return .ignored }
                    if press.modifiers.contains(.shift) || press.key != .tab { palette.back() } else { palette.skip() }
                    return .handled
                }
                // With nothing typed, Space plays the row and Backspace leaves the step.
                .onKeyPress(.space) {
                    // Space after "said" makes the chip before it "… said".
                    if palette.flipSaid() { return .handled }
                    guard palette.text.isEmpty else { return .ignored }
                    palette.playOrFlip()
                    return .handled
                }
                // Backspace arrives as the character 7F, which isn't the one `.delete` names.
                .onKeyPress(keys: [.delete, KeyEquivalent("\u{7F}")], phases: .down) { _ in
                    if palette.backspaceChip() { return .handled }
                    guard palette.text.isEmpty, palette.step != .root else { return .ignored }
                    palette.leaveStep()
                    return .handled
                }
            if case .naming(let queue, let index) = palette.step, queue.count > 1 {
                Text("\(index + 1) of \(queue.count)")
                    .font(Theme.subheadline)
                    .foregroundStyle(.tertiary)
            }
            if let hint = palette.tabHint {
                Text(hint)
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
            if let verb = palette.verb {
                Text("\(verb) ↩")
                    .font(Theme.caption)
                    .foregroundStyle(.secondary)
            }
            if palette.canOpenActions {
                Text("⌘K")
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    private var placeholder: String {
        switch palette.step {
        case .root, nil: palette.chips.isEmpty ? "Search, or @ someone" : "Search"
        case .actions, .forget: "Action"
        case .naming, .rename: "Name"
        case .merge, .speaker: "Person"
        }
    }

    private var chip: String? {
        let name = palette.voice?.displayName ?? "voice"
        switch palette.step {
        case .naming: return "Name \(name)"
        case .rename: return "Rename \(name)"
        case .merge: return "Merge \(name) into"
        case .actions: return palette.subject?.title(model)
        case .speaker: return "Change Speaker"
        case .forget: return "Forget the last"
        case .root, nil: return nil
        }
    }

    // MARK: Preview

    @ViewBuilder
    private var preview: some View {
        if let voice = palette.voice {
            VStack(alignment: .leading, spacing: 20) {
                if case .merge = palette.step {
                    VoiceBlock(model: model, library: library, voice: voice, sample: palette.sample(voice.id), showsKey: !palette.playsSource)
                    if let person = palette.highlightedPerson {
                        Theme.separator.frame(height: 1)
                        VoiceBlock(
                            model: model, library: library, voice: person, sample: palette.sample(person.id),
                            showsKey: palette.playsSource)
                        let shared = library.threads.filter { $0.contains(voice.id) && $0.contains(person.id) }.prefix(2)
                        if !shared.isEmpty { HeardList(title: "Both heard in", threads: Array(shared)) }
                    }
                } else {
                    VoiceCard(model: model, library: library, voice: voice, sample: palette.sample(voice.id))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 24)
        } else if palette.step == .forget {
            PalettePreview(model: model, library: library, palette: palette, item: PaletteItem(kind: .command(.forget), section: "Commands"))
        } else if let item = palette.selectedItem ?? palette.subject ?? palette.restingItem {
            PalettePreview(model: model, library: library, palette: palette, item: item)
        }
    }
}

/// A person the search is narrowed to, in the field. Hovering shows how to take it off.
private struct ChipView: View {
    let title: String
    let isSelected: Bool
    let select: () -> Void
    let remove: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(Theme.body)
                .lineLimit(1)
            if isHovering || isSelected {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12, height: 12)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background(isSelected ? Theme.highlight : Theme.selection, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
        .onHover { isHovering = $0 }
        .fixedSize()
    }
}

// MARK: - Rows

struct SectionLabel: View {
    let title: String
    let isFirst: Bool

    var body: some View {
        Text(title)
            .font(Theme.captionBold)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.bottom, 5)
            .frame(height: isFirst ? 24 : 32, alignment: .bottomLeading)
    }
}

/// One row: a mark column as wide as a note's face stack, one line of text, then data.
struct PaletteRow: View {
    let row: Palette.Row
    let text: String
    let selected: Bool
    /// A Play row whose clip is playing shows a pause mark.
    var isPlaying = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                mark.frame(width: FaceStack.width, alignment: .leading)
                    .padding(.trailing, 10)
                title
                    .font(Theme.body)
                    .lineLimit(1)
                Spacer(minLength: 12)
                data
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .background(selected ? Theme.selection : isHovering ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    @ViewBuilder
    private var mark: some View {
        switch row.kind {
        case .person(let person, _):
            Avatar(speaker: person, size: 24)
        case .contact(let contact):
            outlined(String(contact.name.prefix(1)).uppercased())
        case .new(let name):
            outlined(String(name.prefix(1)).uppercased())
        case .skip:
            glyph("forward.end")
        case .discard:
            glyph("xmark")
        case .action(let action):
            glyph(isPlaying ? "pause.fill" : action.symbol)
        case .duration:
            glyph("clock.arrow.circlepath")
        }
    }

    private func outlined(_ letter: String) -> some View {
        Text(letter)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
            .overlay { Circle().strokeBorder(Color.primary.opacity(0.3), lineWidth: 1) }
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
    }

    private var title: Text {
        switch row.kind {
        case .person(let person, _): Text(Self.marked(person.displayName, text))
        case .contact(let contact): Text(Self.marked(contact.name, text))
        case .new(let name): Text(name)
        case .skip: Text("Skip")
        case .discard: Text("Discard Voice")
        case .action(let action): Text(Self.marked(action.title, text))
        case .duration(let title, _): Text(Self.marked(title, text))
        }
    }

    @ViewBuilder
    private var data: some View {
        switch row.kind {
        case .person(_, let distance):
            if let distance, distance < VoiceRanking.alike { ClosenessBar(closeness: VoiceRanking.closeness(distance)) }
        case .contact:
            Text("Contact").font(Theme.subheadline).foregroundStyle(.secondary)
        case .new:
            Text("New").font(Theme.subheadline).foregroundStyle(.secondary)
        case .skip:
            Text("⇥").font(Theme.caption).foregroundStyle(.tertiary)
        case .discard:
            Text("⌘⌫").font(Theme.caption).foregroundStyle(.tertiary)
        case .action(let action):
            if let shortcut = action.shortcut { Text(shortcut).font(Theme.caption).foregroundStyle(.tertiary) }
        case .duration:
            EmptyView()
        }
    }

    /// The name with the typed words marked where they start a word.
    static func marked(_ name: String, _ typed: String) -> AttributedString {
        var result = AttributedString(name)
        for word in typed.lowercased().split(separator: " ") {
            var search = result.startIndex
            while let range = result[search...].range(of: word, options: .caseInsensitive) {
                let isWordStart = range.lowerBound == result.startIndex
                    || result.characters[result.characters.index(before: range.lowerBound)] == " "
                if isWordStart {
                    result[range].backgroundColor = Theme.highlight
                    break
                }
                search = range.upperBound
            }
        }
        return result
    }
}

/// How alike a voice sounds, as a short bar.
struct ClosenessBar: View {
    let closeness: Double

    var body: some View {
        Capsule()
            .fill(Color.primary.opacity(0.1))
            .frame(width: 40, height: 4)
            .overlay(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.6)).frame(width: max(4, 40 * closeness), height: 4)
            }
    }
}

struct UndoLineView: View {
    let text: String
    /// False for a line that only says what happened, such as "Copied".
    var canUndo = true

    var body: some View {
        HStack {
            Text(text).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 8)
            if canUndo { Text("Undo ⌘Z").foregroundStyle(.secondary) }
        }
        .font(Theme.subheadline)
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Theme.cardBackground, in: RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.1), lineWidth: 1) }
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
    }
}

// MARK: - Preview pieces

/// A voice in full: who, how much, a line to hear, what else they said and where.
struct VoiceCard: View {
    let model: AppModel
    let library: Library
    let voice: SpeakerProfile
    let sample: Library.Line?
    /// For someone with a name: their latest notes, then recent lines.
    var isPerson = false

    var body: some View {
        let stats = library.people[voice.id]
        let seconds = max(stats?.seconds ?? 0, voice.speechSeconds)
        // The same moment the row shows.
        let heard = stats?.lastHeard ?? sample?.start ?? voice.lastSeen
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Avatar(speaker: voice, size: 44, fontSize: voice.name == nil && !voice.isMe ? 15 : 17)
                VStack(alignment: .leading, spacing: 3) {
                    Text(voice.displayName)
                        .font(.system(size: 26, design: .serif))
                        .tracking(-0.5)
                    Text("\(isPerson ? Format.duration(seconds) : Format.minutes(seconds)) · \(Format.day(heard)) \(Format.time(heard))")
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let sample { SampleLine(model: model, line: sample, isDim: false) }
            let threads = Array(library.threads.filter { !$0.isUnsorted && $0.contains(voice.id) }.prefix(isPerson ? 3 : 2))
            if isPerson, !threads.isEmpty { HeardList(title: "Latest notes", threads: threads) }
            let others = model.palette.recentLines(voice.id)
                .filter { !($0.segmentId == sample?.segmentId && $0.turnIndex == sample?.turnIndex) }
                .prefix(2)
            if !others.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(isPerson ? "Recent lines" : "Also said").font(Theme.captionBold).foregroundStyle(.tertiary)
                    ForEach(others) { line in
                        Text("\"\(line.text)\"")
                            .font(Theme.body)
                            .lineSpacing(3)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            if !isPerson, !threads.isEmpty { HeardList(title: "Heard in", threads: threads) }
        }
    }
}

/// One of the two voices in the merge step.
struct VoiceBlock: View {
    let model: AppModel
    let library: Library
    let voice: SpeakerProfile
    let sample: Library.Line?
    /// Whether ⌘Y would play this one next.
    let showsKey: Bool

    var body: some View {
        let seconds = max(library.people[voice.id]?.seconds ?? 0, voice.speechSeconds)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Avatar(speaker: voice, size: 24)
                Text(voice.displayName).font(Theme.headline)
                Text("\(Format.minutes(seconds)) · \(Format.lastTalked(sample?.start ?? voice.lastSeen))")
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                if showsKey, sample != nil { Text("⌘Y").font(Theme.caption).foregroundStyle(.tertiary) }
            }
            if let sample {
                SampleLine(model: model, line: sample, isDim: !model.clips.isPlaying(sample.segmentId, sample.turnIndex))
            }
        }
    }
}

/// A line with its play button, and how far through it is while it plays.
struct SampleLine: View {
    let model: AppModel
    let line: Library.Line
    let isDim: Bool

    var body: some View {
        let isPlaying = model.clips.isPlaying(line.segmentId, line.turnIndex)
        HStack(alignment: .top, spacing: 10) {
            Button {
                model.togglePlay(line)
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(isPlaying ? Color.white : Color.primary)
                    .frame(width: 24, height: 24)
                    .background(isPlaying ? AnyShapeStyle(Theme.live) : AnyShapeStyle(Color.primary.opacity(0.1)), in: Circle())
            }
            .buttonStyle(.plain)
            VStack(alignment: .leading, spacing: 8) {
                Text("\"\(line.text)\"")
                    .font(Theme.body)
                    .lineSpacing(3)
                    .foregroundStyle(isDim ? .secondary : .primary)
                    .lineLimit(4)
                    .padding(.top, 2)
                if isPlaying {
                    TimelineView(.animation(minimumInterval: 1 / 30)) { _ in
                        GeometryReader { geometry in
                            Capsule().fill(Color.primary.opacity(0.1))
                                .overlay(alignment: .leading) {
                                    Capsule().fill(Theme.live).frame(width: geometry.size.width * model.clips.progress)
                                }
                        }
                        .frame(height: 2)
                    }
                }
            }
        }
    }
}

struct HeardList: View {
    let title: String
    let threads: [Library.Thread]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(Theme.captionBold).foregroundStyle(.tertiary)
            ForEach(threads) { thread in
                HStack {
                    Text(thread.title).font(Theme.body).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(Format.lastTalked(thread.lastStarted)).font(Theme.body).foregroundStyle(.secondary)
                }
            }
        }
    }
}
