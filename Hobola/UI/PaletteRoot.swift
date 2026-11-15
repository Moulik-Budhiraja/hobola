import AppKit
import SwiftUI

// ⌘K itself: what the palette lists with nothing typed, the rows a query
// finds, what Return does on each, and the actions ⌘K again offers. The order and
// the Return rule are in PaletteList.

/// A setting the palette can find. A switch is flipped in place; a page opens.
struct PaletteSetting: Equatable {
    enum Switch: String, CaseIterable {
        case launchAtLogin, liveTranscript, recordCalls, pauseWhenLocked, agentAccess
    }

    let toggle: Switch?
    let section: SettingsSection

    static let all: [PaletteSetting] =
        Switch.allCases.map { PaletteSetting(toggle: $0, section: $0.section) }
        + SettingsSection.allCases.map { PaletteSetting(toggle: nil, section: $0) }

    var id: String { toggle?.rawValue ?? "page-\(section.rawValue)" }

    var title: String {
        switch toggle {
        case .launchAtLogin: "Launch at login"
        case .liveTranscript: "Live transcript in menu bar"
        case .recordCalls: "Record calls"
        case .pauseWhenLocked: "Stop listening when locked"
        case .agentAccess: "Let agents read notes"
        case nil: section.title
        }
    }

    var symbol: String {
        switch toggle {
        case .launchAtLogin: "power"
        case .liveTranscript: "text.bubble"
        case .recordCalls: "phone"
        case .pauseWhenLocked: "lock"
        case .agentAccess: "terminal"
        case nil: section.symbol
        }
    }

    @MainActor
    func isOn(_ model: AppModel) -> Bool? {
        let defaults = UserDefaults.standard
        switch toggle {
        case .launchAtLogin: return model.launchAtLogin
        case .liveTranscript: return defaults.object(forKey: AppModel.showLiveTranscriptKey) as? Bool ?? true
        case .recordCalls: return model.recordCalls
        case .pauseWhenLocked: return defaults.object(forKey: AppModel.pauseWhenLockedKey) as? Bool ?? true
        case .agentAccess: return AgentAccess.isInstalled
        case nil: return nil
        }
    }

    @MainActor
    func set(_ isOn: Bool, _ model: AppModel) throws {
        #if DEBUG
            // A test run doesn't add itself to the login items or install the agents' command.
            if DebugRun.isOffline, toggle == .launchAtLogin || toggle == .agentAccess { return }
        #endif
        switch toggle {
        case .launchAtLogin: model.setLaunchAtLogin(isOn)
        case .liveTranscript: UserDefaults.standard.set(isOn, forKey: AppModel.showLiveTranscriptKey)
        case .recordCalls: model.recordCalls = isOn
        case .pauseWhenLocked: UserDefaults.standard.set(isOn, forKey: AppModel.pauseWhenLockedKey)
        case .agentAccess: try (isOn ? AgentAccess.install() : AgentAccess.uninstall())
        case nil: break
        }
    }
}

extension PaletteSetting.Switch {
    var section: SettingsSection {
        switch self {
        case .launchAtLogin, .liveTranscript, .recordCalls, .pauseWhenLocked: .general
        case .agentAccess: .agents
        }
    }
}

enum PaletteCommand: String, CaseIterable {
    case pause, forget, nameVoices, currentConversation, checkForUpdates

    @MainActor
    func title(_ model: AppModel) -> String {
        switch self {
        case .pause: model.status == .paused ? "Resume Listening" : "Pause Listening"
        case .forget: "Forget the Last…"
        case .nameVoices: "Name Voices"
        case .currentConversation: "Go to Current Conversation"
        case .checkForUpdates: "Check for Updates…"
        }
    }

    /// Every name it is found by.
    var names: String {
        switch self {
        case .pause: "Pause Listening Resume"
        case .forget: "Forget the Last"
        case .nameVoices: "Name Voices"
        case .currentConversation: "Go to Current Conversation"
        case .checkForUpdates: "Check for Updates"
        }
    }

    var symbol: String {
        switch self {
        case .pause: "pause"
        case .forget: "clock.arrow.circlepath"
        case .nameVoices: "person.wave.2"
        case .currentConversation: "waveform"
        case .checkForUpdates: "arrow.down.circle"
        }
    }

    var shortcut: String? { self == .currentConversation ? "⌘L" : nil }
}

/// What ⌘K again offers for a row.
enum PaletteAction: String {
    case playVoice, playClip, name, rename, merge, markMe, discard, open
    case copyLine, changeSpeaker, copyMarkdown, copyLink, export, openInBrowser, openInSettings

    var title: String {
        switch self {
        case .playVoice: "Play Voice"
        case .playClip: "Play Clip"
        case .name: "Name…"
        case .rename: "Rename…"
        case .merge: "Merge Into…"
        case .markMe: "Mark as Me"
        case .discard: "Discard Voice"
        case .open: "Open"
        case .copyLine: "Copy Line"
        case .changeSpeaker: "Change Speaker…"
        case .copyMarkdown: "Copy as Markdown"
        case .copyLink: "Copy Link"
        case .export: "Export…"
        case .openInBrowser: "Open in Browser"
        case .openInSettings: "Open in Settings"
        }
    }

    var symbol: String {
        switch self {
        case .playVoice, .playClip: "play.fill"
        case .name, .rename: "pencil"
        case .merge: "arrow.triangle.merge"
        case .markMe: "person.crop.circle.badge.checkmark"
        case .discard: "xmark"
        case .open: "arrow.up.forward"
        case .copyLine, .copyMarkdown: "doc.on.doc"
        case .changeSpeaker: "person.2"
        case .copyLink: "link"
        case .export: "square.and.arrow.down"
        case .openInBrowser: "safari"
        case .openInSettings: "gearshape"
        }
    }

    var shortcut: String? {
        switch self {
        case .playVoice, .playClip: "⌘Y"
        case .merge: "⇧⌘L"
        case .discard: "⌘⌫"
        default: nil
        }
    }
}

/// One row of ⌘K.
struct PaletteItem: Identifiable {
    /// A note from the notes server that isn't one of this Mac's.
    struct Shared {
        let id: String
        let title: String
        let faces: [FaceStack.Face]
        let date: Date
        /// Its people as search tokens, for narrowing to a person: see `SearchSource.token(name:)`.
        var people: Set<String> = []
    }

    enum Kind {
        /// The conversation going on now.
        case now(Library.Thread)
        case note(Library.Thread)
        case shared(Shared)
        case person(SpeakerProfile)
        /// Someone not named yet.
        case voice(SpeakerProfile)
        /// A line that was said, and the note it is in.
        case said(SearchResults.LineHit, in: SearchTarget)
        case setting(PaletteSetting)
        case command(PaletteCommand)
        case space(Route, name: String, symbol: String)
        /// A way to narrow the search, and what its row is called.
        case filter(PaletteFilter, title: String)
    }

    let kind: Kind
    var section: String
    /// A said line's note, shown as a heading over its lines.
    var group: (title: String, date: Date, more: Int)?
    /// The title with the match marked, when the search marked it.
    var marked: AttributedString?

    var id: String {
        switch kind {
        case .now(let thread), .note(let thread): "note-\(thread.id)"
        case .shared(let note): "shared-\(note.id)"
        case .person(let person), .voice(let person): "person-\(person.id.uuidString)"
        // By the line itself, not where it sits in the index, which shifts as lines are heard.
        case .said(let line, let target):
            line.focus.map { "said-\($0.segmentId.uuidString)-\($0.turnIndex)" }
                ?? "said-\(target.hashValue)-\(line.time.timeIntervalSince1970)-\(line.speakerName)-\(String(line.full.characters).hashValue)"
        case .setting(let setting): "setting-\(setting.id)"
        case .command(let command): "command-\(command.rawValue)"
        case .space(let route, _, _): "space-\(route.hashValue)"
        case .filter(let filter, _): "filter-\(filter)"
        }
    }

    var entry: PaletteList.Entry { PaletteList.Entry(id: id, section: section) }

    /// The speaker a Person menu item or ⌘Y would act on.
    var speakerId: UUID? {
        switch kind {
        case .person(let person), .voice(let person): person.id
        default: nil
        }
    }

    var thread: Library.Thread? {
        switch kind {
        case .now(let thread), .note(let thread): thread
        default: nil
        }
    }

    @MainActor
    func title(_ model: AppModel) -> String {
        switch kind {
        case .now(let thread), .note(let thread): thread.title
        case .shared(let note): note.title
        case .person(let person), .voice(let person): person.displayName
        case .said(let line, _): String(line.full.characters)
        case .setting(let setting): setting.title
        case .command(let command): command.title(model)
        case .space(_, let name, _): name
        case .filter(_, let title): title
        }
    }
}

/// Everything the instant tier can find, with its names ready for matching.
/// Built when the library changes, not on every keystroke.
struct PaletteIndex {
    struct Candidate {
        let item: PaletteItem
        let name: PaletteMatch.Name
        /// Its section's place in the fixed order, which breaks ties for the top hit.
        let rank: Int
        let recency: Date
    }

    static let limits = ["People": 5, "Notes": 6, "Settings": 4, "Commands": 4, "Spaces": 4]

    var candidates: [Candidate] = []

    mutating func add(_ item: PaletteItem, name: String, recency: Date = .distantPast) {
        candidates.append(
            Candidate(
                item: item, name: PaletteMatch.Name(name),
                rank: PaletteList.sections.firstIndex(of: item.section) ?? PaletteList.sections.count, recency: recency))
    }

    /// The rows for what was typed: the best of each section, and the one
    /// best row across them all. `include` narrows what can be found, and
    /// `limits` replaces the most each section shows.
    func match(
        _ text: String, where include: ((PaletteItem) -> Bool)? = nil, limits: [String: Int] = [:]
    ) -> (top: PaletteItem?, rows: [PaletteItem]) {
        let typed = PaletteMatch.words(text)
        var hits: [(candidate: Candidate, score: Int)] = []
        for candidate in candidates {
            guard let score = PaletteMatch.score(typed, in: candidate.name), include?(candidate.item) ?? true else { continue }
            hits.append((candidate, score))
        }
        hits.sort { ($0.score, $0.candidate.recency) > ($1.score, $1.candidate.recency) }
        var counts: [String: Int] = [:]
        var rows: [PaletteItem] = []
        for hit in hits {
            let section = hit.candidate.item.section
            guard counts[section, default: 0] < limits[section] ?? Self.limits[section, default: 4] else { continue }
            counts[section, default: 0] += 1
            rows.append(hit.candidate.item)
        }
        // The best match; between equals, the earlier section, then the more recent.
        let top = hits.min { a, b in
            if a.score != b.score { return a.score > b.score }
            if a.candidate.rank != b.candidate.rank { return a.candidate.rank < b.candidate.rank }
            return a.candidate.recency > b.candidate.recency
        }
        return (top?.candidate.item, rows)
    }

    /// People for a chip, by the part of their name typed after "@": with
    /// nothing typed, the named ones last heard first.
    func people(matching text: String, excluding taken: Set<UUID>, limit: Int = 30) -> [PaletteItem] {
        let typed = PaletteMatch.words(text)
        var hits: [(candidate: Candidate, score: Int)] = []
        for candidate in candidates where candidate.item.section == "People" {
            guard let id = candidate.item.speakerId, !taken.contains(id) else { continue }
            if typed.isEmpty {
                if case .person = candidate.item.kind { hits.append((candidate, 0)) }
            } else if let score = PaletteMatch.score(typed, in: candidate.name) {
                hits.append((candidate, score))
            }
        }
        hits.sort { ($0.score, $0.candidate.recency) > ($1.score, $1.candidate.recency) }
        return hits.prefix(limit).map(\.candidate.item)
    }

    /// One section's rows that `include` lets through, newest first.
    func recent(in section: String, limit: Int, where include: (PaletteItem) -> Bool) -> [PaletteItem] {
        candidates.filter { $0.item.section == section && include($0.item) }
            .sorted { $0.recency > $1.recency }
            .prefix(limit)
            .map(\.item)
    }
}

extension AppModel {
    /// "Listening", and whether anything is being heard, for the sidebar and the palette.
    var statusLine: (text: String, isLive: Bool) {
        switch status {
        case .listening, .hearingSpeech: ("Listening", true)
        case .onCall(let title): ("Recording \(title) call", true)
        case .paused: (pausedStatus.title, false)
        case .loadingModels: ("Loading models", false)
        case .needsMicrophoneAccess: ("No microphone access", false)
        case .failed: ("Couldn't start", false)
        }
    }
}

extension Palette {
    // MARK: - What is listed

    static func index(_ model: AppModel) -> PaletteIndex {
        let library = model.library
        var index = PaletteIndex()
        for person in model.activeSpeakers where person.number != nil {
            let heard = library.people[person.id]?.lastHeard ?? person.lastSeen
            if person.name != nil || person.isMe {
                index.add(PaletteItem(kind: .person(person), section: "People"), name: person.displayName, recency: heard)
            } else if (library.people[person.id]?.seconds ?? person.speechSeconds) > 0 {
                index.add(PaletteItem(kind: .voice(person), section: "People"), name: person.displayName, recency: heard)
            }
        }
        for thread in library.threads where !thread.isUnsorted {
            index.add(
                PaletteItem(kind: thread.isLive ? .now(thread) : .note(thread), section: "Notes"), name: thread.title,
                recency: thread.lastTalked)
        }
        for note in shared(model).values {
            index.add(PaletteItem(kind: .shared(note), section: "Notes"), name: note.title, recency: note.date)
        }
        for setting in PaletteSetting.all {
            index.add(PaletteItem(kind: .setting(setting), section: "Settings"), name: setting.title)
        }
        for command in PaletteCommand.allCases {
            index.add(PaletteItem(kind: .command(command), section: "Commands"), name: command.names)
        }
        index.add(PaletteItem(kind: .space(.space, name: "My notes", symbol: "lock"), section: "Spaces"), name: "My notes")
        for space in model.sharing.me?.spaces ?? [] {
            index.add(
                PaletteItem(kind: .space(.sharedSpace(space.id, folder: nil), name: space.name, symbol: "person.2"), section: "Spaces"),
                name: space.name)
            for folder in space.folders {
                index.add(
                    PaletteItem(
                        kind: .space(.sharedSpace(space.id, folder: folder.id), name: folder.name, symbol: "folder"),
                        section: "Spaces"),
                    name: folder.name)
            }
        }
        return index
    }

    /// Notes from the workspace that aren't this Mac's own.
    static func shared(_ model: AppModel) -> [String: PaletteItem.Shared] {
        let mine = Set(model.sharing.published.values.map(\.id))
        var notes: [String: PaletteItem.Shared] = [:]
        for note in model.sharing.copies.values where !mine.contains(note.id) {
            let faces = note.people.filter { $0.handle.hasPrefix("S") }.map {
                FaceStack.Face(color: Color(nsColor: .systemGray), initial: String($0.name.prefix(1)).uppercased())
            }
            let people = note.people.filter { $0.handle.hasPrefix("S") }.map { SearchSource.token(name: $0.fullName ?? $0.name) }
            notes[note.id] = PaletteItem.Shared(
                id: note.id, title: note.title, faces: faces, date: note.startedAt, people: Set(people))
        }
        return notes
    }

    /// With nothing typed: the conversation going on, up to three voices
    /// from the last day that have no name, and the five notes last opened.
    static func emptyRows(_ model: AppModel, now: Date = Date()) -> [PaletteItem] {
        let library = model.library
        var rows: [PaletteItem] = []
        if let live = library.live { rows.append(PaletteItem(kind: .now(live), section: "Now")) }
        let day = now.addingTimeInterval(-24 * 60 * 60)
        rows += unnamed(model, library)
            .filter { (library.people[$0.id]?.lastHeard ?? $0.lastSeen) >= day }
            .prefix(3)
            .map { PaletteItem(kind: .voice($0), section: "Not named yet") }

        let shared = shared(model)
        var recent: [PaletteItem] = model.opens.opens.compactMap { open in
            switch OpensLog.target(open.key) {
            case .note(let id):
                guard let thread = library.thread(id), !thread.isLive else { return nil }
                return PaletteItem(kind: .note(thread), section: "Recent")
            case .shared(let id):
                return shared[id].map { PaletteItem(kind: .shared($0), section: "Recent") }
            default:
                return nil
            }
        }
        // Until five have been opened, the latest notes fill the rest.
        if recent.count < 5 {
            let listed = Set(recent.map(\.id))
            recent += library.threads.lazy
                .filter { !$0.isUnsorted && !$0.isLive }
                .map { PaletteItem(kind: .note($0), section: "Recent") }
                .filter { !listed.contains($0.id) }
                .prefix(5 - recent.count)
        }
        return rows + recent.prefix(5)
    }

    /// The slow tier's answer as rows: notes whose text matched, then the
    /// lines that were said, under their notes.
    static func rows(_ results: SearchResults, _ model: AppModel) -> [PaletteItem] {
        let library = model.library
        let shared = shared(model)
        func note(_ target: SearchTarget) -> PaletteItem.Kind? {
            switch target {
            case .note(let id): library.thread(id).map { $0.isLive ? .now($0) : .note($0) }
            case .shared(let id): shared[id].map { .shared($0) }
            case .person: nil
            }
        }
        var rows: [PaletteItem] = results.notes.compactMap { hit in
            guard case .note(let id) = hit.target, id == Library.unsortedId else {
                return note(hit.target).map { PaletteItem(kind: $0, section: "Notes", marked: hit.title) }
            }
            return nil
        }
        for group in results.said {
            for line in group.lines {
                rows.append(
                    PaletteItem(
                        kind: .said(line, in: group.target), section: "Said",
                        group: (group.title, group.date, group.more), marked: line.text))
            }
        }
        return rows
    }

    // MARK: - Actions

    func actions(for item: PaletteItem) -> [PaletteAction] {
        guard let model else { return [] }
        switch item.kind {
        case .now(let thread), .note(let thread):
            let canLink = model.sharing.isSignedIn && !thread.isUnsorted
            return [.copyMarkdown] + (canLink ? [.copyLink] : []) + [.export] + (canLink ? [.openInBrowser] : [])
        case .shared:
            return [.open, .openInBrowser]
        case .person(let person):
            return [.playVoice, .rename, .merge] + (person.isMe ? [] : [.markMe, .discard])
        case .voice:
            return [.playVoice, .merge, .discard, .open]
        case .said(let line, let target):
            guard line.focus != nil, case .note = target else { return [.copyLine] }
            return [.playClip, .copyLine, .changeSpeaker]
        case .setting:
            return [.openInSettings]
        case .command, .space, .filter:
            return []
        }
    }

    /// A line to play for a row: a person's sample, or the line that was said.
    func clip(for item: PaletteItem) -> (line: Library.Line, limit: TimeInterval?)? {
        switch item.kind {
        case .person(let person), .voice(let person):
            return sample(person.id).map { ($0, Library.sampleSeconds) }
        case .said(let hit, .note(let id)):
            guard let focus = hit.focus,
                let line = model?.library.thread(id)?.lines.first(where: {
                    $0.segmentId == focus.segmentId && $0.turnIndex == focus.turnIndex
                })
            else { return nil }
            return (line, nil)
        default:
            return nil
        }
    }

    // MARK: - Return

    /// The word beside ↩ when Return does something other than open the row.
    func verb(for item: PaletteItem) -> String? {
        guard let model else { return nil }
        switch item.kind {
        case .voice: return "Name"
        case .filter: return "Filter"
        case .setting(let setting): return setting.isOn(model).map { $0 ? "Turn Off" : "Turn On" }
        default: return nil
        }
    }

    /// What Return does on a row. `keepsOpen` is ⌘Return, which opens the
    /// row's page behind the palette.
    func run(_ item: PaletteItem, keepsOpen: Bool = false) {
        guard let model else { return }
        let window = MainWindowController.shared
        func leave() { if !keepsOpen { close() } }
        switch item.kind {
        case .now(let thread), .note(let thread):
            leave()
            window.open(.note(thread.id), focus: nil)
        case .shared(let note):
            leave()
            window.open(.shared(note.id), focus: nil)
        case .person(let person):
            leave()
            window.open(.person(person.id), focus: nil)
        case .voice(let voice):
            openNaming(at: voice.id)
        case .said(let line, let target):
            leave()
            window.open(target, focus: line.focus)
        case .setting(let setting):
            if let isOn = setting.isOn(model) {
                // A switch that couldn't be flipped says why, as its page of Settings does.
                do { try setting.set(!isOn, model) } catch { show("\(error)") }
                settingsChanged += 1
            } else {
                leave()
                window.openSettings(setting.section)
            }
        case .command(let command):
            switch command {
            case .pause:
                model.togglePause()
                close()
            case .forget:
                push(.forget)
            case .nameVoices:
                openNaming()
            case .currentConversation:
                guard let live = model.library.live else { return }
                close()
                window.open(.note(live.id), focus: nil)
            case .checkForUpdates:
                close()
                AppUpdater.shared.checkForUpdates()
            }
        case .space(let route, _, _):
            leave()
            window.select(route)
        case .filter(let filter, _):
            choose(filter)
        }
    }

    /// Does one of a row's actions and lands where the plan says: playing
    /// stays in the step, a change goes back to the results, and anything
    /// that leaves the window closes the palette.
    func perform(_ action: PaletteAction, on item: PaletteItem) {
        guard let model else { return }
        let window = MainWindowController.shared
        switch action {
        case .playVoice, .playClip:
            guard let clip = clip(for: item) else { return }
            model.togglePlay(clip.line, limit: clip.limit)
        case .name:
            if let id = item.speakerId { openNaming(at: id) }
        case .rename:
            if let id = item.speakerId { push(.rename(id)) }
        case .merge:
            if let id = item.speakerId { push(.merge(id)) }
        case .markMe:
            if let id = item.speakerId { model.setMe(id, true) }
            finish()
        case .discard:
            if let id = item.speakerId { model.setDiscarded(id, true) }
            finish()
        case .open:
            // Return on a voice names it, so its Open is the one way to its page.
            if case .voice(let voice) = item.kind {
                close()
                window.open(.person(voice.id), focus: nil)
            } else {
                run(item)
            }
        case .copyLine:
            copy(item.title(model))
            finish()
        case .changeSpeaker:
            // The step's preview stays on this line, also when it was right-clicked.
            if case .said(let line, _) = item.kind, let focus = line.focus {
                keep(item)
                push(.speaker(focus))
            }
        case .copyMarkdown:
            guard let thread = item.thread else { return }
            NoteDocument(thread: thread, model: model, includesTranscript: Self.includesTranscript).copy()
            show("Copied")
            finish()
        case .copyLink:
            guard let thread = item.thread else { return }
            let access: Sharing.LinkAccess = model.sharing.published[thread.id]?.spaceId != nil ? .space : .signedIn
            let before = NSPasteboard.general.changeCount
            Task {
                await model.sharing.copyLink(thread, access: access, transcript: Self.includesTranscript)
                // Only said once the link is really on the pasteboard.
                if NSPasteboard.general.changeCount != before { show("Copied") }
            }
            finish()
        case .export:
            guard let thread = item.thread else { return }
            let document = NoteDocument(thread: thread, model: model, includesTranscript: Self.includesTranscript)
            close()
            document.export(from: window.window)
        case .openInBrowser:
            close()
            switch item.kind {
            case .shared(let note): NSWorkspace.shared.open(NotesServer.url("/notes/\(note.id)"))
            default: if let thread = item.thread { Task { await model.sharing.openInBrowser(thread) } }
            }
        case .openInSettings:
            guard case .setting(let setting) = item.kind else { return }
            close()
            window.openSettings(setting.section)
        }
    }

    /// The Share menu's "Include Transcript" choice.
    private static var includesTranscript: Bool { UserDefaults.standard.object(forKey: "sharesTranscript") as? Bool ?? true }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        show("Copied")
    }
}
