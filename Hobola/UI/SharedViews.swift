import SwiftUI

/// A space or folder on the notes server, laid out like My notes: its name
/// and counts, its folders, then its notes by day.
struct SharedSpaceView: View {
    let model: AppModel
    let spaceId: String
    let folderId: String?

    @Environment(Navigation.self) private var navigation
    @State private var notes: [SharedNoteSummary]?
    @State private var error: String?
    @State private var isRenaming = false
    @State private var newName = ""
    @State private var isAddingFolder = false
    @State private var folderName = ""
    @FocusState private var focus: Field?

    private enum Field { case rename, folder }

    var body: some View {
        let sharing = model.sharing
        let space = sharing.space(spaceId)
        let folder = folderId.flatMap { id in space?.folders.first { $0.id == id } }
        let folders = space?.children(of: folderId) ?? []
        // Your own notes go where you last moved them, before the list reloads.
        let moved = Dictionary(sharing.published.values.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let placed = (notes ?? []).compactMap { note -> (SharedNoteSummary, String?)? in
            let entry = moved[note.id]
            guard (entry?.spaceId ?? note.spaceId) == spaceId else { return nil }
            return (note, entry.map(\.folderId) ?? note.folderId)
        }
        // The space shows every note in it, and a folder the folders inside it
        // too, each saying which folder it's in.
        let inside = placed.filter { space?.isInside($0.1, folderId) ?? ($0.1 == folderId) }
        let shown = inside.map(\.0)
        let folderOf = Dictionary(inside.map { ($0.0.id, $0.1) }, uniquingKeysWith: { first, _ in first })
        let people = Set(shown.flatMap(\.people)).count
        Page(centered: true) {
            VStack(spacing: 8) {
                Group {
                    if let folder {
                        FolderSymbol(restricted: folder.restricted == true, weight: .semibold)
                    } else {
                        Image(systemName: "person.2").font(.system(size: 13, weight: .semibold))
                    }
                }
                    .frame(width: 32, height: 32)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
                if let folder, let space {
                    Text(space.path(to: folder.parentId))
                        .font(Theme.body)
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                }
                Group {
                    if isRenaming {
                        TextField("Name", text: $newName)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.center)
                            .focused($focus, equals: .rename)
                            .onSubmit { rename(folder: folder) }
                            .onExitCommand { isRenaming = false }
                    } else {
                        Text(folder?.name ?? space?.name ?? "Space")
                    }
                }
                .font(Theme.pageTitle)
                .tracking(-0.68)
                .padding(.top, folder == nil ? 8 : 0)
                HStack(spacing: 12) {
                    Label("\(shown.count) \(shown.count == 1 ? "note" : "notes")", systemImage: "note.text")
                    Label("\(people) \(people == 1 ? "person" : "people")", systemImage: "person.2")
                    Label(
                        folders.isEmpty ? "No folders" : "\(folders.count) \(folders.count == 1 ? "folder" : "folders")",
                        systemImage: "folder")
                }
                .font(Theme.body)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 48)

            if !folders.isEmpty || isAddingFolder {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Folders")
                        .font(Theme.headline)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)
                    if isAddingFolder {
                        HStack(spacing: 12) {
                            FolderSymbol(restricted: false)
                                .foregroundStyle(.secondary)
                                .frame(width: 32, height: 32)
                                .background(Theme.fill, in: Circle())
                            TextField("Folder name", text: $folderName)
                                .textFieldStyle(.plain)
                                .font(Theme.headline)
                                .focused($focus, equals: .folder)
                                .onSubmit(createFolder)
                                .onExitCommand { isAddingFolder = false }
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 52)
                    }
                    ForEach(folders) { child in
                        FolderRow(
                            name: child.name, restricted: child.restricted == true, count: child.noteCount ?? 0
                        ) {
                            navigation.push(.sharedSpace(spaceId, folder: child.id))
                        }
                    }
                }
                .padding(.top, 48)
            }

            Group {
                if notes != nil {
                    SharedNoteList(model: model, notes: shown) { note in
                        guard let id = folderOf[note.id] ?? nil, id != folderId else { return nil }
                        return space?.folders.first { $0.id == id }
                    }
                } else if let error {
                    Text(error).font(Theme.body).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.top, folders.isEmpty && !isAddingFolder ? 48 : 32)
        }
        .overlay(alignment: .topTrailing) {
            if let space {
                SpaceToolbar(
                    model: model, space: space, folder: folder,
                    onNewFolder: {
                        folderName = ""
                        isAddingFolder = true
                        focus = .folder
                    },
                    onRename: {
                        newName = folder?.name ?? space.name
                        isRenaming = true
                        focus = .rename
                    }
                )
                .frame(height: 52)
                .padding(.trailing, 24)
            }
        }
        .task(id: "\(spaceId)/\(folderId ?? "")") { await load() }
        .onChange(of: sharing.published) { Task { await load() } }
    }
}

extension SharedSpaceView {
    fileprivate func rename(folder: ServerFolder?) {
        isRenaming = false
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let sharing = model.sharing
        let spaceId = spaceId
        Task {
            do {
                if let folder {
                    try await sharing.renameFolder(folder.id, to: name)
                } else {
                    try await sharing.renameSpace(spaceId, to: name)
                }
            } catch {
                showFailure(error)
            }
        }
    }

    fileprivate func createFolder() {
        isAddingFolder = false
        let name = folderName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let sharing = model.sharing
        let spaceId = spaceId
        let parentId = folderId
        Task {
            do {
                _ = try await sharing.createFolder(in: spaceId, parentId: parentId, named: name)
            } catch {
                showFailure(error)
            }
        }
    }

    fileprivate func load() async {
        do {
            notes = try await model.sharing.notes(inSpace: spaceId)
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private struct FolderRow: View {
    let name: String
    let restricted: Bool
    var count = 0
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                FolderSymbol(restricted: restricted)
                    .foregroundStyle(.secondary)
                    .frame(width: 32, height: 32)
                    .background(Theme.fill, in: Circle())
                Text(name)
                    .font(Theme.headline)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(Theme.body)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 52)
            .background(isHovering ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

private struct SharedNoteList: View {
    let model: AppModel
    let notes: [SharedNoteSummary]
    /// The folder a note is in, when it's not the one being shown.
    let folder: (SharedNoteSummary) -> ServerFolder?

    var body: some View {
        let days = Dictionary(grouping: notes) { Calendar.current.startOfDay(for: $0.startedAt) }
        VStack(alignment: .leading, spacing: 24) {
            if notes.isEmpty {
                Text("No notes yet")
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
            }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                VStack(alignment: .leading, spacing: 4) {
                    Text(Format.day(day))
                        .font(Theme.headline)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)
                    ForEach(days[day] ?? []) { note in
                        SharedNoteRow(model: model, note: note, folder: folder(note))
                    }
                }
            }
        }
    }
}

/// A row like My notes' rows: who was there, the title, and when.
private struct SharedNoteRow: View {
    let model: AppModel
    let note: SharedNoteSummary
    let folder: ServerFolder?

    @Environment(Navigation.self) private var navigation
    @State private var isHovering = false
    @State private var openMenus = 0

    var body: some View {
        let mine = note.ownerId == model.sharing.me?.user.id
        let threadId = mine ? model.sharing.published.first(where: { $0.value.id == note.id })?.key : nil
        let thread = threadId.flatMap { model.library.thread($0) }
        let showsControls = isHovering || openMenus > 0
        Button {
            // Your own notes open as they are on this Mac, with their audio.
            if let thread {
                navigation.push(.note(thread.id))
            } else {
                navigation.push(.sharedNote(note.id))
            }
        } label: {
            HStack(spacing: 12) {
                icon(thread)
                VStack(alignment: .leading, spacing: 2) {
                    Text(note.title)
                        .font(Theme.headline)
                    Text(subtitle(mine: mine))
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 16)
                HStack(spacing: 16) {
                    if let folder {
                        HStack(spacing: 6) {
                            FolderSymbol(restricted: folder.restricted == true, size: 12)
                            Text(folder.name).lineLimit(1)
                        }
                    }
                    Text(Format.time(note.startedAt))
                }
                .font(Theme.body)
                .foregroundStyle(.secondary)
                .opacity(showsControls && thread != nil ? 0 : 1)
            }
            .padding(.horizontal, 8)
            .frame(height: 52)
            .background(
                isHovering || openMenus > 0 ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            // Your own notes can be moved and shared from here.
            // Always there and only shown on hover, as in My notes.
            if let thread {
                HStack(spacing: 4) {
                    LocationMenu(model: model, thread: thread, onOpenChange: track)
                    RowMoreMenu(model: model, thread: thread, onOpenChange: track)
                }
                .padding(.trailing, 8)
                .opacity(showsControls ? 1 : 0)
                .allowsHitTesting(showsControls)
            }
        }
        .onHover { isHovering = $0 }
    }

    private func track(_ isOpen: Bool) {
        openMenus = max(0, openMenus + (isOpen ? 1 : -1))
    }

    /// Who was there, the note's owner among them.
    private func subtitle(mine: Bool) -> String {
        if !note.people.isEmpty { return note.people.joined(separator: ", ") }
        return mine ? Format.duration(TimeInterval(note.durationSeconds)) : note.ownerName ?? ""
    }

    /// The same avatar as My notes: the first person, and how many more.
    @ViewBuilder
    private func icon(_ thread: Library.Thread?) -> some View {
        if let thread, let first = thread.people.first {
            Avatar(speaker: first, size: 32).overlay(alignment: .bottomTrailing) { more(thread.people.count) }
        } else if let first = note.people.first {
            Circle()
                .fill(Theme.color(forName: first))
                .frame(width: 32, height: 32)
                .overlay {
                    Text(String(first.prefix(1)).uppercased())
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .overlay(alignment: .bottomTrailing) { more(note.people.count) }
        } else {
            Image(systemName: "text.alignleft")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(Theme.fill, in: Circle())
        }
    }

    @ViewBuilder
    private func more(_ count: Int) -> some View {
        if count > 1 {
            Text("+\(count - 1)")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 3)
                .frame(minWidth: 16, minHeight: 16)
                .background(Theme.windowBackground, in: Capsule())
                .offset(x: 6, y: 4)
        }
    }
}

/// Someone else's published note, read from the server. Like a local note,
/// with the transcript beside it but no audio.
struct SharedNoteView: View {
    let model: AppModel
    let noteId: String

    @Environment(Navigation.self) private var navigation
    @State private var note: SharedNote?
    @State private var error: String?

    var body: some View {
        HStack(spacing: 0) {
            Page(showsBack: true, backTitle: navigation.backTitle(model.library, model), centered: true) {
                if let note {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(note.title)
                            .font(Theme.pageTitle)
                            .tracking(-0.68)
                            .textSelection(.enabled)
                        Text(meta(note))
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                    NoteMarkdown(markdown: note.body) { Self.resolve($0, in: note) }
                        .padding(.top, 40)
                } else if let error {
                    Text(error).font(Theme.body).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(minWidth: 360)
            .overlay(alignment: .topTrailing) {
                if note != nil {
                    Button {
                        NSWorkspace.shared.open(NotesServer.url("/notes/\(noteId)"))
                    } label: {
                        Image(systemName: "safari")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open in Browser")
                    .frame(height: 52)
                    .padding(.trailing, 24)
                }
            }

            if let note, !note.transcript.isEmpty {
                SharedTranscript(note: note)
                    .frame(width: 380)
            }
        }
        .task(id: noteId) {
            do {
                note = try await model.sharing.note(noteId)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// "Mon 12 Oct, 1:14 AM · 46m · Jeffrey, Priya · Moulik's note".
    private func meta(_ note: SharedNote) -> String {
        let people = note.people.filter { $0.handle.hasPrefix("S") }.map(\.name)
        var parts = ["\(Format.dayAndTime(note.startedAt)) · \(Format.duration(TimeInterval(note.durationSeconds)))"]
        if !people.isEmpty { parts.append(people.joined(separator: ", ")) }
        parts.append(note.spaceName ?? "My notes")
        return parts.joined(separator: " · ")
    }

    /// `@S2` as the person's name, and links to other published notes as links in the app.
    static func resolve(_ text: String, in note: SharedNote) -> String {
        var text = text.replacing(#/@(S\d+|U-[0-9a-f]{4})/#) { match in
            note.person(String(match.1))?.name ?? "someone"
        }
        text = text.replacing(#/\]\(/notes/([0-9a-f-]+)\)/#) { match in
            "](hobola://shared-note/\(match.1))"
        }
        return text
    }
}

private struct SharedTranscript: View {
    let note: SharedNote

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Transcript")
                .font(Theme.headline)
                .padding(.horizontal, 24)
                .frame(height: 52)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(note.transcript, id: \.start) { conversation in
                        VStack(alignment: .leading, spacing: 12) {
                            Text("\(Format.dayAndTime(conversation.start)) · \(Format.minutes(max(conversation.end.timeIntervalSince(conversation.start), 60)))")
                                .font(Theme.subheadlineBold)
                                .foregroundStyle(.secondary)
                            ForEach(Array(runs(conversation).enumerated()), id: \.offset) { _, run in
                                let person = note.person(run.speaker)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(person?.name ?? "Unknown")
                                        .font(Theme.subheadlineBold)
                                        .foregroundStyle(.secondary)
                                    ForEach(Array(run.lines.enumerated()), id: \.offset) { _, line in
                                        Text(line.text)
                                            .font(Theme.body)
                                            .lineSpacing(3)
                                            .foregroundStyle(line.aside ? .secondary : .primary)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.paneBackground)
        .overlay(alignment: .leading) { Theme.separator.frame(width: 1) }
    }

    private func runs(_ conversation: SharedNote.Conversation) -> [(speaker: String?, lines: [SharedNote.Line])] {
        var runs: [(speaker: String?, lines: [SharedNote.Line])] = []
        for line in conversation.lines {
            if let last = runs.last, last.speaker == line.speaker {
                runs[runs.count - 1].lines.append(line)
            } else {
                runs.append((line.speaker, [line]))
            }
        }
        return runs
    }
}

/// A folder, with a small lock when only some of its space can see it.
struct FolderSymbol: View {
    let restricted: Bool
    var size: CGFloat = 13
    var weight: Font.Weight = .regular

    var body: some View {
        Image(systemName: "folder")
            .font(.system(size: size, weight: weight))
            .overlay(alignment: .bottomTrailing) {
                if restricted {
                    Image(systemName: "lock.fill")
                        .font(.system(size: (size * 0.6).rounded(), weight: .bold))
                        .offset(x: size * 0.3, y: size * 0.23)
                }
            }
    }
}
