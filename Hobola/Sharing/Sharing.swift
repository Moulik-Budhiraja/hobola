import AppKit
import Foundation
import Observation

/// Signing in to the notes server, syncing notes, and reading what others
/// shared. Every note syncs to the owner's My notes, with its transcript
/// before its note is written, and goes out again when it changes here. So
/// does speech not sorted into a topic yet. Adding it to a space also shows it to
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
            case .signedIn: "Anyone signed in here"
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
    /// Lightweight metadata for every note this account can see on the server,
    /// by server ID. Full note bodies and transcripts stay on disk until needed.
    private(set) var copies: [String: SharedNoteMeta] = [:] { didSet { copiesVersion += 1 } }
    /// Goes up whenever the kept notes change, so search knows to index again.
    private(set) var copiesVersion = 0
    private(set) var isSignedIn = ServerToken.load() != nil
    private(set) var isSigningIn = false
    /// Thread IDs to their published copies.
    private(set) var published: [Int: Published] = [:] {
        didSet {
            if oldValue.count != published.count
                || oldValue.contains(where: { key, old in
                    guard let now = published[key] else { return true }
                    return now.id != old.id || now.spaceId != old.spaceId || now.folderId != old.folderId
                })
            {
                publishedMappingVersion += 1
            }
        }
    }
    @ObservationIgnored private var publishedMappingVersion = 0
    private(set) var lastError: String?
    /// Where the agent thinks each private note belongs, by thread ID, and
    /// what the owner said to that. Changed only in `Sharing+Suggestions`.
    var suggestions: [Int: FolderSuggestion] = FolderSuggestion.load()
    /// iPhone recordings this Mac transcribes when it's the home Mac.
    let inbox = RecordingInbox()
    /// Carries out what connected apps ask of this Mac.
    let relay = AgentRelay()

    @ObservationIgnored weak var model: AppModel? {
        didSet {
            inbox.model = model
            relay.model = model
        }
    }
    @ObservationIgnored private var pendingState: String?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var isSyncing = false
    @ObservationIgnored private var isRefreshingCopies = false
    @ObservationIgnored private var hasLoadedCopies = false
    /// The run asking the agent where new notes belong, while there is one.
    @ObservationIgnored var suggesting: Task<Void, Never>?
    @ObservationIgnored var lastSuggestionFailure: Date?

    /// Tells this Mac's notes apart from the same topic numbers on another Mac.
    let installId: String = {
        let key = ServerProfile.current.key("sharingInstallId")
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
            beaconKey = BeaconKey.load()
        }
    }

    /// Loads workspace note metadata from disk on demand (window open, search, sync).
    func ensureCopiesLoaded() {
        guard isSignedIn, !hasLoadedCopies else { return }
        copies = WorkspaceCopy.loadMeta()
        hasLoadedCopies = true
    }

    /// Drops cached workspace note metadata when idle and the main window is closed.
    func releaseCopies() {
        guard hasLoadedCopies, !isSyncing, !isRefreshingCopies, suggesting == nil else { return }
        if !copies.isEmpty { copies = [:] }
        hasLoadedCopies = false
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
        if !NSWorkspace.shared.open(components.url!) {
            cancelSignIn()
            lastError = "Could not open the browser."
        }
    }

    func cancelSignIn() {
        pendingState = nil
        isSigningIn = false
    }

    /// hobola://auth?token=…&state=…
    func handle(_ url: URL) {
        guard url.scheme == "hobola", url.host == "auth",
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
            let token = items.first(where: { $0.name == "token" })?.value,
            let state = items.first(where: { $0.name == "state" })?.value,
            state == pendingState
        else { return }
        cancelSignIn()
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
        relay.model = model
        relay.start(self)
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
        hasLoadedCopies = false
        WorkspaceCopy.remove()
        BeaconKey.delete()
        beaconKey = nil
        forgetSuggestions()
    }

    /// Reloads spaces, folders and members, and the notes that changed, after
    /// a change here or on the web. Returns why the spaces couldn't be fetched.
    @discardableResult
    func reloadSpaces() async -> String? {
        guard let server else { return "Hobola isn't signed in to the notes server on this Mac." }
        do {
            me = try await WorkspaceCopy.fetchMe(server)
        } catch {
            return error.localizedDescription
        }
        await refreshCopies()
        return nil
    }

    /// Brings the copy of the server's notes up to date.
    func refreshCopies() async {
        guard let server, !isRefreshingCopies else { return }
        isRefreshingCopies = true
        defer { isRefreshingCopies = false }
        ensureCopiesLoaded()
        if let fresh = try? await WorkspaceCopy.refresh(copies, from: server) {
            copies = fresh
            hasLoadedCopies = true
        }
    }

    /// Reloads spaces and members, catches up with changes made on the web,
    /// links people others claimed, and resends notes that changed here.
    func sync() async {
        guard let server, !isSyncing else { return }
        HangWatch.mark("sync")
        isSyncing = true
        defer {
            isSyncing = false
            model?.scheduleLibraryReleaseIfIdle()
        }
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
            suggestFolders()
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
    /// Each note is first compared by a cheap stamp of what it's built from,
    /// and only built when that changed. Stamping still goes through every
    /// line of every note, and building a note through all of its lines, so
    /// both happen off the main thread, from a copy of the model.
    ///
    /// Nothing is stamped or built while a merge or rename can still be
    /// undone for free, so its notes don't go out twice.
    @ObservationIgnored private var lastSyncedVersion: (inputs: Int, ownerId: String?, publishedVersion: Int)?

    private func syncNotes(_ server: NotesServer) async {
        guard let model, !model.speakers.isEmpty else { return }
        guard await waitOutHoldOff(model) != nil else { return }
        let version = (model.libraryInputVersion, me?.user.id, publishedMappingVersion)
        if let last = lastSyncedVersion, last == version { return }
        await unpublishSorted(model)
        var syncedInputs = model.libraryInputVersion
        var syncedPublished = publishedMappingVersion
        var changed = await changedNotes(model)
        var stamped = false
        var allSent = true
        var skipped = false
        while let id = changed.first {
            // A change made while the last note was being sent waits too, and
            // the list is made again: a rename can change notes it left out.
            guard let waited = await waitOutHoldOff(model) else { return }
            if waited {
                syncedInputs = model.libraryInputVersion
                syncedPublished = publishedMappingVersion
                changed = await changedNotes(model)
                continue
            }
            changed.removeFirst()
            // Built from the note as it is now, not from the list above.
            // Forget can run between two of these, and a note it removed must
            // not be sent.
            let entry = published[id]
            guard let built = await payload(for: id, spaceId: entry?.spaceId, folderId: entry?.folderId, model: model)
            else { continue }
            // Renamed or merged while it was being built: wait that out and build it again.
            if model.holdOff.remaining() > 0 {
                changed.insert(id, at: 0)
                continue
            }
            // Moved while it was being built: the next sync sends it where it is now.
            guard published[id]?.spaceId == entry?.spaceId, published[id]?.folderId == entry?.folderId else {
                skipped = true
                continue
            }
            if let entry, entry.stamp == built.stamp { continue }
            if built.payload.contentHash == entry?.contentHash {
                published[id]?.stamp = built.stamp
                stamped = true
            } else if (try? await send(built.payload, threadId: id, server: server)) != nil {
                published[id]?.stamp = built.stamp
                stamped = true
            } else {
                allSent = false
            }
        }
        if stamped { save() }
        // Only cache the version that was actually stamped and uploaded; if any
        // input or published-ID mapping changed during the pass, leave another
        // sync due so linked notes get their updated targets.
        if allSent && !skipped
            && model.libraryInputVersion == syncedInputs
            && publishedMappingVersion == syncedPublished
            && me?.user.id == version.1
        {
            lastSyncedVersion = (syncedInputs, me?.user.id, syncedPublished)
        }
    }

    /// Takes down the copy of "Not sorted yet" once none of it is left
    /// unsorted: all of it went into topics or was filed as noise.
    private func unpublishSorted(_ model: AppModel) async {
        // Before launch has read the lines, the library is empty because nothing was read.
        guard published[Library.unsortedId] != nil, model.hasLoaded else { return }
        guard await model.currentLibrary().thread(Library.unsortedId) == nil else { return }
        await unpublish([Library.unsortedId])
    }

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

    /// The notes whose stamp differs from what was last sent, stamped off the main thread.
    private func changedNotes(_ model: AppModel) async -> [Int] {
        let source = await source(model)
        let sentStamps = published.mapValues(\.stamp)
        return await Task.detached(priority: .utility) {
            let started = DispatchTime.now().uptimeNanoseconds
            defer { HangWatch.markIfSlow("sync stamps (background)", since: started) }
            let stamps = SyncStamp(source: source)
            return source.library.threads.compactMap { thread in
                guard !thread.lines.isEmpty else { return nil }
                return sentStamps[thread.id].flatMap { $0 } == stamps.stamp(thread) ? nil : thread.id
            }
        }.value
    }

    /// A copy of what notes are built from, with the library as it is now.
    /// `currentLibrary()` only includes changes made before it was called,
    /// so a Forget made while it waited sends it round again: a library that
    /// still has forgotten lines must never be what a note is built from.
    private func source(_ model: AppModel) async -> SyncSource {
        var library: Library
        repeat {
            let forgets = model.forgetCount
            library = await model.currentLibrary()
            if model.forgetCount == forgets { break }
        } while true
        return SyncSource(model: model, library: library, publishedIds: published.mapValues(\.id), ownerMemberId: me?.user.id)
    }

    /// A note's payload and stamp, built off the main thread from the note
    /// as it is now. A note that changed while it was being built, such as
    /// by Forget or a new line, is built again, so what's returned is never
    /// older than the moment it's returned. Nil once the note is gone, or if
    /// it keeps changing faster than it can be built; the next sync tries again.
    private func payload(for id: Int, spaceId: String?, folderId: String?, model: AppModel) async
        -> (payload: NotePayload, stamp: String)?
    {
        let key = sourceKey(id)
        return await SyncSource.checked(
            snapshot: { await source(model) },
            build: { source in
                guard let thread = source.library.thread(id) else { return nil }
                return (
                    payload: NotePayload(
                        thread: thread, source: source, sourceKey: key, spaceId: spaceId, folderId: folderId),
                    stamp: SyncStamp(source: source).stamp(thread)
                )
            },
            unchanged: { then, now in then.builds(id, sameAs: now) })
    }

    // MARK: - Forgetting

    /// Notes Forget removed entirely, whose copies on the server still have
    /// to go. Kept until the server confirms, so it survives being offline.
    private static let forgottenKey = ServerProfile.current.key("forgottenPublishedNotes")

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
        if let model, await model.currentLibrary().thread(threadId) == nil {
            await unpublish([threadId])
            throw CancellationError()
        }
        return entry
    }

    /// The newest move asked for each note, and the move of it being sent.
    @ObservationIgnored private var latestMove: [Int: Int] = [:]
    @ObservationIgnored private var moving: [Int: Task<String?, Never>] = [:]
    /// Where each note being moved was last confirmed by the server: what a
    /// failed move puts back. A skipped move never reached the server, so the
    /// place it showed can't be put back.
    @ObservationIgnored private var confirmed: [Int: (entry: Published?, copy: SharedNoteMeta?)] = [:]

    /// Moves a note to a space or folder, or back to only My notes with a nil space.
    /// Shows the move at once and puts it back if the server refuses it.
    ///
    /// Moves of one note go to the server one at a time, in the order they
    /// were asked for. A move that a newer one replaced before it was sent
    /// is skipped, and one that fails after a newer one was asked for leaves
    /// the newer one showing, so an older move never undoes a newer one.
    ///
    /// Returns why the move didn't happen, or nil once the server has it.
    @discardableResult
    func move(_ thread: Library.Thread, to spaceId: String?, folderId: String?) async -> String? {
        guard let server, let model else { return "Hobola isn't signed in to the notes server on this Mac." }
        let number = (latestMove[thread.id] ?? 0) + 1
        latestMove[thread.id] = number
        let previous = published[thread.id]
        let previousCopy = previous.flatMap { copies[$0.id] }
        // With no move of this note in flight, what shows now is what the server has.
        if moving[thread.id] == nil { confirmed[thread.id] = (previous, previousCopy) }
        if var entry = previous {
            entry.spaceId = spaceId
            entry.folderId = spaceId == nil ? nil : folderId
            published[thread.id] = entry
            copies[entry.id] = previousCopy?.moved(to: spaceId, folderId: entry.folderId, in: spaceId.flatMap(space))
        }
        let before = moving[thread.id]
        let replaced = "Another move of this note, asked for after this one, went instead."
        let task = Task { [weak self] () -> String? in
            _ = await before?.value
            guard let self else { return "Hobola stopped before the note moved." }
            @MainActor func isLatest() -> Bool { self.latestMove[thread.id] == number }
            guard isLatest() else { return replaced }
            do {
                guard let built = await self.payload(for: thread.id, spaceId: spaceId, folderId: folderId, model: model)
                else {
                    // Gone means forgotten; otherwise it kept changing, so the move is put back.
                    if await model.currentLibrary().thread(thread.id) == nil { throw CancellationError() }
                    throw NotesServer.Failure.server(status: 0, message: "The note changed while it was moving. Try again.")
                }
                // Replaced by a newer move while it was built, which goes next.
                guard isLatest() else { return replaced }
                let sent = try await self.send(built.payload, threadId: thread.id, server: server)
                self.confirmed[thread.id] = (sent, self.copies[sent.id]?.moved(to: sent.spaceId, folderId: sent.folderId, in: sent.spaceId.flatMap(self.space)))
                self.lastError = nil
                await self.refreshCopies()
                return nil
            } catch is CancellationError {
                // The note was forgotten while it moved, and is already taken down.
                return "The note was deleted while it moved."
            } catch {
                guard isLatest() else { return replaced }
                let back = self.confirmed[thread.id] ?? (previous, previousCopy)
                self.published[thread.id] = back.entry
                if let entry = back.entry { self.copies[entry.id] = back.copy }
                self.lastError = error.localizedDescription
                return error.localizedDescription
            }
        }
        moving[thread.id] = task
        let failure = await task.value
        if moving[thread.id] == task {
            moving[thread.id] = nil
            confirmed[thread.id] = nil
        }
        return failure
    }

    /// Makes a folder in a space, at the top or inside another folder, and
    /// moves the note into it. Returns why it didn't, as `move` does.
    @discardableResult
    func moveToNewFolder(
        _ thread: Library.Thread, spaceId: String, parentId: String? = nil, name: String
    ) async -> String? {
        guard let server else { return "Hobola isn't signed in to the notes server on this Mac." }
        struct Body: Encodable { let spaceId: String; let parentId: String?; let name: String }
        struct Created: Decodable { let id: String }
        do {
            let folder: Created = try await server.send(
                "POST", "/api/mac/folders", body: Body(spaceId: spaceId, parentId: parentId, name: name))
            let failure = await move(thread, to: spaceId, folderId: folder.id)
            // The new folder shows in the menus. Failing that, the next sync brings it.
            if let fresh = try? await WorkspaceCopy.fetchMe(server) { me = fresh }
            return failure
        } catch {
            lastError = error.localizedDescription
            return error.localizedDescription
        }
    }

    /// Syncs a note now if it hasn't been yet, such as one still in progress.
    private func synced(_ thread: Library.Thread, server: NotesServer) async throws -> Published {
        if let entry = published[thread.id] { return entry }
        guard let model else { throw NotesServer.Failure.signedOut }
        guard let built = await payload(for: thread.id, spaceId: nil, folderId: nil, model: model) else {
            throw CancellationError()
        }
        return try await send(built.payload, threadId: thread.id, server: server)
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

    /// Copies one link to every note of a call, in order, made with this
    /// access if there isn't one yet.
    func copyCallLink(_ threads: [Library.Thread], access: LinkAccess, transcript: Bool) async {
        guard let server, threads.count > 1 else { return }
        var noteIds: [String] = []
        for thread in threads {
            guard let entry = try? await synced(thread, server: server) else { return }
            noteIds.append(entry.id)
        }
        struct Body: Encodable { let noteIds: [String]; let access: String; let transcript: Bool }
        struct Link: Decodable { let url: String }
        do {
            let link: Link = try await server.send(
                "POST", "/api/mac/links", body: Body(noteIds: noteIds, access: access.rawValue, transcript: transcript))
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

    /// "Acme / Hobola" for a note in a space.
    func location(of thread: Library.Thread) -> String? {
        guard let entry = published[thread.id], let spaceId = entry.spaceId, let space = space(spaceId) else { return nil }
        return space.path(to: entry.folderId)
    }

    // MARK: - Reading

    /// The notes kept for a space, newest first.
    func notes(inSpace spaceId: String) -> [SharedNoteSummary] {
        ensureCopiesLoaded()
        return copies.values.filter { $0.spaceId == spaceId }.sorted { $0.startedAt > $1.startedAt }.map(SharedNoteSummary.init)
    }

    /// Reads the locally kept note JSON from disk, if present.
    func localNote(_ id: String) -> SharedNote? {
        if hasLoadedCopies, copies[id] == nil { return nil }
        return WorkspaceCopy.loadNote(id)
    }

    /// A kept note, or one fetched now when it isn't kept yet, such as from a link.
    func note(_ id: String) async throws -> SharedNote {
        if let local = localNote(id) { return local }
        guard let server else { throw NotesServer.Failure.signedOut }
        let note: SharedNote = try await server.get("/api/mac/notes/\(id)")
        await refreshCopies()
        return localNote(id) ?? note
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
