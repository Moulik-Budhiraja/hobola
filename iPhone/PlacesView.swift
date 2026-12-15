import SwiftUI

/// What the website's sidebar lists: My notes, then each space with its
/// folders, behind the folder button like Granola's.
struct PlacesView: View {
    @Environment(Library.self) private var library
    @State private var naming = false
    @State private var name = ""

    var body: some View {
        Feed(title: "Spaces") {
            NavigationLink(value: Route.mine) {
                PlaceRow(title: "My notes", systemName: "lock", count: library.myCount)
            }
            .buttonStyle(.plain)

            Spacer().frame(height: 16)
            // The spaces come with the account. Until it's here, the page
            // shouldn't look like there are none.
            if library.me == nil {
                if library.failed.contains(.me) {
                    LoadFailed { await library.refresh(announce: true) }
                        .padding(.top, 24)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 24)
                }
            }
            ForEach(library.spaces) { space in
                NavigationLink(value: Route.space(space.id)) {
                    PlaceRow(title: space.name, systemName: "person.2", count: total(space))
                }
                .buttonStyle(.plain)
                ForEach(space.folderTree, id: \.folder.id) { item in
                    NavigationLink(value: Route.folder(spaceId: space.id, folderId: item.folder.id)) {
                        PlaceRow(
                            title: item.folder.name, systemName: item.folder.restricted == true ? "lock" : "folder",
                            count: item.folder.noteCount)
                        .padding(.leading, CGFloat(item.depth + 1) * 24)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New Space", systemImage: "plus") {
                    name = ""
                    naming = true
                }
            }
        }
        .alert("New Space", isPresented: $naming) {
            TextField("Name", text: $name)
            Button("Cancel", role: .cancel) {}
            Button("Create") {
                let value = name.trimmingCharacters(in: .whitespaces)
                guard !value.isEmpty else { return }
                Task { _ = await library.createSpace(named: value) }
            }
        }
        .refreshable { await library.refresh(announce: true) }
        .task { await library.refresh() }
    }

    /// Every note the viewer can see in the space.
    private func total(_ space: ServerSpace) -> Int {
        (space.noteCount ?? 0) + space.folders.reduce(0) { $0 + ($1.noteCount ?? 0) }
    }
}

/// A space or one of its folders: counts, folders, then notes by day.
struct SpaceView: View {
    let spaceId: String
    let folderId: String?

    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var prompt: Prompt?
    @State private var text = ""
    @State private var confirmingDelete = false
    @State private var editingAccess = false

    private enum Prompt: Identifiable {
        case newFolder, rename
        var id: Self { self }
    }

    var body: some View {
        Group {
            if let space = library.space(spaceId), folderId == nil || folder(in: space) != nil {
                contents(space)
            } else if library.me == nil {
                if library.failed.contains(.me) {
                    LoadFailed { await library.loadMe(announce: true) }
                } else {
                    ProgressView()
                }
            } else {
                ContentUnavailableView(
                    folderId == nil ? "No such space" : "No such folder", systemImage: "questionmark.folder")
            }
        }
        // While it loads or after it failed, the page is the app's grey too.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }

    private func folder(in space: ServerSpace) -> ServerFolder? {
        space.folders.first { $0.id == folderId }
    }

    private var scope: NoteScope { .folder(spaceId: spaceId, folderId: folderId) }

    private func contents(_ space: ServerSpace) -> some View {
        let folder = folder(in: space)
        let children = space.children(of: folderId)
        let name = folder?.name ?? space.name
        let canEdit = folder != nil || space.role == "owner"

        return Feed(title: name, meta: summary(children: children.count)) {
            if !children.isEmpty {
                FeedHeader("Folders")
                ForEach(children) { child in
                    NavigationLink(value: Route.folder(spaceId: space.id, folderId: child.id)) {
                        PlaceRow(title: child.name, systemName: child.restricted == true ? "lock" : "folder", count: child.noteCount)
                    }
                    .buttonStyle(.plain)
                }
            }
            NoteSections(scope: scope, here: Place(spaceId: space.id, folderId: folderId))
        }
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if let folder {
                    Button {
                        editingAccess = true
                    } label: {
                        Image(systemName: folder.restricted == true ? "lock" : "person.2")
                    }
                    .accessibilityLabel("Who Can See It")
                } else {
                    NavigationLink(value: Route.members(space.id)) {
                        Image(systemName: "person.2")
                    }
                    .accessibilityLabel("Members")
                }
                Menu {
                    Button("New Folder", systemImage: "folder.badge.plus") {
                        text = ""
                        prompt = .newFolder
                    }
                    if canEdit {
                        Button("Rename…", systemImage: "pencil") {
                            text = name
                            prompt = .rename
                        }
                        Divider()
                        Button(folder == nil ? "Delete Space…" : "Delete Folder…", systemImage: "trash", role: .destructive) {
                            confirmingDelete = true
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                // On the menu it came from, so it points there and not at the page.
                .confirmationDialog(
                    folder == nil ? "Delete “\(space.name)” for everyone?" : "Delete “\(name)”?",
                    isPresented: $confirmingDelete, titleVisibility: .visible
                ) {
                    Button("Delete", role: .destructive) {
                        dismiss()
                        Task {
                            if let folder { await library.deleteFolder(folder.id) } else { await library.deleteSpace(space.id) }
                        }
                    }
                } message: {
                    Text(folder == nil ? "Its notes go back to their owners' My notes." : "Its notes and folders move up a level.")
                }
            }
        }
        .alert(prompt == .rename ? "Rename" : "New Folder", isPresented: Binding(
            get: { prompt != nil }, set: { if !$0 { prompt = nil } }
        )) {
            TextField("Name", text: $text)
            Button("Cancel", role: .cancel) {}
            Button(prompt == .rename ? "Rename" : "Create") { submit(space: space, folder: folder) }
        }
        .sheet(isPresented: $editingAccess) {
            if let folder { FolderAccessView(space: space, folderId: folder.id) }
        }
        .refreshable {
            await library.loadMe(announce: true)
            await library.load(scope, announce: true)
        }
        .task { await library.load(scope) }
    }

    private func summary(children: Int) -> [(icon: String, text: String)] {
        let notes = library.lists[scope] ?? []
        let people = Set(notes.flatMap(\.people)).count
        return [
            ("note.text", plural(notes.count, "note")), ("person.2", plural(people, "person", "people")),
            ("folder", children == 0 ? "No folders" : plural(children, "folder")),
        ]
    }

    private func submit(space: ServerSpace, folder: ServerFolder?) {
        let value = text.trimmingCharacters(in: .whitespaces)
        let action = prompt
        prompt = nil
        guard !value.isEmpty else { return }
        Task {
            switch action {
            case .newFolder: _ = await library.createFolder(in: space.id, parentId: folderId, named: value)
            case .rename:
                if let folder { await library.renameFolder(folder.id, to: value) } else { await library.renameSpace(space.id, to: value) }
            case nil: break
            }
        }
    }
}

/// Who is in a space and who's invited. Owners invite, remove and change roles.
struct MembersView: View {
    let spaceId: String

    @Environment(Library.self) private var library
    @State private var members: ServerMembers?
    @State private var failed = false
    @State private var inviting = false

    var body: some View {
        let space = library.space(spaceId)
        let isOwner = space?.role == "owner"
        let myId = library.me?.user.id
        List {
            if let members {
                Section {
                    ForEach(members.joined) { member in
                        HStack(spacing: 12) {
                            Face(name: member.displayName, color: Theme.color(forName: member.displayName), size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(member.id == myId ? "\(member.displayName) (you)" : member.displayName)
                                    .font(Theme.headline)
                                Text(member.email)
                                    .font(Theme.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if member.isOwner {
                                Text("Owner").font(Theme.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            if member.id == myId {
                                Button("Leave", role: .destructive) { change { await library.remove(member.id, from: spaceId) } }
                            } else if isOwner {
                                Button("Remove", role: .destructive) { change { await library.remove(member.id, from: spaceId) } }
                            }
                        }
                        .contextMenu {
                            if isOwner {
                                Button(member.isOwner ? "Make Member" : "Make Owner") {
                                    change { await library.setRole(member.isOwner ? "member" : "owner", of: member.id, in: spaceId) }
                                }
                            }
                        }
                    }
                }
                if !members.invited.isEmpty {
                    Section("Invited") {
                        ForEach(members.invited, id: \.self) { email in
                            Text(email)
                                .swipeActions {
                                    if isOwner {
                                        Button("Cancel Invite", role: .destructive) {
                                            change { await library.cancelInvite(email, in: spaceId) }
                                        }
                                    }
                                }
                        }
                    }
                }
            } else if failed {
                LoadFailed { await load() }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle("Members")
        .navigationSubtitle(space?.name ?? "")
        .toolbar {
            if isOwner {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Invite", systemImage: "person.badge.plus") { inviting = true }
                }
            }
        }
        .sheet(isPresented: $inviting) {
            InviteSheet(spaceId: spaceId, joined: Set(members?.joined.map(\.email) ?? [])) {
                Task { await load() }
            }
        }
        .refreshable { await load() }
        .task { await load() }
    }

    /// Keeps the list already shown when a refresh fails.
    private func load() async {
        failed = false
        if let fresh = await library.members(of: spaceId) {
            members = fresh
        } else if members == nil {
            failed = true
        }
    }

    private func change(_ work: @escaping () async -> Void) {
        Task {
            await work()
            await load()
        }
    }
}

/// Invite anyone who has signed in, or any address allowed to sign in.
private struct InviteSheet: View {
    let spaceId: String
    let joined: Set<String>
    let invited: () -> Void

    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    var body: some View {
        NavigationStack {
            List {
                let typed = query.trimmingCharacters(in: .whitespaces).lowercased()
                if typed.contains("@"), !people.contains(where: { $0.email == typed }) {
                    Button("Invite \(typed)") { invite(typed) }
                }
                ForEach(people) { person in
                    Button {
                        invite(person.email)
                    } label: {
                        HStack(spacing: 12) {
                            Face(name: person.displayName, color: Theme.color(forName: person.displayName), size: 32)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(person.displayName).font(Theme.headline)
                                Text(person.email).font(Theme.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .tint(.primary)
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Name or email")
            .textInputAutocapitalization(.never)
            .keyboardType(.emailAddress)
            .navigationTitle("Invite")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private var people: [ServerUser] {
        let words = query.lowercased().split(separator: " ")
        return (library.me?.members ?? []).filter { person in
            !joined.contains(person.email)
                && words.allSatisfy { "\(person.displayName) \(person.email)".lowercased().contains($0) }
        }
    }

    private func invite(_ email: String) {
        dismiss()
        Task {
            if await library.invite(email, to: spaceId) { library.show("Invited \(email)") }
            invited()
        }
    }
}

/// Who can see a folder: everyone in its space, or the members chosen.
struct FolderAccessView: View {
    let space: ServerSpace
    let folderId: String

    @Environment(Library.self) private var library
    @Environment(\.dismiss) private var dismiss
    @State private var restricted = false
    @State private var chosen: Set<String> = []
    @State private var members: [ServerMembers.Member] = []
    @State private var loaded = false

    var body: some View {
        let myId = library.me?.user.id ?? ""
        NavigationStack {
            List {
                Section {
                    Button {
                        save(restricted: false, chosen: [])
                    } label: {
                        row("Everyone in \(space.name)", icon: "person.2", checked: !restricted)
                    }
                    Button {
                        if !restricted { save(restricted: true, chosen: [myId]) }
                    } label: {
                        row("Only people you choose", icon: "lock", checked: restricted)
                    }
                }
                .tint(.primary)
                if restricted {
                    Section {
                        ForEach(members) { member in
                            let isMe = member.id == myId
                            Button {
                                var next = chosen
                                if next.contains(member.id) { next.remove(member.id) } else { next.insert(member.id) }
                                save(restricted: true, chosen: next)
                            } label: {
                                row(isMe ? "\(member.displayName) (you)" : member.displayName, icon: nil, checked: chosen.contains(member.id))
                            }
                            .disabled(isMe)
                        }
                    }
                    .tint(.primary)
                }
            }
            .opacity(loaded ? 1 : 0)
            .labelStyle(.plainIcon)
        .navigationTitle("Who Can See It")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                async let access = library.access(of: folderId)
                async let all = library.members(of: space.id)
                if let access = await access {
                    restricted = access.restricted
                    chosen = Set(access.memberIds)
                }
                members = await all?.joined ?? []
                loaded = true
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ title: String, icon: String?, checked: Bool) -> some View {
        HStack {
            if let icon { Label(title, systemImage: icon) } else { Text(title) }
            Spacer()
            if checked { Image(systemName: "checkmark").foregroundStyle(Theme.live) }
        }
    }

    private func save(restricted: Bool, chosen: Set<String>) {
        self.restricted = restricted
        self.chosen = chosen
        Task { await library.setAccess(of: folderId, restricted: restricted, memberIds: Array(chosen)) }
    }
}
