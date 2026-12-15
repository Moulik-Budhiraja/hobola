import SwiftUI

// The note's dropdowns, the same as the website's: where it's filed as a pill
// that moves it, and Share for links, Markdown and the share sheet.

/// Where a note is filed. Only shown once signed in, for sorted notes.
struct LocationMenu: View {
    let model: AppModel
    let thread: Library.Thread
    var onOpenChange: ((Bool) -> Void)?

    var body: some View {
        let place = model.sharing.place(of: thread)
        ThemedMenu(width: 280, onOpenChange: onOpenChange, takesKeyboard: true, debugName: "move") { close in
            MoveList(model: model, thread: thread, close: close)
        } label: { isOpen in
            PillLabel(title: place.title, icon: place.icon, isOpen: isOpen)
        }
        .help("Move")
    }
}

/// My notes, then each space with its folders, narrowed by a search, and a
/// way to make a folder for the note.
private struct MoveList: View {
    let model: AppModel
    let thread: Library.Thread
    let close: () -> Void

    @State private var query = ""
    @State private var isCreating = false
    @State private var newName = ""
    @State private var newSpace: String?
    @FocusState private var isFocused: Bool

    private struct Option: Identifiable {
        let id: String
        let title: String
        let icon: AnyView
        let depth: Int
        let spaceId: String?
        let folderId: String?
        let count: Int?
    }

    var body: some View {
        if isCreating {
            creating
        } else {
            choosing
        }
    }

    private var sharing: Sharing { model.sharing }
    private var spaces: [ServerSpace] { sharing.me?.spaces ?? [] }

    private var choosing: some View {
        let options = self.options
        let entry = sharing.published[thread.id]
        return VStack(spacing: 0) {
            HStack(spacing: 6) {
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(Theme.body)
                    .focused($isFocused)
                    .onSubmit { choose(options.first) }
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            MenuDivider()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(options) { option in
                        let isCurrent = option.spaceId == entry?.spaceId && option.folderId == entry?.folderId
                        MenuRow(
                            title: option.title, icon: option.icon,
                            trailing: isCurrent ? nil : option.count.flatMap { $0 > 0 ? "\($0)" : nil },
                            checked: isCurrent, depth: option.depth
                        ) {
                            choose(option)
                        }
                    }
                    if options.isEmpty {
                        Text("No matches")
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(CGFloat(max(options.count, 1)) * 28 + 4, 320))
            if !spaces.isEmpty {
                MenuDivider()
                MenuRow(title: "New Folder", symbol: "folder.badge.plus") {
                    newName = query
                    newSpace = entry?.spaceId ?? spaces.first?.id
                    isCreating = true
                }
            }
        }
        .onAppear { isFocused = true }
    }

    private var creating: some View {
        VStack(alignment: .leading, spacing: 0) {
            MenuSectionLabel(title: "New folder")
            TextField("Folder name", text: $newName)
                .textFieldStyle(.plain)
                .font(Theme.body)
                .focused($isFocused)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(Theme.fill, in: RoundedRectangle(cornerRadius: 6))
                .padding(4)
                .onSubmit(create)
                .onExitCommand { isCreating = false }
            if spaces.count > 1 {
                MenuSectionLabel(title: "In")
                ForEach(spaces) { space in
                    MenuRow(title: space.name, symbol: "person.2", checked: space.id == newSpace) {
                        newSpace = space.id
                    }
                }
            }
        }
        .onAppear { isFocused = true }
    }

    private var options: [Option] {
        var all = [
            Option(
                id: "mine", title: "My notes", icon: AnyView(Image(systemName: "lock").font(.system(size: 12))),
                depth: 0, spaceId: nil, folderId: nil, count: nil)
        ]
        for space in spaces {
            all.append(
                Option(
                    id: space.id, title: space.name,
                    icon: AnyView(Image(systemName: "person.2").font(.system(size: 11))), depth: 0,
                    spaceId: space.id, folderId: nil, count: space.noteCount))
            func add(_ parentId: String?, depth: Int) {
                for folder in space.children(of: parentId) {
                    all.append(
                        Option(
                            id: folder.id, title: folder.name,
                            icon: AnyView(FolderSymbol(restricted: folder.restricted == true, size: 12)),
                            depth: depth, spaceId: space.id, folderId: folder.id, count: folder.noteCount))
                    if depth < 32 { add(folder.id, depth: depth + 1) }
                }
            }
            add(nil, depth: 1)
        }
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return all }
        return all
            .filter { option in words.allSatisfy { option.title.lowercased().contains($0) } }
            .map { Option(id: $0.id, title: $0.title, icon: $0.icon, depth: 0, spaceId: $0.spaceId, folderId: $0.folderId, count: $0.count) }
    }

    private func choose(_ option: Option?) {
        guard let option else { return }
        close()
        let entry = sharing.published[thread.id]
        guard option.spaceId != entry?.spaceId || option.folderId != entry?.folderId else { return }
        let thread = thread
        Task { await sharing.move(thread, to: option.spaceId, folderId: option.folderId) }
    }

    private func create() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, let spaceId = newSpace else { return }
        close()
        let thread = thread
        Task { await sharing.moveToNewFolder(thread, spaceId: spaceId, name: name) }
    }
}

/// Copy a link with the access chosen, and whether it shows the transcript.
/// The note page adds Markdown, export and the share sheet.
struct ShareItems: View {
    let model: AppModel
    let thread: Library.Thread
    let close: () -> Void
    /// Markdown, export and the share sheet, for the note page's Share.
    var document: (() -> NoteDocument)?
    var anchor: PanelAnchor?

    @AppStorage("sharesTranscript") private var includesTranscript = true
    @State private var links: [ServerLink] = []

    var body: some View {
        let sharing = model.sharing
        VStack(spacing: 0) {
            MenuRow(title: "Include Transcript", symbol: "text.alignleft", checked: includesTranscript) {
                includesTranscript.toggle()
            }
            MenuDivider()
            if !sharing.isSignedIn {
                MenuRow(title: "Sign In to Share Links…", symbol: "person.crop.circle") {
                    close()
                    MainWindowController.shared.openSettings(.account)
                }
            } else if !thread.isUnsorted {
                let inSpace = sharing.published[thread.id]?.spaceId != nil
                MenuSectionLabel(title: "Copy link for")
                ForEach(Sharing.LinkAccess.allCases.filter { inSpace || $0 != .space }, id: \.self) { access in
                    MenuRow(title: access.title, symbol: access == .space ? "lock" : "link") {
                        close()
                        let thread = thread
                        let transcript = includesTranscript
                        Task { await sharing.copyLink(thread, access: access, transcript: transcript) }
                    }
                }
                let call = thread.isCall ? model.callNotes(of: thread) : []
                if call.count > 1 {
                    let callInSpace = call.allSatisfy { sharing.published[$0.id]?.spaceId != nil }
                    MenuSectionLabel(title: "Copy link for call · \(call.count) notes")
                    ForEach(Sharing.LinkAccess.allCases.filter { callInSpace || $0 != .space }, id: \.self) { access in
                        MenuRow(title: access.title, symbol: "phone") {
                            close()
                            let transcript = includesTranscript
                            Task { await sharing.copyCallLink(call, access: access, transcript: transcript) }
                        }
                    }
                    MenuDivider()
                }
                MenuRow(title: "Open in Browser", symbol: "safari") {
                    close()
                    let thread = thread
                    Task { await sharing.openInBrowser(thread) }
                }
                if !links.isEmpty {
                    MenuDivider()
                    MenuSectionLabel(title: "Links that work now")
                    ForEach(links) { link in
                        LiveLinkRow(
                            link: link,
                            copy: {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(sharing.url(of: link).absoluteString, forType: .string)
                            },
                            turnOff: { turnOff(link) })
                    }
                }
            }
            if let document {
                MenuDivider()
                MenuRow(title: "Copy as Markdown", symbol: "doc.on.doc", trailing: "⇧⌘C") {
                    close()
                    document().copy()
                }
                MenuRow(title: "Export…", symbol: "square.and.arrow.down", trailing: "⇧⌘E") {
                    close()
                    document().export(from: anchor?.view?.window)
                }
                MenuRow(title: "Share…", symbol: "square.and.arrow.up") {
                    close()
                    if let view = anchor?.view { document().share(from: view) }
                }
            }
        }
        .task {
            guard sharing.isSignedIn, sharing.published[thread.id] != nil else { return }
            links = (try? await sharing.links(thread)) ?? []
        }
    }
}

extension ShareItems {
    /// Takes the link off the list at once, and reloads the list if the server refuses.
    fileprivate func turnOff(_ link: ServerLink) {
        let sharing = model.sharing
        let thread = thread
        links.removeAll { $0.id == link.id }
        Task {
            do {
                try await sharing.turnOff(link, of: thread)
            } catch {
                links = (try? await sharing.links(thread)) ?? links
            }
        }
    }
}

/// One live link: who it's for, then Copy and Turn Off.
private struct LiveLinkRow: View {
    let link: ServerLink
    let copy: () -> Void
    let turnOff: () -> Void

    var body: some View {
        let access = Sharing.LinkAccess(rawValue: link.access)?.title ?? link.access
        HStack(spacing: 10) {
            Text(access)
                .font(Theme.body)
                .lineLimit(1)
            if (link.notes ?? 1) > 1 {
                Text("Call")
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
            if !link.transcript {
                Text("No transcript")
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
            Spacer(minLength: 8)
            Button("Copy", action: copy)
                .buttonStyle(.plain)
                .font(Theme.body)
                .foregroundStyle(Theme.live)
            Button("Turn Off", action: turnOff)
                .buttonStyle(.plain)
                .font(Theme.body)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
    }
}

/// The "…" on a note row: links to the note.
struct RowMoreMenu: View {
    let model: AppModel
    let thread: Library.Thread
    var onOpenChange: ((Bool) -> Void)?

    var body: some View {
        ThemedMenu(width: 240, onOpenChange: onOpenChange) { close in
            ShareItems(model: model, thread: thread, close: close)
        } label: { isOpen in
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isOpen ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(isOpen ? Theme.fill : .clear, in: Circle())
                .contentShape(Circle())
        }
        .help("More")
    }
}

extension Sharing {
    /// The folder or space a note is in, or nil while it's only in My notes.
    func filedPlace(of thread: Library.Thread) -> (title: String, icon: AnyView)? {
        guard let spaceId = published[thread.id]?.spaceId, space(spaceId) != nil else { return nil }
        return place(of: thread)
    }

    /// The pill's title and icon: "Private" in My notes, else the folder or space.
    func place(of thread: Library.Thread) -> (title: String, icon: AnyView) {
        guard let entry = published[thread.id], let spaceId = entry.spaceId, let space = space(spaceId) else {
            return ("Private", AnyView(Image(systemName: "lock").font(.system(size: 11))))
        }
        if let folder = space.folders.first(where: { $0.id == entry.folderId }) {
            return (folder.name, AnyView(FolderSymbol(restricted: folder.restricted == true, size: 11)))
        }
        return (space.name, AnyView(Image(systemName: "person.2").font(.system(size: 10))))
    }
}

/// A folder the agent suggested for a note, as a dashed pill: a place the
/// note isn't in yet. Clicking it moves the note there. On a note's page it
/// also holds the way to dismiss it; a row shows that beside it.
struct SuggestionPill: View {
    let model: AppModel
    let thread: Library.Thread
    let place: Sharing.SuggestedPlace
    var dismisses = false

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                let thread = thread
                Task { await model.sharing.acceptSuggestion(for: thread) }
            } label: {
                Title(title: place.title, isActive: isHovering, hasDismiss: dismisses)
            }
            .buttonStyle(.plain)
            .help("Move to \(place.path)")
            // Read aloud, the folder's name alone would sound like where the note already is.
            .accessibilityLabel("Move to \(place.path)")
            if dismisses {
                Button {
                    model.sharing.dismissSuggestion(for: thread)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss suggestion")
            }
        }
        .background(isHovering ? Theme.fill : .clear, in: Capsule())
        .overlay(Self.outline)
        .contentShape(Capsule())
        .onHover { isHovering = $0 }
    }

    private static var outline: some View {
        Capsule().strokeBorder(Color.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
    }

    /// The folder's name, sized as the pill is. Rows use it by itself to
    /// leave room for the pill.
    struct Title: View {
        let title: String
        var isActive = false
        var hasDismiss = false

        var body: some View {
            HStack(spacing: 6) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 11))
                Text(title)
                    .font(Theme.body)
                    .lineLimit(1)
                    .frame(maxWidth: 180)
            }
            .foregroundStyle(isActive ? .primary : .secondary)
            .padding(.leading, 10)
            .padding(.trailing, hasDismiss ? 2 : 10)
            .frame(height: 26)
            .fixedSize()
            .contentShape(Rectangle())
        }
    }
}

/// Beside a row's suggestion: turns it down.
struct DismissSuggestionButton: View {
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(isHovering ? Theme.fill : .clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help("Dismiss")
        .accessibilityLabel("Dismiss suggestion")
    }
}
