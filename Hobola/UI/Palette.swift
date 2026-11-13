import Observation
import SwiftUI

// The panel that names and merges voices, from design/command-palette.md.
// It is the first part of the ⌘K palette: a fixed two-pane panel over the
// main window, where a step shows as a chip in the field, the list holds
// that step's choices and the preview stays on the voice in hand.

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
        /// Going through the voices not named yet, at `index`.
        case naming(queue: [UUID], index: Int)
        /// Giving one person a different name.
        case rename(UUID)
        case merge(UUID)
    }

    struct Row: Identifiable {
        enum Kind {
            case person(SpeakerProfile, distance: Float?)
            case contact(ContactsBook.Person)
            case new(String)
            case skip
            case discard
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
            }
        }
    }

    private(set) var step: Step?
    var text = "" {
        didSet {
            guard text != oldValue else { return }
            model?.focus.fieldHasText = !text.isEmpty
            let previous = highlightedPerson?.id
            isFiltering = true
            highlight = defaultHighlight()
            isFiltering = false
            // The same row number can be a different person once the list is filtered.
            if case .merge = step, highlightedPerson?.id != previous { playCandidate() }
        }
    }
    /// The highlighted row, counting the list's rows and then Skip and Discard.
    var highlight: Int? {
        didSet { if highlight != oldValue, !isFiltering, case .merge = step { playCandidate() } }
    }
    @ObservationIgnored private var isFiltering = false
    /// In the merge step, whether the voice being merged is the one playing.
    private(set) var playsSource = false

    @ObservationIgnored weak var model: AppModel?

    var isOpen: Bool { step != nil }

    /// The voice the step is about.
    var voiceId: UUID? {
        switch step {
        case .naming(let queue, let index): queue.indices.contains(index) ? queue[index] : nil
        case .rename(let id), .merge(let id): id
        case nil: nil
        }
    }

    var voice: SpeakerProfile? { voiceId.flatMap { model?.speaker(for: $0) } }

    // MARK: - Opening and closing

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
            open(.naming(queue: queue, index: index))
        } else if let id {
            open(.naming(queue: [id], index: 0))
        } else if !queue.isEmpty {
            open(.naming(queue: queue, index: 0))
        }
    }

    func openRename(_ id: UUID) { open(.rename(id)) }

    func openMerge(_ id: UUID) { open(.merge(id)) }

    private func open(_ step: Step) {
        self.step = step
        text = ""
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
        }
    }

    func close() {
        step = nil
        text = ""
        highlight = nil
        model?.clips.stop()
    }

    // MARK: - Rows

    var isNaming: Bool {
        if case .merge = step { return false }
        return step != nil
    }

    /// The rows above Skip and Discard.
    func rows() -> [Row] {
        guard let model, let voice else { return [] }
        let typed = text.trimmingCharacters(in: .whitespaces)
        let words = typed.lowercased().split(separator: " ")
        func matches(_ name: String) -> Bool {
            let parts = name.lowercased().split(separator: " ")
            return words.allSatisfy { word in parts.contains { $0.hasPrefix(word) } }
        }

        switch step {
        case .merge:
            let everyone = model.activeSpeakers.filter { $0.number != nil && $0.id != voice.id }
            let ranked = VoiceRanking.nearest(to: voice, among: everyone).filter { typed.isEmpty || matches($0.person.displayName) }
            let alike = ranked.filter { ($0.distance ?? 1) < VoiceRanking.alike }.prefix(5)
            let alikeIds = Set(alike.map(\.person.id))
            let rest = ranked.filter { !alikeIds.contains($0.person.id) }
                .sorted { $0.person.displayName.localizedCaseInsensitiveCompare($1.person.displayName) == .orderedAscending }
            return alike.map { Row(kind: .person($0.person, distance: $0.distance), section: "Sounds alike") }
                + rest.map { Row(kind: .person($0.person, distance: nil), section: "Everyone") }

        case .naming, .rename:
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

        case nil:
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
        guard let highlight, let row = allRows()[safe: highlight] else { return nil }
        switch row.kind {
        case .person: return "Merge"
        case .contact, .new: return isNaming ? "Name" : nil
        case .skip, .discard: return nil
        }
    }

    /// With text, the first row. With none, only a strong voice match, so Return can't name by accident.
    private func defaultHighlight() -> Int? {
        let rows = rows()
        guard let first = rows.first else { return nil }
        if !text.trimmingCharacters(in: .whitespaces).isEmpty { return 0 }
        if case .person(_, let distance?) = first.kind {
            if case .merge = step { return 0 }
            return distance < VoiceRanking.strong ? 0 : nil
        }
        return nil
    }

    func move(_ step: Int) {
        let count = allRows().count
        guard count > 0 else { return }
        guard let highlight else {
            self.highlight = step > 0 ? 0 : count - 1
            return
        }
        self.highlight = min(max(highlight + step, 0), count - 1)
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

    func commit() {
        guard let model, let voice, let highlight, let row = allRows()[safe: highlight] else { return }
        switch row.kind {
        case .person(let person, _):
            model.merge(voice.id, into: person.id)
            if case .merge = step { return close() }
        case .contact(let contact):
            model.rename(voice.id, to: contact.name, contactId: contact.id)
        case .new(let name):
            model.rename(voice.id, to: name)
        case .skip:
            break
        case .discard:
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
        open(.naming(queue: queue, index: previous))
    }

    func discard() {
        guard let model, let voice else { return }
        model.setDiscarded(voice.id, true)
        advance()
    }

    private func advance() {
        guard case .naming(let queue, let index) = step, index + 1 < queue.count else { return close() }
        open(.naming(queue: queue, index: index + 1))
    }

    // MARK: - Playing

    /// A line to hear a voice by.
    func sample(_ id: UUID?) -> Library.Line? {
        guard let model, let id else { return nil }
        return model.sample(for: id) ?? model.recentLines(for: id, limit: 1).first
    }

    /// ⌘Y: in the merge step, the other voice from its start; otherwise the voice in hand, or stop.
    func playOrFlip() {
        guard let model else { return }
        if case .merge = step, highlightedPerson != nil {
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

private extension Array {
    subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}

// MARK: - Panel

/// The panel over the main window, with the page dimmed behind it.
struct PaletteOverlay: View {
    let model: AppModel
    let library: Library
    let sidebarWidth: CGFloat

    @Environment(\.colorScheme) private var colorScheme

    static let size = CGSize(width: 880, height: 520)

    var body: some View {
        GeometryReader { geometry in
            let width = min(Self.size.width, geometry.size.width - sidebarWidth - 80)
            ZStack(alignment: .topLeading) {
                Color.black.opacity(colorScheme == .dark ? 0.38 : 0.2)
                    .contentShape(Rectangle())
                    .onTapGesture { model.palette.close() }
                PalettePanel(model: model, library: library)
                    .frame(width: width, height: Self.size.height)
                    .offset(
                        x: sidebarWidth + (geometry.size.width - sidebarWidth - width) / 2,
                        y: min(140, max(16, (geometry.size.height - Self.size.height) / 2)))
            }
        }
        .ignoresSafeArea()
    }
}

private struct PalettePanel: View {
    let model: AppModel
    let library: Library

    @FocusState private var isTyping: Bool

    private var palette: Palette { model.palette }

    var body: some View {
        let rows = palette.rows()
        let foot = palette.footRows()
        VStack(spacing: 0) {
            field
            Theme.separator.frame(height: 1)
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 1) {
                                if rows.isEmpty, !palette.text.isEmpty { SectionLabel(title: "No results", isFirst: true) }
                                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                    if row.section != (index > 0 ? rows[index - 1].section : nil), let section = row.section {
                                        SectionLabel(title: section, isFirst: index == 0)
                                    }
                                    PaletteRow(row: row, text: palette.text, selected: palette.highlight == index) {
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
                        .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: model.undoLine == nil ? 0 : 44) }
                        .onChange(of: palette.highlight) { _, index in if let index { proxy.scrollTo(index) } }
                    }
                    .overlay(alignment: .bottom) {
                        if let line = model.undoLine { UndoLineView(text: line.text).padding(8) }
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
                preview
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Theme.paneBackground)
            }
        }
        .background(Theme.menuBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.12), lineWidth: 1) }
        .shadow(color: .black.opacity(0.35), radius: 20, y: 12)
        .task {
            // Once the panel is in the window: asked for any sooner, the focus goes elsewhere.
            isTyping = true
            try? await Task.sleep(for: .milliseconds(80))
            isTyping = true
        }
        .onChange(of: palette.step) { isTyping = true }
    }

    // MARK: Field

    private var field: some View {
        @Bindable var palette = palette
        return HStack(spacing: 10) {
            Text(chip)
                .font(Theme.body)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(Theme.selection, in: RoundedRectangle(cornerRadius: 6))
            TextField(palette.isNaming ? "Name" : "Person", text: $palette.text)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($isTyping)
                .onSubmit { palette.commit() }
                .onExitCommand {
                    if palette.text.isEmpty { palette.close() } else { palette.text = "" }
                }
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
                    guard case .naming = palette.step else { return .ignored }
                    if press.modifiers.contains(.shift) || press.key != .tab { palette.back() } else { palette.skip() }
                    return .handled
                }
                // With nothing typed, Space replays the voice and Backspace leaves the step.
                .onKeyPress(.space) {
                    guard palette.text.isEmpty else { return .ignored }
                    palette.playOrFlip()
                    return .handled
                }
                .onKeyPress(.delete) {
                    guard palette.text.isEmpty else { return .ignored }
                    palette.close()
                    return .handled
                }
            if case .naming(let queue, let index) = palette.step, queue.count > 1 {
                Text("\(index + 1) of \(queue.count)")
                    .font(Theme.subheadline)
                    .foregroundStyle(.tertiary)
            }
            if let verb = palette.verb {
                Text("\(verb) ↩")
                    .font(Theme.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    private var chip: String {
        let name = palette.voice?.displayName ?? "voice"
        switch palette.step {
        case .naming: return "Name \(name)"
        case .rename: return "Rename \(name)"
        case .merge: return "Merge \(name) into"
        case nil: return ""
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
        }
    }
}

// MARK: - Rows

private struct SectionLabel: View {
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
private struct PaletteRow: View {
    let row: Palette.Row
    let text: String
    let selected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                mark.frame(width: FaceStack.width, alignment: .leading)
                title
                    .font(Theme.body)
                    .lineLimit(1)
                Spacer(minLength: 8)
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
private struct ClosenessBar: View {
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

    var body: some View {
        HStack {
            Text(text).foregroundStyle(.primary).lineLimit(1)
            Spacer(minLength: 8)
            Text("Undo ⌘Z").foregroundStyle(.secondary)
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
private struct VoiceCard: View {
    let model: AppModel
    let library: Library
    let voice: SpeakerProfile
    let sample: Library.Line?

    var body: some View {
        let stats = library.people[voice.id]
        let seconds = max(stats?.seconds ?? 0, voice.speechSeconds)
        let heard = sample?.start ?? voice.lastSeen
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Avatar(speaker: voice, size: 44, fontSize: voice.name == nil && !voice.isMe ? 15 : 17)
                VStack(alignment: .leading, spacing: 3) {
                    Text(voice.displayName)
                        .font(.system(size: 26, design: .serif))
                        .tracking(-0.5)
                    Text("\(Format.minutes(seconds)) · \(Format.lastTalked(heard)) \(Format.time(heard))")
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            if let sample { SampleLine(model: model, line: sample, isDim: false) }
            let others = model.recentLines(for: voice.id, limit: 2, excluding: sample)
            if !others.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Also said").font(Theme.captionBold).foregroundStyle(.tertiary)
                    ForEach(others) { line in
                        Text("\"\(line.text)\"")
                            .font(Theme.body)
                            .lineSpacing(3)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
            let threads = library.threads.filter { !$0.isUnsorted && $0.contains(voice.id) }.prefix(2)
            if !threads.isEmpty { HeardList(title: "Heard in", threads: Array(threads)) }
        }
    }
}

/// One of the two voices in the merge step.
private struct VoiceBlock: View {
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
private struct SampleLine: View {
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

private struct HeardList: View {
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
