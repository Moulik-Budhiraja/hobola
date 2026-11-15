import SwiftUI

/// A note: its title, when, who was there, then the note or its transcript.
/// Its owner can move it and share links.
struct NoteScreen: View {
    let id: String
    /// When the transcript line a search result opened started. The note
    /// opens on its transcript, at that line, with it marked.
    let focus: Date?

    @Environment(Library.self) private var library
    @Environment(Navigation.self) private var navigation
    @State private var showsTranscript: Bool
    @State private var hasScrolled = false
    @State private var moving = false

    init(id: String, focus: Date? = nil) {
        self.id = id
        self.focus = focus
        _showsTranscript = State(initialValue: focus != nil)
    }

    var body: some View {
        Group {
            if let note = library.notes[id] {
                page(note)
            } else if library.failed.contains(.note(id)) {
                LoadFailed { await library.loadNote(id, announce: true) }
            } else {
                ProgressView()
            }
        }
        // While it loads or after it failed, the page is the app's grey too.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
        .navigationBarTitleDisplayMode(.inline)
        // The copy on disk, before the first frame.
        .onAppear { library.restoreNote(id) }
        .task {
            await library.loadNote(id)
        }
    }

    private func page(_ note: SharedNote) -> some View {
        let mine = note.ownerId == library.me?.user.id
        let target = focus.flatMap { TranscriptView.line(startedAt: $0, in: note) }
        // Before the Mac has written the note, there's only the transcript to show.
        let hasNote = !note.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Label {
                        Text(location(note, mine: mine))
                    } icon: {
                        Image(systemName: placeIcon(note))
                    }
                    .font(Theme.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                    Text(note.title)
                        .font(Theme.noteTitle)
                        .textSelection(.enabled)
                        .padding(.top, 8)
                    Text("\(Format.dayAndTime(note.startedAt)) · \(Format.duration(TimeInterval(note.durationSeconds)))")
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                    PeopleRow(note: note)
                        .padding(.top, 12)

                    if hasNote, !note.transcript.isEmpty {
                        HStack(spacing: 20) {
                            ForEach([false, true], id: \.self) { transcript in
                                Button(transcript ? "Transcript" : "Note") { showsTranscript = transcript }
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(showsTranscript == transcript ? .primary : .secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .padding(.top, 28)
                    }

                    Group {
                        if showsTranscript || !hasNote, !note.transcript.isEmpty {
                            TranscriptView(note: note, focus: target)
                        } else {
                            NoteMarkdown(markdown: note.body) { Self.resolve($0, in: note) }
                                // A link to another note opens it here. The rest go to Safari.
                                .environment(\.openURL, OpenURLAction { url in
                                    guard case .note(let linked) = AppLink(url) else { return .systemAction }
                                    if linked != id { navigation.open(.note(linked)) }
                                    return .handled
                                })
                        }
                    }
                    .padding(.top, 24)
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 48)
            }
            .task(id: target) {
                guard let target, !hasScrolled else { return }
                // Once the transcript has been laid out.
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                hasScrolled = true
                withAnimation(.snappy) { proxy.scrollTo(target, anchor: .center) }
            }
        }
        .refreshable { await library.loadNote(id, announce: true) }
        .background(Theme.background)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if mine, note.unsorted != true {
                    Button {
                        moving = true
                    } label: {
                        Image(systemName: placeIcon(note))
                    }
                    .accessibilityLabel("Move")
                }
                // "Not sorted yet" keeps changing, so it can't be moved or shared.
                ShareMenu(note: note, mine: mine, canLink: note.unsorted != true)
            }
        }
        .sheet(isPresented: $moving) {
            MoveSheet(noteId: note.id, place: Place(spaceId: note.spaceId, folderId: note.folderId))
        }
    }

    /// "My notes", or "Proletic / Design" and whose note it is.
    private func location(_ note: SharedNote, mine: Bool) -> String {
        var place = "My notes"
        if let spaceId = note.spaceId {
            place = library.space(spaceId)?.path(to: note.folderId) ?? note.spaceName ?? "Space"
        }
        return mine ? place : "\(place) · \(note.ownerName)"
    }

    private func placeIcon(_ note: SharedNote) -> String {
        guard let spaceId = note.spaceId else { return "lock" }
        guard let folderId = note.folderId else { return "person.2" }
        let folder = library.space(spaceId)?.folders.first { $0.id == folderId }
        return folder?.restricted == true ? "lock" : "folder"
    }

    /// `@S2` handles become the person's name: their account's name once
    /// linked, otherwise what the owner called them.
    static func resolve(_ text: String, in note: SharedNote) -> String {
        guard let regex = try? NSRegularExpression(pattern: "@(S\\d+|U-[0-9a-f]{4})") else { return text }
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result), let handleRange = Range(match.range(at: 1), in: text) else { continue }
            let handle = String(text[handleRange])
            result.replaceSubrange(range, with: note.person(handle)?.name ?? "someone")
        }
        return result
    }
}

/// Who was there. People not linked to an account show the name the owner
/// gave them, and anyone reading can say that person is them.
private struct PeopleRow: View {
    let note: SharedNote

    @Environment(Library.self) private var library

    var body: some View {
        let shown = note.people
            .filter { $0.isOwner || $0.handle.hasPrefix("S") }
            .sorted { !$0.isOwner && $1.isOwner }
        let viewerId = library.me?.user.id
        let viewerIsIn = note.people.contains { $0.memberId == viewerId }
        FlowLayout(spacing: 16, lineSpacing: 8) {
            ForEach(shown, id: \.handle) { person in
                let linked = person.memberId != nil
                HStack(spacing: 6) {
                    Face(
                        name: person.name, color: Theme.color(handle: person.handle, isOwner: person.isOwner),
                        size: 20, filled: linked, photo: ContactsBook.shared.photo(for: person))
                    Text(linked ? person.name : person.name + "?")
                        .foregroundStyle(linked ? .primary : .secondary)
                    if viewerId != nil, !viewerIsIn, !linked, !person.isOwner {
                        Button("That's me") { Task { await library.claim(person.handle, in: note.id, true) } }
                            .foregroundStyle(Theme.live)
                    }
                    if person.linkedBy == "claim", person.memberId == viewerId {
                        Button("Not me") { Task { await library.claim(person.handle, in: note.id, false) } }
                            .foregroundStyle(.secondary)
                    }
                }
                .font(Theme.subheadline)
                .buttonStyle(.plain)
            }
        }
        // Pictures come from the phone's contacts, asked for the first time
        // a note has someone besides the owner, also once a newer copy adds them.
        .onChange(of: shown.contains { !$0.isOwner }, initial: true) { _, hasOthers in
            if hasOthers { ContactsBook.shared.requestAccess() }
        }
    }
}

/// Every conversation in the note, each person's run of lines under their name.
private struct TranscriptView: View {
    let note: SharedNote
    /// The line a search result opened, which is marked.
    var focus: LineID?

    /// A line by where it is: which conversation, and which line of it.
    struct LineID: Hashable {
        let conversation: Int
        let line: Int
    }

    /// The line that started at this time, give or take a second.
    static func line(startedAt date: Date, in note: SharedNote) -> LineID? {
        var best: (id: LineID, off: TimeInterval)?
        for (conversationIndex, conversation) in note.transcript.enumerated() {
            for (lineIndex, line) in conversation.lines.enumerated() {
                let off = abs(line.start.timeIntervalSince(date))
                if off < best?.off ?? 1 { best = (LineID(conversation: conversationIndex, line: lineIndex), off) }
            }
        }
        return best?.id
    }

    var body: some View {
        // Scrolling to a line needs it laid out, which a lazy stack leaves
        // until it's nearly on screen.
        if focus != nil {
            VStack(alignment: .leading, spacing: 32) { conversations }
        } else {
            LazyVStack(alignment: .leading, spacing: 32) { conversations }
        }
    }

    private var conversations: some View {
        ForEach(Array(note.transcript.enumerated()), id: \.offset) { index, conversation in
            VStack(alignment: .leading, spacing: 12) {
                Text("\(Format.dayAndTime(conversation.start)) · \(Format.minutes(max(conversation.end.timeIntervalSince(conversation.start), 60)))")
                    .font(Theme.footnoteBold)
                    .foregroundStyle(.secondary)
                ForEach(Array(runs(conversation).enumerated()), id: \.offset) { _, run in
                    let person = note.person(run.speaker)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person?.name ?? "Unknown")
                            .font(Theme.footnoteBold)
                            .foregroundStyle(color(person))
                        ForEach(run.lines, id: \.index) { item in
                            let id = LineID(conversation: index, line: item.index)
                            Text(item.line.text)
                                .font(Theme.body)
                                .foregroundStyle(item.line.aside ? .secondary : .primary)
                                .textSelection(.enabled)
                                .padding(.horizontal, 4)
                                .background(id == focus ? Theme.highlight : .clear, in: RoundedRectangle(cornerRadius: 4))
                                .padding(.horizontal, -4)
                                .id(id)
                        }
                    }
                }
            }
        }
    }

    private func color(_ person: SharedNote.Person?) -> Color {
        guard let person, !person.isOwner, person.handle.hasPrefix("S") else { return .secondary }
        return Theme.color(handle: person.handle)
    }

    /// One person's lines in a row, each with its place in the conversation.
    private typealias Run = (speaker: String?, lines: [(index: Int, line: SharedNote.Line)])

    private func runs(_ conversation: SharedNote.Conversation) -> [Run] {
        var runs: [Run] = []
        for (index, line) in conversation.lines.enumerated() {
            if let last = runs.last, last.speaker == line.speaker {
                runs[runs.count - 1].lines.append((index, line))
            } else {
                runs.append((line.speaker, [(index, line)]))
            }
        }
        return runs
    }
}

// MARK: - Sharing

let accessLabels: [(access: String, label: String)] = [
    ("space", "People Who Can See It"),
    ("signedIn", "Anyone at proletic.co"),
    ("public", "Anyone with the Link"),
]

/// Whether the link shows the transcript, then who it's for. Choosing one copies it.
struct CopyLinkMenu: View {
    let noteId: String
    let inSpace: Bool

    @Environment(Library.self) private var library
    @AppStorage("linkTranscript") private var transcript = true

    var body: some View {
        Toggle("Include Transcript", isOn: $transcript)
        Section("Copy Link For") {
            ForEach(accessLabels.filter { inSpace || $0.access != "space" }, id: \.access) { item in
                Button(item.label, systemImage: item.access == "space" ? "lock" : "link") {
                    Task { await library.copyLink(noteId, access: item.access, transcript: transcript) }
                }
            }
        }
    }
}

/// The note's text as Markdown, to copy or hand to the share sheet, for
/// anyone reading it. Its owner can also copy a link with the access chosen,
/// and see or turn off the links already made.
private struct ShareMenu: View {
    let note: SharedNote
    let mine: Bool
    /// Whether its owner can make links to it.
    let canLink: Bool

    @Environment(Library.self) private var library
    @AppStorage("linkTranscript") private var transcript = true

    var body: some View {
        let noteId = note.id
        let live = mine ? (library.links[noteId] ?? []).filter { $0.revokedAt == nil } : []
        let markdown = NoteExport.markdown(note, includesTranscript: transcript)
        Menu {
            if mine, canLink {
                CopyLinkMenu(noteId: noteId, inSpace: note.spaceId != nil)
            } else {
                if !note.transcript.isEmpty {
                    Toggle("Include Transcript", isOn: $transcript)
                }
                if !mine {
                    Button("Copy Link", systemImage: "link") {
                        library.copy(NotesServer.url("/notes/\(noteId)").absoluteString, "Link copied")
                    }
                }
            }
            if !live.isEmpty {
                Section("Links That Work Now") {
                    ForEach(live) { link in
                        Menu(label(link)) {
                            Button("Copy", systemImage: "doc.on.doc") {
                                library.copy(NotesServer.url("/s/\(link.id)").absoluteString, "Link copied")
                            }
                            Button("Turn Off", systemImage: "xmark", role: .destructive) {
                                Task { await library.revokeLink(link.id, of: noteId) }
                            }
                        }
                    }
                }
            }
            Section {
                Button("Copy as Markdown", systemImage: "doc.on.doc") {
                    library.copy(markdown)
                }
                ShareLink(item: markdown, subject: Text(note.title), preview: SharePreview(note.title)) {
                    Label("Share…", systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .accessibilityLabel("Share")
        // Whose note it is isn't known until the account has loaded.
        .task(id: mine) {
            if mine { await library.loadLinks(noteId) }
        }
    }

    private func label(_ link: ServerLink) -> String {
        let name = accessLabels.first { $0.access == link.access }?.label ?? link.access
        return link.transcript ? name : "\(name) · no transcript"
    }
}

// MARK: - Moving

/// My notes, every space and folder, searchable. Choosing one moves the note there.
struct MoveSheet: View {
    let noteId: String
    let place: Place

    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var newFolderSpace: ServerSpace?
    @State private var folderName = ""

    private struct Option: Identifiable {
        let id: String
        let label: String
        let icon: String
        let depth: Int
        let place: Place
        let count: Int?
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(options) { option in
                    Button {
                        choose(option.place)
                    } label: {
                        HStack {
                            Label(option.label, systemImage: option.icon)
                                .padding(.leading, CGFloat(option.depth) * 16)
                            Spacer()
                            if option.place == place {
                                Image(systemName: "checkmark").foregroundStyle(Theme.live)
                            } else if let count = option.count, count > 0 {
                                Text("\(count)").foregroundStyle(.secondary).monospacedDigit()
                            }
                        }
                    }
                    .tint(.primary)
                }
                if options.isEmpty {
                    Text("No matches").foregroundStyle(.secondary)
                }
                if !library.spaces.isEmpty {
                    Section {
                        ForEach(library.spaces) { space in
                            Button(library.spaces.count > 1 ? "New Folder in \(space.name)" : "New Folder", systemImage: "folder.badge.plus") {
                                folderName = query
                                newFolderSpace = space
                            }
                        }
                    }
                }
            }
            .labelStyle(.plainIcon)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("Move To")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .alert("New Folder", isPresented: Binding(get: { newFolderSpace != nil }, set: { if !$0 { newFolderSpace = nil } })) {
                TextField("Name", text: $folderName)
                Button("Cancel", role: .cancel) {}
                Button("Create") { createFolder() }
            }
        }
    }

    private var options: [Option] {
        var all = [Option(id: "mine", label: "My notes", icon: "lock", depth: 0, place: Place(), count: nil)]
        for space in library.spaces {
            all.append(Option(
                id: space.id, label: space.name, icon: "person.2", depth: 0,
                place: Place(spaceId: space.id), count: space.noteCount))
            for item in space.folderTree {
                all.append(Option(
                    id: item.folder.id, label: item.folder.name,
                    icon: item.folder.restricted == true ? "lock" : "folder", depth: item.depth + 1,
                    place: Place(spaceId: space.id, folderId: item.folder.id), count: item.folder.noteCount))
            }
        }
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return all }
        return all
            .filter { option in words.allSatisfy { option.label.lowercased().contains($0) } }
            .map { Option(id: $0.id, label: $0.label, icon: $0.icon, depth: 0, place: $0.place, count: $0.count) }
    }

    private func choose(_ destination: Place) {
        dismiss()
        guard destination != place else { return }
        Task { await library.move(noteId, to: destination) }
    }

    private func createFolder() {
        let name = folderName.trimmingCharacters(in: .whitespaces)
        guard let space = newFolderSpace, !name.isEmpty else { return }
        dismiss()
        Task {
            if let folderId = await library.createFolder(in: space.id, parentId: nil, named: name) {
                await library.move(noteId, to: Place(spaceId: space.id, folderId: folderId))
            }
        }
    }
}

// MARK: - Layout

/// Lays views out in rows, wrapping to the next row when one is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 8
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(for: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.reduce(0) { $0 + $1.height } + lineSpacing * CGFloat(max(rows.count - 1, 0))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: .unspecified)
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(for width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            if !current.indices.isEmpty, current.width + spacing + size.width > width {
                rows.append(current)
                current = Row()
            }
            current.width += (current.indices.isEmpty ? 0 : spacing) + size.width
            current.height = max(current.height, size.height)
            current.indices.append(index)
        }
        if !current.indices.isEmpty { rows.append(current) }
        return rows
    }
}
