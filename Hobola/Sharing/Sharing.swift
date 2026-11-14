import AppKit
import Foundation
import Observation

/// Signing in to the notes server, syncing notes, and reading what others
/// shared. Every note with a written note syncs to the owner's My notes, and
/// goes out again when it changes here. Adding it to a space also shows it to
/// the space's members. People others claimed in these notes are linked here too.
@MainActor
@Observable
final class Sharing {
    struct Published: Codable, Hashable {
        let id: String
        /// Nil while it's only in My notes.
        var spaceId: String?
        var folderId: String?
        var contentHash: String
        /// `SyncStamp` of the note as it was sent. While it matches, the note
        /// hasn't changed and isn't built again to check.
        var stamp: String? = nil
    }

    enum LinkAccess: String, CaseIterable {
        case space, signedIn, `public`

        var title: String {
            switch self {
            case .space: "People Who Can See It"
            case .signedIn: "Anyone at proletic.co"
            case .public: "Anyone with the Link"
            }
        }
    }

    /// Kept on disk with the notes, so spaces show before the first sync and offline.
    private(set) var me: ServerMe?
    /// What the Bluetooth beacon is made from, kept in the keychain.
    @ObservationIgnored private(set) var beaconKey: Data? {
        didSet { if beaconKey != oldValue { model?.updateBeacon() } }
    }
    /// Every note this account can see on the server, by server ID, as kept
    /// in `WorkspaceCopy`.
    private(set) var copies: [String: SharedNote] = [:] { didSet { copiesVersion += 1 } }
    /// Goes up whenever the kept notes change, so search knows to index again.
    private(set) var copiesVersion = 0
    private(set) var isSignedIn = ServerToken.load() != nil
    private(set) var isSigningIn = false
    /// Thread IDs to their published copies.
    private(set) var published: [Int: Published] = [:]
    private(set) var lastError: String?
    /// iPhone recordings this Mac transcribes when it's the home Mac.
    let inbox = RecordingInbox()

    @ObservationIgnored weak var model: AppModel? {
        didSet { inbox.model = model }
    }
    @ObservationIgnored private var pendingState: String?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var isRefreshingCopies = false

    /// Tells this Mac's notes apart from the same topic numbers on another Mac.
    let installId: String = {
        let key = "sharingInstallId"
        if let id = UserDefaults.standard.string(forKey: key) { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: key)
        return id
    }()

    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("published.json")

    init() {
        if let data = try? Data(contentsOf: Self.fileURL),
            let stored = try? JSONDecoder().decode([String: Published].self, from: data)
        {
            published = Dictionary(uniqueKeysWithValues: stored.compactMap { key, value in Int(key).map { ($0, value) } })
        }
        if isSignedIn {
            me = WorkspaceCopy.loadMe()
            copies = WorkspaceCopy.loadNotes()
            beaconKey = BeaconKey.load()
        }
    }

    var server: NotesServer? {
        ServerToken.load().map(NotesServer.init(token:))
    }

    private func sourceKey(_ threadId: Int) -> String { "\(installId):\(threadId)" }

    private func save() {
        let stored = Dictionary(uniqueKeysWithValues: published.map { (String($0.key), $0.value) })
        try? FileManager.default.createDirectory(
            at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(stored).write(to: Self.fileURL, options: .atomic)
    }

    // MARK: - Signing in

    /// Opens /connect in the browser. After Google sign-in it sends a token back through hobola://auth.
    func signIn() {
        let state = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        pendingState = state
        isSigningIn = true
        var components = URLComponents(url: NotesServer.url("/connect"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "name", value: Host.current().localizedName ?? "Mac"),
        ]
        NSWorkspace.shared.open(components.url!)
    }

    /// hobola://auth?token=…&state=…
    func handle(_ url: URL) {
        guard url.scheme == "hobola", url.host == "auth",
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            let token = items.first(where: { $0.name == "token" })?.value,
            let state = items.first(where: { $0.name == "state" })?.value,
            state == pendingState
        else { return }
        pendingState = nil
        isSigningIn = false
        ServerToken.save(token)
        isSignedIn = true
        Task { await sync() }
    }

    func signOut() {
        let server = server
        ServerToken.delete()
        forgetAccount()
        Task { _ = try? await server?.send("POST", "/api/mac/signout", body: NotesServer.Empty(), as: NotesServer.Empty.self) }
    }

    // MARK: - Background sync

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sync()
                try? await Task.sleep(for: .seconds(120))
            }
        }
    }

    /// The copy belongs to the account, so it goes when the account does.
    private func forgetAccount() {
        isSignedIn = false
        me = nil
        copies = [:]
        WorkspaceCopy.remove()
        BeaconKey.delete()
        beaconKey = nil
    }

    /// Reloads spaces, folders and members, and the notes that changed, after
    /// a change here or on the web.
    func reloadSpaces() async {
        guard let server, let fresh = try? await WorkspaceCopy.fetchMe(server) else { return }
        me = fresh
        await refreshCopies()
    }

    /// Brings the copy of the server's notes up to date.
    func refreshCopies() async {
        guard let server, !isRefreshingCopies else { return }
        isRefreshingCopies = true
        defer { isRefreshingCopies = false }
        if let fresh = try? await WorkspaceCopy.refresh(copies, from: server) { copies = fresh }
    }

    /// Reloads spaces and members, catches up with changes made on the web,
    /// links people others claimed, and resends notes that changed here.
    func sync() async {
        guard let server, !isSyncing else { return }
        HangWatch.mark("sync")
        isSyncing = true
        defer { isSyncing = false }
        do {
            me = try await WorkspaceCopy.fetchMe(server)
            beaconKey = await BeaconKey.refresh(from: server)
            await deleteForgotten(server)
            try await reconcile(server)
            try await applyClaims(server)
            await syncNotes(server)
            await refreshCopies()
            await inbox.check(server)
            lastError = nil
        } catch NotesServer.Failure.signedOut {
            ServerToken.delete()
            forgetAccount()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Notes moved or removed on the web.
    private func reconcile(_ server: NotesServer) async throws {
        let refs: [PublishedRef] = try await server.get("/api/mac/notes")
        let byKey = Dictionary(refs.map { ($0.sourceKey, $0) }, uniquingKeysWith: { first, _ in first })
        for (threadId, entry) in published {
            guard let ref = byKey[sourceKey(threadId)] else {
                published[threadId] = nil
                continue
            }
            if ref.spaceId != entry.spaceId || ref.folderId != entry.folderId || ref.id != entry.id {
                published[threadId] = Published(
                    id: ref.id, spaceId: ref.spaceId, folderId: ref.folderId, contentHash: entry.contentHash,
                    stamp: entry.stamp)
            }
        }
        save()
    }

    /// Someone said "That's me" in one of these notes: link that voice to them
    /// here, unless it's already linked to someone.
    private func applyClaims(_ server: NotesServer) async throws {
        guard let model, !model.speakers.isEmpty else { return }
        let claims: [ServerClaim] = try await server.get("/api/mac/claims")
        for claim in claims where claim.sourceKey.hasPrefix("\(installId):") {
            guard let memberId = claim.memberId, claim.handle.hasPrefix("S"),
                let number = Int(claim.handle.dropFirst()),
                let profile = model.speakers.values.first(where: { $0.number == number }),
                let current = model.speaker(for: profile.id), current.memberId == nil, !current.isMe
            else { continue }
            model.linkMember(current.id, to: memberId)
        }
    }

    /// Sends notes the server doesn't have yet and notes that changed here.
    /// Waits until speakers have loaded, or every line would go out as "Unknown".
    ///
    /// Building what's sent for every note took two seconds on the main
    /// thread, every two minutes. So each note is first compared by a cheap
    /// stamp of what it's built from, and only built when that changed.
    /// Waits until no change made by hand can still be undone for free.
    /// True when it had to wait, nil when the sync was cancelled meanwhile.
    private func waitOutHoldOff(_ model: AppModel) async -> Bool? {
        var waited = false
        var wait = model.holdOff.remaining()
        while wait > 0 {
            waited = true
            try? await Task.sleep(for: .seconds(wait))
            if Task.isCancelled { return nil }
            wait = model.holdOff.remaining()
        }
        return waited
    }

    private func syncNotes(_ server: NotesServer) async {
        guard let model, !model.speakers.isEmpty else { return }
        // A merge or rename may still be undone, and its notes shouldn't go out twice.
        guard await waitOutHoldOff(model) != nil else { return }
        var stamps = SyncStamp(model: model, publishedIds: published.mapValues(\.id), ownerMemberId: me?.user.id)
        var stamped = false
        var stampNanos: UInt64 = 0
        defer { HangWatch.mark("sync stamps \(stampNanos / 1_000_000) ms") }
        for candidate in model.library.threads
        where !candidate.isUnsorted && (candidate.parts.last?.note != nil || published[candidate.id] != nil) {
            // The note as it is now. Forget can run between two of these,
            // and a note it removed must not be sent from the earlier list.
            // A change made while the last note was being sent waits too, and
            // the stamps are made again so they describe the names being sent.
            guard let waited = await waitOutHoldOff(model) else { return }
            if waited {
                stamps = SyncStamp(model: model, publishedIds: published.mapValues(\.id), ownerMemberId: me?.user.id)
            }
            guard let thread = model.library.thread(candidate.id) else { continue }
            let entry = published[thread.id]
            let stampStarted = DispatchTime.now().uptimeNanoseconds
            let stamp = stamps.stamp(thread)
            stampNanos += DispatchTime.now().uptimeNanoseconds - stampStarted
            if let entry, entry.stamp == stamp { continue }
            let payload = payload(thread, spaceId: entry?.spaceId, folderId: entry?.folderId, model: model)
            if payload.contentHash == entry?.contentHash {
                published[thread.id]?.stamp = stamp
                stamped = true
            } else if (try? await send(payload, threadId: thread.id, server: server)) != nil {
                published[thread.id]?.stamp = stamp
                stamped = true
            }
            // Lets the app answer clicks between notes when many changed at once.
            await Task.yield()
        }
        if stamped { save() }
    }

    // MARK: - Forgetting

    /// Notes Forget removed entirely, whose copies on the server still have
    /// to go. Kept until the server confirms, so it survives being offline.
    private static let forgottenKey = "forgottenPublishedNotes"

    /// Takes down the published copies of notes that Forget left with no
    /// lines. Nothing here builds them any more, so sync would never update them.
    func unpublish(_ threadIds: Set<Int>) async {
        let ids = threadIds.filter { published[$0] != nil }
        guard !ids.isEmpty else { return }
        let pending = Set(UserDefaults.standard.stringArray(forKey: Self.forgottenKey) ?? [])
        UserDefaults.standard.set(Array(pending.union(ids.map(sourceKey))), forKey: Self.forgottenKey)
        for id in ids {
            if let entry = published[id] {
                copies[entry.id] = nil
                WorkspaceCopy.removeNote(entry.id)
            }
            published[id] = nil
        }
        save()
        if let server { await deleteForgotten(server) }
    }

    /// Tries again for copies that couldn't be taken down, such as while offline.
    private func deleteForgotten(_ server: NotesServer) async {
        for key in UserDefaults.standard.stringArray(forKey: Self.forgottenKey) ?? [] {
            let query = key.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? key
            guard (try? await server.data("DELETE", "/api/mac/notes?sourceKey=\(query)", body: nil as NotesServer.Empty?)) != nil
            else { continue }
            // Read again before saving: another Forget may have added to the
            // list while this request was out.
            let pending = (UserDefaults.standard.stringArray(forKey: Self.forgottenKey) ?? []).filter { $0 != key }
            UserDefaults.standard.set(pending, forKey: Self.forgottenKey)
        }
    }

    // MARK: - Publishing

    private func payload(_ thread: Library.Thread, spaceId: String?, folderId: String?, model: AppModel) -> NotePayload {
        NotePayload(
            thread: thread, model: model, sourceKey: sourceKey(thread.id), spaceId: spaceId, folderId: folderId,
            publishedIds: published.mapValues(\.id), ownerMemberId: me?.user.id)
    }

    @discardableResult
    private func send(_ payload: NotePayload, threadId: Int, server: NotesServer) async throws -> Published {
        struct Created: Decodable { let id: String }
        let created: Created = try await server.send("PUT", "/api/mac/notes", body: payload)
        let entry = Published(
            id: created.id, spaceId: payload.spaceId, folderId: payload.folderId, contentHash: payload.contentHash)
        published[threadId] = entry
        save()
        // Forgotten while it was being sent, such as a first Copy Link still
        // on its way: it comes straight down again.
        if let model, model.library.thread(threadId) == nil {
            await unpublish([threadId])
            throw CancellationError()
        }
        return entry
    }

    /// Moves a note to a space or folder, or back to only My notes with a nil space.
    /// Shows the move at once and puts it back if the server refuses it.
    func move(_ thread: Library.Thread, to spaceId: String?, folderId: String?) async {
        guard let server, let model else { return }
        let previous = published[thread.id]
        let previousCopy = previous.flatMap { copies[$0.id] }
        if var entry = previous {
            entry.spaceId = spaceId
            entry.folderId = spaceId == nil ? nil : folderId
            published[thread.id] = entry
            copies[entry.id] = previousCopy?.moved(to: spaceId, folderId: entry.folderId, in: spaceId.flatMap(space))
        }
        do {
            try await send(payload(thread, spaceId: spaceId, folderId: folderId, model: model), threadId: thread.id, server: server)
            lastError = nil
            await refreshCopies()
        } catch is CancellationError {
            // The note was forgotten while it moved, and is already taken down.
        } catch {
            published[thread.id] = previous
            if let previous { copies[previous.id] = previousCopy }
            lastError = error.localizedDescription
        }
    }

    /// Makes a folder at the top of a space and moves the note into it.
    func moveToNewFolder(_ thread: Library.Thread, spaceId: String, name: String) async {
        guard let server else { return }
        struct Body: Encodable { let spaceId: String; let parentId: String?; let name: String }
        struct Created: Decodable { let id: String }
        do {
            let folder: Created = try await server.send(
                "POST", "/api/mac/folders", body: Body(spaceId: spaceId, parentId: nil, name: name))
            await move(thread, to: spaceId, folderId: folder.id)
            me = try await WorkspaceCopy.fetchMe(server)
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Syncs a note now if it hasn't been yet, such as one still in progress.
    private func synced(_ thread: Library.Thread, server: NotesServer) async throws -> Published {
        if let entry = published[thread.id] { return entry }
        guard let model else { throw NotesServer.Failure.signedOut }
        return try await send(payload(thread, spaceId: nil, folderId: nil, model: model), threadId: thread.id, server: server)
    }

    /// Copies a link to the note, made with this access if there isn't one yet.
    func copyLink(_ thread: Library.Thread, access: LinkAccess, transcript: Bool) async {
        guard let server, let entry = try? await synced(thread, server: server) else { return }
        struct Body: Encodable { let noteId: String; let access: String; let transcript: Bool }
        struct Link: Decodable { let url: String }
        do {
            let link: Link = try await server.send(
                "POST", "/api/mac/links",
                body: Body(noteId: entry.id, access: access.rawValue, transcript: transcript))
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(link.url, forType: .string)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func openInBrowser(_ thread: Library.Thread) async {
        guard let server, let entry = try? await synced(thread, server: server) else { return }
        NSWorkspace.shared.open(NotesServer.url("/notes/\(entry.id)"))
    }

    func space(_ id: String) -> ServerSpace? {
        me?.spaces.first { $0.id == id }
    }

    /// "Proletic / Hobola" for a note in a space.
    func location(of thread: Library.Thread) -> String? {
        guard let entry = published[thread.id], let spaceId = entry.spaceId, let space = space(spaceId) else { return nil }
        return space.path(to: entry.folderId)
    }

    // MARK: - Reading

    /// The notes kept for a space, newest first.
    func notes(inSpace spaceId: String) -> [SharedNoteSummary] {
        copies.values.filter { $0.spaceId == spaceId }.sorted { $0.startedAt > $1.startedAt }.map(SharedNoteSummary.init)
    }

    /// A kept note, or one fetched now when it isn't kept yet, such as from a link.
    func note(_ id: String) async throws -> SharedNote {
        if let note = copies[id] { return note }
        guard let server else { throw NotesServer.Failure.signedOut }
        let note: SharedNote = try await server.get("/api/mac/notes/\(id)")
        await refreshCopies()
        return copies[id] ?? note
    }

    /// Members to link a voice to, the ones whose names match what it's called here first.
    func members(matching name: String) -> [ServerUser] {
        let members = me?.members ?? []
        let words = Set(name.lowercased().split(separator: " ").map(String.init))
        func score(_ member: ServerUser) -> Int {
            let memberWords = member.displayName.lowercased().split(separator: " ").map(String.init)
            if memberWords.first.map(words.contains) == true { return 2 }
            return memberWords.contains(where: { word in words.contains { $0.hasPrefix(word) || word.hasPrefix($0) } }) ? 1 : 0
        }
        return members.sorted { (score($0), $1.displayName) > (score($1), $0.displayName) }
    }
}

extension SharedNote {
    /// The same note in another space or folder, for showing a move at once.
    fileprivate func moved(to spaceId: String?, folderId: String?, in space: ServerSpace?) -> SharedNote {
        var note = SharedNote(
            id: id, title: title, body: body, ownerId: ownerId, ownerName: ownerName, spaceId: spaceId,
            spaceName: space?.name, folderId: folderId, startedAt: startedAt, durationSeconds: durationSeconds,
            transcript: transcript, people: people)
        note.sourceKey = sourceKey
        return note
    }
}
