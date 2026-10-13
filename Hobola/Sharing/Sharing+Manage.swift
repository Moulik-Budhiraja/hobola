import Foundation

// Managing spaces, members, folders and links from the Mac, through the same
// procedures and access rules as the website. Each change reloads the
// spaces so the sidebar and lists catch up.

extension Sharing {
    private func api() throws -> NotesServer {
        guard let server else { throw NotesServer.Failure.signedOut }
        return server
    }

    private struct Id: Encodable { let id: String }
    private struct Named: Encodable { let id: String; let name: String }
    private struct Created: Decodable { let id: String }

    // MARK: Spaces

    func createSpace(named name: String) async throws -> String {
        struct Input: Encodable { let name: String }
        let space: Created = try await api().mutate("spaces.create", Input(name: name), as: Created.self)
        await reloadSpaces()
        return space.id
    }

    func renameSpace(_ id: String, to name: String) async throws {
        try await api().mutate("spaces.rename", Named(id: id, name: name))
        await reloadSpaces()
    }

    func deleteSpace(_ id: String) async throws {
        try await api().mutate("spaces.delete", Id(id: id))
        await reloadSpaces()
    }

    // MARK: Members

    func members(ofSpace id: String) async throws -> ServerMembers {
        try await api().query("spaces.members", Id(id: id))
    }

    func invite(_ email: String, to spaceId: String) async throws {
        struct Input: Encodable { let id: String; let email: String }
        try await api().mutate("spaces.invite", Input(id: spaceId, email: email))
    }

    func cancelInvite(_ email: String, in spaceId: String) async throws {
        struct Input: Encodable { let id: String; let email: String }
        try await api().mutate("spaces.cancelInvite", Input(id: spaceId, email: email))
    }

    func setRole(_ role: String, of userId: String, in spaceId: String) async throws {
        struct Input: Encodable { let id: String; let userId: String; let role: String }
        try await api().mutate("spaces.setRole", Input(id: spaceId, userId: userId, role: role))
    }

    /// Removes someone, or leaves when it's you.
    func remove(_ userId: String, from spaceId: String) async throws {
        struct Input: Encodable { let id: String; let userId: String }
        try await api().mutate("spaces.removeMember", Input(id: spaceId, userId: userId))
        await reloadSpaces()
    }

    // MARK: Folders

    func createFolder(in spaceId: String, parentId: String?, named name: String) async throws -> String {
        struct Input: Encodable {
            let spaceId: String
            let parentId: String?
            let name: String

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(spaceId, forKey: .spaceId)
                try container.encode(parentId, forKey: .parentId)
                try container.encode(name, forKey: .name)
            }

            enum CodingKeys: String, CodingKey { case spaceId, parentId, name }
        }
        let folder: Created = try await api().mutate(
            "folders.create", Input(spaceId: spaceId, parentId: parentId, name: name), as: Created.self)
        await reloadSpaces()
        return folder.id
    }

    func renameFolder(_ id: String, to name: String) async throws {
        try await api().mutate("folders.rename", Named(id: id, name: name))
        await reloadSpaces()
    }

    /// Deletes a folder. What was in it moves up to its parent.
    func deleteFolder(_ id: String) async throws {
        try await api().mutate("folders.delete", Id(id: id))
        await reloadSpaces()
    }

    func access(ofFolder id: String) async throws -> ServerFolderAccess {
        try await api().query("folders.access", Id(id: id))
    }

    /// Opens a folder to its whole space, or restricts it to these members.
    func setAccess(ofFolder id: String, restricted: Bool, memberIds: [String]) async throws {
        struct Input: Encodable { let id: String; let restricted: Bool; let memberIds: [String] }
        try await api().mutate("folders.setAccess", Input(id: id, restricted: restricted, memberIds: memberIds))
        await reloadSpaces()
    }

    // MARK: Links

    /// The note's links that still work, newest first.
    func links(_ thread: Library.Thread) async throws -> [ServerLink] {
        guard let entry = published[thread.id] else { return [] }
        let links: [ServerLink] = try await api().query("notes.links", Id(id: entry.id))
        return links.filter { $0.revokedAt == nil }
    }

    func turnOff(_ link: ServerLink, of thread: Library.Thread) async throws {
        guard let entry = published[thread.id] else { return }
        struct Input: Encodable { let id: String; let token: String }
        try await api().mutate("notes.revokeLink", Input(id: entry.id, token: link.id))
    }

    func url(of link: ServerLink) -> URL {
        NotesServer.url("/s/\(link.id)")
    }
}
