import AppKit
import SwiftUI

// Managing spaces from the Mac, as on the website: members and invites,
// who can see a folder, and renaming or deleting spaces and folders.

/// A plain toolbar button, like the website's.
struct ToolbarLabel: View {
    var symbol: String?
    var title: String?
    var isOpen = false

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 6) {
            if let symbol { Image(systemName: symbol).font(.system(size: 12)) }
            if let title { Text(title).font(Theme.body) }
        }
        .foregroundStyle(isOpen || isHovering ? .primary : .secondary)
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(isOpen || isHovering ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }
}

/// Asks before deleting. True when the person chose Delete.
@MainActor
func confirmDelete(_ title: String, detail: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = title
    alert.informativeText = detail
    alert.addButton(withTitle: "Delete").hasDestructiveAction = true
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
}

/// Shows why a change failed.
@MainActor
func showFailure(_ error: Error) {
    let alert = NSAlert()
    alert.messageText = "Couldn't make that change"
    alert.informativeText = error.localizedDescription
    alert.runModal()
}

// MARK: - Folder access

/// Who can see a folder, loaded when its page opens and kept for its menu.
@MainActor
@Observable
final class FolderAccessState {
    var access: ServerFolderAccess?
    var members: [ServerMembers.Member] = []

    func load(_ sharing: Sharing, spaceId: String, folderId: String) async {
        async let access = sharing.access(ofFolder: folderId)
        async let members = sharing.members(ofSpace: spaceId)
        self.access = try? await access
        self.members = (try? await members)?.joined ?? []
    }

    /// Shows the change at once and puts it back if the server refuses it.
    func set(_ sharing: Sharing, folderId: String, restricted: Bool, memberIds: [String]) {
        let previous = access
        let me = sharing.me?.user.id
        access = ServerFolderAccess(
            restricted: restricted, memberIds: restricted ? Array(Set(memberIds + [me].compactMap { $0 })) : [])
        Task {
            do {
                try await sharing.setAccess(ofFolder: folderId, restricted: restricted, memberIds: memberIds)
            } catch {
                access = previous
                showFailure(error)
            }
        }
    }
}

/// "Everyone" or "3 people", opening a menu to choose who can see the folder.
struct FolderAccessMenu: View {
    let model: AppModel
    let space: ServerSpace
    let folderId: String

    @State private var state = FolderAccessState()

    var body: some View {
        let restricted = state.access?.restricted ?? false
        let count = state.access?.memberIds.count ?? 0
        ThemedMenu(width: 280, debugName: "access") { _ in
            FolderAccessItems(model: model, space: space, folderId: folderId, state: state)
        } label: { isOpen in
            ToolbarLabel(
                symbol: restricted ? "lock" : "person.2",
                title: restricted ? "\(count) \(count == 1 ? "person" : "people")" : "Everyone", isOpen: isOpen)
        }
        .help("Who can see this folder")
        .task(id: folderId) { await state.load(model.sharing, spaceId: space.id, folderId: folderId) }
    }
}

private struct FolderAccessItems: View {
    let model: AppModel
    let space: ServerSpace
    let folderId: String
    let state: FolderAccessState

    var body: some View {
        let sharing = model.sharing
        let me = sharing.me?.user.id
        let restricted = state.access?.restricted ?? false
        let chosen = Set(state.access?.memberIds ?? [])
        VStack(spacing: 0) {
            MenuSectionLabel(title: "Who can see this folder")
            MenuRow(title: "Everyone in \(space.name)", symbol: "person.2", checked: !restricted) {
                state.set(sharing, folderId: folderId, restricted: false, memberIds: [])
            }
            MenuRow(title: "Only People You Choose", symbol: "lock", checked: restricted) {
                if !restricted {
                    state.set(sharing, folderId: folderId, restricted: true, memberIds: [me].compactMap { $0 })
                }
            }
            if restricted {
                MenuDivider()
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(state.members) { member in
                            let isMe = member.id == me
                            MenuRow(
                                title: isMe ? "\(member.displayName) (you)" : member.displayName,
                                symbol: "person", checked: chosen.contains(member.id)
                            ) {
                                // You stay in a folder you restrict, so nobody locks themselves out.
                                guard !isMe else { return }
                                var next = chosen
                                if next.contains(member.id) { next.remove(member.id) } else { next.insert(member.id) }
                                state.set(sharing, folderId: folderId, restricted: true, memberIds: Array(next))
                            }
                        }
                    }
                }
                .scrollIndicators(.never)
                .frame(height: min(CGFloat(state.members.count) * 28, 280))
            }
        }
    }
}

// MARK: - Toolbar

/// The bar above a space or folder: Members or who can see it, a new
/// folder, and renaming or deleting.
struct SpaceToolbar: View {
    let model: AppModel
    let space: ServerSpace
    let folder: ServerFolder?
    let onNewFolder: () -> Void
    let onRename: () -> Void

    @Environment(Navigation.self) private var navigation

    var body: some View {
        // Any member can organise folders; only owners rename or delete the space.
        let canEdit = folder != nil || space.role == "owner"
        HStack(spacing: 4) {
            if let folder {
                FolderAccessMenu(model: model, space: space, folderId: folder.id)
            } else {
                Button {
                    navigation.push(.spaceMembers(space.id))
                } label: {
                    ToolbarLabel(symbol: "person.2", title: "Members")
                }
                .buttonStyle(.plain)
            }
            Button(action: onNewFolder) {
                ToolbarLabel(symbol: "folder.badge.plus")
            }
            .buttonStyle(.plain)
            .help("New Folder")
            if canEdit {
                ThemedMenu(width: 220, debugName: "space-more") { close in
                    VStack(spacing: 0) {
                        MenuRow(title: "Rename…", symbol: "pencil") {
                            close()
                            onRename()
                        }
                        MenuDivider()
                        MenuRow(
                            title: folder == nil ? "Delete Space…" : "Delete Folder…", symbol: "trash",
                            isDestructive: true
                        ) {
                            close()
                            delete()
                        }
                    }
                } label: { isOpen in
                    ToolbarLabel(symbol: "ellipsis", isOpen: isOpen)
                }
                .help("More")
            }
        }
    }

    private func delete() {
        let sharing = model.sharing
        if let folder {
            guard
                confirmDelete(
                    "Delete “\(folder.name)”?", detail: "Its notes and folders move up a level, for everyone.")
            else { return }
            navigation.select(.sharedSpace(space.id, folder: folder.parentId))
            Task {
                do { try await sharing.deleteFolder(folder.id) } catch { showFailure(error) }
            }
        } else {
            guard
                confirmDelete(
                    "Delete “\(space.name)” for everyone?",
                    detail: "Its notes go back to their owners' My notes, and its folders are deleted.")
            else { return }
            navigation.select(.home)
            Task {
                do { try await sharing.deleteSpace(space.id) } catch { showFailure(error) }
            }
        }
    }
}

// MARK: - Members

/// Who is in a space. Owners invite by email, change roles and remove
/// people; anyone can leave.
struct MembersView: View {
    let model: AppModel
    let spaceId: String

    @Environment(Navigation.self) private var navigation
    @State private var members: ServerMembers?
    @State private var email = ""
    @State private var error: String?
    @FocusState private var isInviting: Bool

    var body: some View {
        let sharing = model.sharing
        let space = sharing.space(spaceId)
        let isOwner = space?.role == "owner"
        let me = sharing.me?.user.id
        Page(showsBack: true, backTitle: navigation.backTitle(model.library, model), centered: true) {
            VStack(spacing: 8) {
                Image(systemName: "person.2")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 32, height: 32)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
                Text(space?.name ?? "Space")
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                Text("Members")
                    .font(Theme.pageTitle)
                    .tracking(-0.68)
                if let members {
                    Label(
                        "\(members.joined.count) \(members.joined.count == 1 ? "person" : "people")",
                        systemImage: "person.2"
                    )
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 48)

            VStack(alignment: .leading, spacing: 4) {
                if isOwner {
                    inviteField
                        .padding(.bottom, 16)
                }
                if let error {
                    Text(error)
                        .font(Theme.body)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 8)
                }
                ForEach(members?.joined ?? []) { member in
                    MemberRow(
                        member: member, isMe: member.id == me, canManage: isOwner,
                        setRole: { role in change { try await sharing.setRole(role, of: member.id, in: spaceId) } },
                        remove: { remove(member, isMe: member.id == me) })
                }
                ForEach(members?.invited ?? [], id: \.self) { invited in
                    HStack(spacing: 12) {
                        Text(String(invited.prefix(1)).uppercased())
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .frame(width: 32, height: 32)
                            .overlay(Circle().strokeBorder(Theme.separator))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(invited).font(Theme.headline)
                            Text("Invited, hasn't signed in yet")
                                .font(Theme.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        Spacer()
                        if isOwner {
                            Button {
                                change { try await sharing.cancelInvite(invited, in: spaceId) }
                            } label: {
                                ToolbarLabel(title: "Cancel Invite")
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 52)
                }
            }
            .padding(.top, 48)
        }
        .task(id: spaceId) { await load() }
    }

    private var inviteField: some View {
        let sharing = model.sharing
        let joined = Set(members?.joined.map(\.id) ?? [])
        let words = email.lowercased().trimmingCharacters(in: .whitespaces)
        let suggestions = (sharing.me?.members ?? [])
            .filter { !joined.contains($0.id) }
            .filter {
                words.isEmpty || $0.email.lowercased().contains(words)
                    || ($0.name ?? "").lowercased().contains(words)
            }
            .prefix(6)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                TextField("name@proletic.co", text: $email)
                    .textFieldStyle(.plain)
                    .font(Theme.body)
                    .focused($isInviting)
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 7))
                    .onSubmit { invite(email) }
                Button("Invite") { invite(email) }
                    .buttonStyle(.borderedProminent)
                    .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            // People who have signed in and aren't in the space yet.
            if isInviting && !suggestions.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(suggestions)) { person in
                        MenuRow(title: person.displayName, symbol: "person", trailing: person.email) {
                            invite(person.email)
                        }
                    }
                }
                .padding(4)
                .background(Theme.menuBackground, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.separator))
            }
        }
        .padding(.horizontal, 8)
    }

    private func load() async {
        do {
            members = try await model.sharing.members(ofSpace: spaceId)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func invite(_ address: String) {
        let address = address.trimmingCharacters(in: .whitespaces)
        guard !address.isEmpty else { return }
        email = ""
        change { try await model.sharing.invite(address, to: spaceId) }
    }

    private func remove(_ member: ServerMembers.Member, isMe: Bool) {
        if isMe {
            guard
                confirmDelete(
                    "Leave this space?", detail: "You'll need an invite to come back. Your notes in it stay in My notes.")
            else { return }
        }
        let sharing = model.sharing
        Task {
            do {
                try await sharing.remove(member.id, from: spaceId)
                if isMe {
                    navigation.select(.home)
                } else {
                    await load()
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// Runs a change, then reloads the list.
    private func change(_ action: @escaping () async throws -> Void) {
        Task {
            do {
                try await action()
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            await load()
        }
    }
}

private struct MemberRow: View {
    let member: ServerMembers.Member
    let isMe: Bool
    let canManage: Bool
    let setRole: (String) -> Void
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(Theme.color(forName: member.displayName))
                .frame(width: 32, height: 32)
                .overlay {
                    Text(String(member.displayName.prefix(1)).uppercased())
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 0) {
                    Text(member.displayName).font(Theme.headline)
                    if isMe { Text(" (you)").font(Theme.headline).foregroundStyle(.secondary) }
                }
                Text(member.email)
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer()
            let role = member.isOwner ? "Owner" : "Member"
            if canManage || isMe {
                ThemedMenu(width: 200) { close in
                    VStack(spacing: 0) {
                        if canManage && !isMe {
                            MenuRow(title: "Owner", checked: member.isOwner) {
                                close()
                                setRole("owner")
                            }
                            MenuRow(title: "Member", checked: !member.isOwner) {
                                close()
                                setRole("member")
                            }
                            MenuDivider()
                        }
                        MenuRow(
                            title: isMe ? "Leave Space" : "Remove from Space",
                            symbol: isMe ? "rectangle.portrait.and.arrow.right" : "person.badge.minus",
                            isDestructive: true
                        ) {
                            close()
                            remove()
                        }
                    }
                } label: { isOpen in
                    HStack(spacing: 4) {
                        Text(role).font(Theme.body)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundStyle(isOpen ? .primary : .secondary)
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(isOpen ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
            } else {
                Text(role)
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 52)
    }
}
