import Foundation
import Observation
import UIKit

/// Which notes a list shows, as the website's `notes.list` takes it.
enum NoteScope: Hashable {
    case recent
    case mine
    case folder(spaceId: String, folderId: String?)

    var input: JSON {
        switch self {
        case .recent: .object(["kind": .string("recent")])
        case .mine: .object(["kind": .string("mine")])
        case .folder(let spaceId, let folderId):
            .object(["kind": .string("folder"), "spaceId": .string(spaceId), "folderId": folderId.json])
        }
    }
}

/// Where a note is filed: only My notes with a nil space.
struct Place: Hashable {
    var spaceId: String?
    var folderId: String?
}

/// Something a page waits for before it has anything to show.
enum Load: Hashable {
    case me
    case list(NoteScope)
    case note(String)
    case devices
}

/// A Mac or iPhone signed in to this account.
struct Device: Decodable, Identifiable, Hashable {
    let id: String
    let name: String
    let kind: String
    let home: Bool
    let createdAt: Date
    let lastUsedAt: Date?
}

/// Everything the website shows, read from the same procedures with the same
/// access rules, and kept in memory so going back to a page shows it at once
/// while it refreshes. The account, the lists and the notes opened are also
/// kept on disk (see `Offline`), so they show at launch and without a
/// network. Changes show straight away and are undone if the server refuses
/// them.
@MainActor
@Observable
final class Library {
    private(set) var me: ServerMe?
    private(set) var lists: [NoteScope: [SharedNoteSummary]] = [:]
    private(set) var notes: [String: SharedNote] = [:]
    private(set) var links: [String: [ServerLink]] = [:]
    private(set) var myCount: Int?
    private(set) var devices: [Device]?
    /// Loads that failed and haven't worked since. A page with nothing to
    /// show offers Retry for one of these, where it would otherwise wait.
    private(set) var failed: Set<Load> = []
    /// A short message at the bottom of the screen, such as "Link copied".
    private(set) var toast: String?

    @ObservationIgnored let account: Account
    /// Called with the account's beacon key when it's known, and nil after signing out.
    @ObservationIgnored var onBeaconKey: ((Data?) -> Void)?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    /// The copy on disk for the account signed in now.
    @ObservationIgnored private var offline: Offline?
    /// Lists shown since launch. Only these are refreshed, so the ones that
    /// came from disk and haven't been looked at cost nothing.
    @ObservationIgnored private var opened: Set<NoteScope> = []

    init(account: Account) {
        self.account = account
        guard let store = store() else {
            // Signed out while the app wasn't on screen to clear it.
            Offline.removeAll()
            return
        }
        if let saved = store.account() {
            me = saved.me
            myCount = saved.myCount
        }
        lists = store.lists()
        store.trim()
    }

    var spaces: [ServerSpace] { me?.spaces ?? [] }

    func space(_ id: String?) -> ServerSpace? {
        spaces.first { $0.id == id }
    }

    func show(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { toast = nil }
        }
    }

    /// Why a request gave nothing back.
    private enum Stopped: Error {
        case signedOut
        case cancelled
        /// The server refused, with its status, or with nil it wasn't reached.
        case failed(status: Int?, message: String)
    }

    /// Runs a request, signing out when the token stopped working.
    private func attempt<T>(_ work: (NotesServer) async throws -> T) async -> Result<T, Stopped> {
        guard let server = account.server else { return .failure(.signedOut) }
        do {
            let value = try await work(server)
            // Signed out, or in as someone else, while it was on its way.
            // What came back is the other account's and is kept nowhere.
            guard account.server?.token == server.token else { return .failure(.cancelled) }
            return .success(value)
        } catch NotesServer.Failure.signedOut {
            // Only the account that asked is signed out, not one signed in since.
            if account.server?.token == server.token { account.signedOut() }
            return .failure(.signedOut)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let error as URLError where error.code == .cancelled {
            return .failure(.cancelled)
        } catch NotesServer.Failure.server(let status, let message) {
            return .failure(.failed(status: status, message: message))
        } catch {
            return .failure(.failed(status: nil, message: error.localizedDescription))
        }
    }

    /// Reads something a page shows. A failure is remembered, and only said
    /// out loud when the person asked for the load, by pulling down or Retry:
    /// loads the app starts itself leave whatever is on screen alone.
    private func read<T>(
        _ load: Load, announce: Bool, _ work: (NotesServer) async throws -> T
    ) async -> Result<T, Stopped> {
        // Back to waiting, for a page with nothing else to show.
        if announce, failed.contains(load) { failed.remove(load) }
        let result = await attempt(work)
        switch result {
        case .success:
            if failed.contains(load) { failed.remove(load) }
        case .failure(.failed(_, let message)):
            failed.insert(load)
            if announce { show(message) }
        case .failure:
            break
        }
        return result
    }

    /// Runs a request and shows anything that went wrong.
    @discardableResult
    private func run<T>(_ work: (NotesServer) async throws -> T) async -> T? {
        switch await attempt(work) {
        case .success(let value): return value
        case .failure(.failed(_, let message)): show(message)
        case .failure: break
        }
        return nil
    }

    func clear() {
        BeaconKey.delete()
        onBeaconKey?(nil)
        me = nil
        lists = [:]
        notes = [:]
        links = [:]
        myCount = nil
        devices = nil
        failed = []
        opened = []
        offline = nil
        Offline.removeAll()
    }

    /// The copy on disk for the account signed in now. Nil when signed out.
    private func store() -> Offline? {
        guard let token = account.server?.token else {
            offline = nil
            return nil
        }
        if offline?.token != token { offline = Offline(token: token) }
        return offline
    }

    private func saveAccount() {
        guard let me else { return }
        store()?.save(Offline.SavedAccount(me: me, myCount: myCount))
    }

    // MARK: - Reading

    /// Catches up with the server: the account, and every list already
    /// shown, so notes synced while the app was away appear without a pull.
    func refresh(announce: Bool = false) async {
        async let me: Void = loadMe(announce: announce)
        async let lists: Void = reloadLists(announce: announce)
        _ = await (me, lists)
    }

    func loadMe(announce: Bool = false) async {
        guard case .success(let fresh) = await read(.me, announce: announce, { try await $0.get("/api/mac/me", as: ServerMe.self) })
        else { return }
        me = fresh
        saveAccount()
        // Kept in the keychain, for when the app starts in the background.
        if let server = account.server {
            onBeaconKey?(await BeaconKey.refresh(from: server))
        }
    }

    private func loadCount() async {
        // Only a number beside My notes, so a failure isn't worth a message.
        if case .success(let count) = await attempt({ try await $0.query("notes.count", JSON.null, as: Int.self) }) {
            myCount = count
            saveAccount()
        }
    }

    func load(_ scope: NoteScope, announce: Bool = false) async {
        opened.insert(scope)
        let result = await read(.list(scope), announce: announce) {
            try await $0.query("notes.list", scope.input, as: [SharedNoteSummary].self)
        }
        if case .success(let list) = result {
            lists[scope] = list
            store()?.save(list, for: scope)
        }
    }

    /// Shows the copy of a note on disk, if there is one, until the server answers.
    func restoreNote(_ id: String) {
        guard notes[id] == nil, let saved = store()?.note(id) else { return }
        notes[id] = saved
    }

    func loadNote(_ id: String, announce: Bool = false) async {
        restoreNote(id)
        let result = await read(.note(id), announce: announce) {
            try await $0.get("/api/mac/notes/\(id)", as: SharedNote.self)
        }
        switch result {
        case .success(let note):
            notes[id] = note
            store()?.save(note)
        case .failure(.failed(let status, _)):
            // Deleted, or the viewer can no longer see it, so the copy goes too.
            if status == 403 || status == 404 {
                notes[id] = nil
                store()?.remove(noteId: id)
            }
        case .failure:
            break
        }
    }

    /// Lists shown since launch, refreshed after something moved.
    private func reloadLists(announce: Bool = false) async {
        for scope in opened { await load(scope, announce: announce) }
        await loadCount()
    }

    /// Notes and transcript lines that match what was typed. Nil when the
    /// server couldn't be asked, or a newer search took this one's place.
    func search(_ query: String) async -> SearchResults? {
        let input = JSON.object(["query": .string(query)])
        switch await attempt({ try await $0.query("notes.search", input, as: SearchResults.self) }) {
        case .success(let results): return results
        // A server from before there was search has no such procedure.
        case .failure(.failed(status: 404, _)): return SearchResults()
        case .failure: return nil
        }
    }

    // MARK: - Notes

    /// Moves one of the viewer's notes to a space or folder, or back to only My notes.
    func move(_ noteId: String, to place: Place) async {
        let previousLists = lists
        let previousNote = notes[noteId]
        for (scope, items) in lists {
            lists[scope] = items.map { item in
                guard item.id == noteId else { return item }
                return item.moved(to: place)
            }
        }
        if let note = notes[noteId] { notes[noteId] = note.moved(to: place, in: space(place.spaceId)) }
        let input = JSON.object(["id": .string(noteId), "spaceId": place.spaceId.json, "folderId": place.folderId.json])
        let done: NotesServer.Empty? = await run { try await $0.mutate("notes.move", input) }
        if done == nil {
            lists = previousLists
            notes[noteId] = previousNote
        }
        await reloadLists()
        await loadMe()
    }

    /// Says a person in a note is the viewer, or takes it back.
    func claim(_ handle: String, in noteId: String, _ claimed: Bool) async {
        let previous = notes[noteId]
        if let note = previous, let user = me?.user {
            notes[noteId] = note.claiming(handle, claimed ? user : nil)
        }
        let input = JSON.object(["id": .string(noteId), "handle": .string(handle), "claimed": .bool(claimed)])
        let done: NotesServer.Empty? = await run { try await $0.mutate("notes.claim", input) }
        if done == nil { notes[noteId] = previous }
        await loadNote(noteId)
        await reloadLists()
    }

    /// The note's share links, for its Share menu. Opening a note loads
    /// them, so a failure isn't said out loud: offline, the note would
    /// otherwise open with an error the person didn't ask for.
    func loadLinks(_ noteId: String) async {
        let input = JSON.object(["id": .string(noteId)])
        if case .success(let fresh) = await attempt({ try await $0.query("notes.links", input, as: [ServerLink].self) }) {
            links[noteId] = fresh
        }
    }

    /// Makes or reuses a share link and copies it.
    func copyLink(_ noteId: String, access: String, transcript: Bool) async {
        struct Made: Decodable { let token: String }
        let input = JSON.object(["id": .string(noteId), "access": .string(access), "transcript": .bool(transcript)])
        guard let made: Made = await run({ try await $0.mutate("notes.createLink", input, as: Made.self) }) else { return }
        copy(NotesServer.url("/s/\(made.token)").absoluteString, "Link copied")
        await loadLinks(noteId)
    }

    func revokeLink(_ token: String, of noteId: String) async {
        let previous = links[noteId]
        links[noteId] = previous?.filter { $0.id != token }
        let input = JSON.object(["id": .string(noteId), "token": .string(token)])
        let done: NotesServer.Empty? = await run { try await $0.mutate("notes.revokeLink", input) }
        if done == nil { links[noteId] = previous }
        await loadLinks(noteId)
    }

    func copy(_ text: String, _ message: String = "Copied") {
        UIPasteboard.general.string = text
        show(message)
    }

    // MARK: - Spaces

    func createSpace(named name: String) async -> String? {
        struct Created: Decodable { let id: String }
        let created: Created? = await run {
            try await $0.mutate("spaces.create", JSON.object(["name": .string(name)]), as: Created.self)
        }
        await loadMe()
        return created?.id
    }

    func renameSpace(_ id: String, to name: String) async {
        await mutate("spaces.rename", ["id": .string(id), "name": .string(name)])
        await loadMe()
    }

    func deleteSpace(_ id: String) async {
        await mutate("spaces.delete", ["id": .string(id)])
        await loadMe()
        await reloadLists()
    }

    func members(of spaceId: String) async -> ServerMembers? {
        await run { try await $0.query("spaces.members", JSON.object(["id": .string(spaceId)])) }
    }

    @discardableResult
    func invite(_ email: String, to spaceId: String) async -> Bool {
        await mutate("spaces.invite", ["id": .string(spaceId), "email": .string(email)])
    }

    func cancelInvite(_ email: String, in spaceId: String) async {
        await mutate("spaces.cancelInvite", ["id": .string(spaceId), "email": .string(email)])
    }

    func setRole(_ role: String, of userId: String, in spaceId: String) async {
        await mutate("spaces.setRole", ["id": .string(spaceId), "userId": .string(userId), "role": .string(role)])
    }

    /// Removes someone, or leaves when it's the viewer.
    func remove(_ userId: String, from spaceId: String) async {
        await mutate("spaces.removeMember", ["id": .string(spaceId), "userId": .string(userId)])
        await loadMe()
    }

    // MARK: - Folders

    func createFolder(in spaceId: String, parentId: String?, named name: String) async -> String? {
        struct Created: Decodable { let id: String }
        let input = JSON.object(["spaceId": .string(spaceId), "parentId": parentId.json, "name": .string(name)])
        let created: Created? = await run { try await $0.mutate("folders.create", input, as: Created.self) }
        await loadMe()
        return created?.id
    }

    func renameFolder(_ id: String, to name: String) async {
        await mutate("folders.rename", ["id": .string(id), "name": .string(name)])
        await loadMe()
    }

    func deleteFolder(_ id: String) async {
        await mutate("folders.delete", ["id": .string(id)])
        await loadMe()
        await reloadLists()
    }

    func access(of folderId: String) async -> ServerFolderAccess? {
        await run { try await $0.query("folders.access", JSON.object(["id": .string(folderId)])) }
    }

    func setAccess(of folderId: String, restricted: Bool, memberIds: [String]) async {
        await mutate(
            "folders.setAccess",
            ["id": .string(folderId), "restricted": .bool(restricted), "memberIds": .array(memberIds.map(JSON.string))])
        await loadMe()
    }

    // MARK: - Devices

    func loadDevices(announce: Bool = false) async {
        let result = await read(.devices, announce: announce) {
            try await $0.query("devices.list", JSON.null, as: [Device].self)
        }
        if case .success(let fresh) = result { devices = fresh }
    }

    func makeHome(_ deviceId: String) async {
        let previous = devices
        devices = devices?.map {
            $0.kind == "mac"
                ? Device(id: $0.id, name: $0.name, kind: $0.kind, home: $0.id == deviceId, createdAt: $0.createdAt, lastUsedAt: $0.lastUsedAt)
                : $0
        }
        if !(await mutate("devices.setHome", ["id": .string(deviceId)])) { devices = previous }
        await loadDevices()
    }

    func disconnect(_ deviceId: String) async {
        devices = devices?.filter { $0.id != deviceId }
        await mutate("devices.revoke", ["id": .string(deviceId)])
        await loadDevices()
    }

    @discardableResult
    private func mutate(_ procedure: String, _ input: [String: JSON]) async -> Bool {
        let done: NotesServer.Empty? = await run { try await $0.mutate(procedure, JSON.object(input)) }
        return done != nil
    }
}

// MARK: - Local changes

extension SharedNoteSummary {
    func moved(to place: Place) -> SharedNoteSummary {
        SharedNoteSummary(
            id: id, title: title, spaceId: place.spaceId, folderId: place.spaceId == nil ? nil : place.folderId,
            ownerId: ownerId, ownerName: ownerName, startedAt: startedAt, durationSeconds: durationSeconds,
            people: people, faces: faces)
    }
}

extension SharedNote {
    func moved(to place: Place, in space: ServerSpace?) -> SharedNote {
        SharedNote(
            id: id, title: title, body: body, ownerId: ownerId, ownerName: ownerName, spaceId: place.spaceId,
            spaceName: space?.name, folderId: place.spaceId == nil ? nil : place.folderId, startedAt: startedAt,
            durationSeconds: durationSeconds, transcript: transcript, people: people)
    }

    /// The viewer says they are this person, or with nil, that they aren't.
    func claiming(_ handle: String, _ user: ServerUser?) -> SharedNote {
        let people = people.map { person -> Person in
            guard person.handle == handle else { return person }
            return Person(
                handle: person.handle,
                name: user.map { String($0.displayName.split(separator: " ").first ?? "") } ?? person.label,
                label: person.label,
                isOwner: person.isOwner, memberId: user?.id, linkedBy: user == nil ? nil : "claim",
                fullName: user?.displayName ?? person.label)
        }
        var claimed = SharedNote(
            id: id, title: title, body: body, ownerId: ownerId, ownerName: ownerName, spaceId: spaceId,
            spaceName: spaceName, folderId: folderId, startedAt: startedAt, durationSeconds: durationSeconds,
            transcript: transcript, people: people)
        claimed.sourceKey = sourceKey
        claimed.unsorted = unsorted
        return claimed
    }
}

extension ServerSpace {
    /// From the top folder down to this one.
    func pathTo(_ folderId: String?) -> [ServerFolder] {
        var path: [ServerFolder] = []
        var next = folderId
        while let id = next, let folder = folders.first(where: { $0.id == id }), path.count < 64 {
            path.insert(folder, at: 0)
            next = folder.parentId
        }
        return path
    }

    /// Every folder with how deep it is, in the order the sidebar shows them.
    var folderTree: [(folder: ServerFolder, depth: Int)] {
        func walk(_ parent: String?, _ depth: Int) -> [(ServerFolder, Int)] {
            children(of: parent).flatMap { [($0, depth)] + walk($0.id, depth + 1) }
        }
        return walk(nil, 0).map { (folder: $0.0, depth: $0.1) }
    }
}
