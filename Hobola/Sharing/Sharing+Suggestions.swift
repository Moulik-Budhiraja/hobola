import Foundation

// Suggesting a folder for a private note. After each sync, notes written
// since the last look go to `FolderSuggester`, and a note it places shows
// the folder as a dashed pill on its row and its page. Clicking the pill
// moves the note there, and dismissing it is remembered.

extension Sharing {
    static let suggestsFoldersKey = "suggestsFolders"

    /// On unless switched off in Settings.
    var suggestsFolders: Bool {
        UserDefaults.standard.object(forKey: Self.suggestsFoldersKey) as? Bool ?? true
    }

    /// A folder, or the top of a space, suggested for a note.
    struct SuggestedPlace: Hashable {
        let spaceId: String
        let folderId: String?
        /// The folder's name, or the space's.
        let title: String
        /// "Proletic / Hobola".
        let path: String
        let isRestricted: Bool
    }

    /// Where the agent suggested this note goes, while that still stands:
    /// the note is only in My notes, and the folder is still there.
    func suggestedPlace(for thread: Library.Thread) -> SuggestedPlace? {
        guard suggestsFolders, let entry = suggestions[thread.id], entry.state == .suggested,
            published[thread.id]?.spaceId == nil, let spaceId = entry.spaceId, let space = space(spaceId)
        else { return nil }
        guard let folderId = entry.folderId else {
            return SuggestedPlace(spaceId: spaceId, folderId: nil, title: space.name, path: space.name, isRestricted: false)
        }
        guard let folder = space.folders.first(where: { $0.id == folderId }) else { return nil }
        return SuggestedPlace(
            spaceId: spaceId, folderId: folderId, title: folder.name, path: space.path(to: folderId),
            isRestricted: folder.restricted == true)
    }

    /// Moves the note where it was suggested. A move the server refuses is
    /// put back, and the suggestion with it.
    func acceptSuggestion(for thread: Library.Thread) async {
        guard let place = suggestedPlace(for: thread) else { return }
        suggestions[thread.id]?.state = .accepted
        FolderSuggestion.save(suggestions)
        await move(thread, to: place.spaceId, folderId: place.folderId)
        if published[thread.id]?.spaceId == nil, suggestions[thread.id]?.state == .accepted {
            suggestions[thread.id]?.state = .suggested
            FolderSuggestion.save(suggestions)
        }
    }

    func dismissSuggestion(for thread: Library.Thread) {
        guard suggestions[thread.id]?.state == .suggested else { return }
        suggestions[thread.id]?.state = .dismissed
        FolderSuggestion.save(suggestions)
    }

    /// Suggestions are about the account's folders, so they go when it does.
    func forgetSuggestions() {
        suggesting?.cancel()
        suggesting = nil
        suggestions = [:]
        try? FileManager.default.removeItem(at: FolderSuggestion.fileURL)
    }

    /// Asks the agent about notes it hasn't looked at, unless it's already
    /// being asked. Called after each sync, when the notes are on the server
    /// and the copy of each folder's notes is up to date.
    func suggestFolders() {
        guard suggesting == nil, suggestsFolders, me != nil, let model else { return }
        if let failed = lastSuggestionFailure, Date().timeIntervalSince(failed) < FolderSuggester.retryDelay { return }
        suggesting = Task { [weak self] in
            await self?.suggest(model)
            self?.suggesting = nil
        }
    }

    private func suggest(_ model: AppModel) async {
        guard let me, !me.spaces.isEmpty else { return }
        defer { model.scheduleLibraryReleaseIfIdle() }
        let now = Date()
        // Long past the point of being looked at again, whatever came of them.
        // Done first, so they go even when there's nothing to ask about.
        let kept = suggestions.filter { now.timeIntervalSince($0.value.checkedAt) < FolderSuggester.kept }
        if kept.count != suggestions.count {
            suggestions = kept
            FolderSuggestion.save(suggestions)
        }
        ensureCopiesLoaded()
        // Nothing to offer: no need to build the library.
        guard FolderSuggester.hasEligibleFolders(spaces: me.spaces, notes: Array(copies.values)) else { return }
        await model.ensureNotesLoaded()

        // Cheap pre-check before building the full historical library: are there
        // any recent written private notes that haven't been decided yet?
        let hasCandidate = model.topics.contains { topic in
            guard model.notes[topic.id] != nil,
                let entry = published[topic.id], entry.spaceId == nil,
                now.timeIntervalSince(topic.lastLineAt) < FolderSuggester.recent
            else { return false }
            guard let known = suggestions[topic.id] else { return true }
            return known.state == .none
        }
        guard hasCandidate else { return }

        // `currentLibrary()` only includes changes made before it was called,
        // so a Forget made while it waited sends it round again: the agent
        // must never read a note that still has forgotten lines. Nothing
        // below waits before the prompt goes out, and the count is checked
        // again when the answer comes back.
        var library: Library
        var forgets: Int
        repeat {
            forgets = model.forgetCount
            library = await model.currentLibrary()
        } while model.forgetCount != forgets

        // The owner's own notes are read from that library, in folders too.
        // The server's copy of one still has what Forget removed until the
        // next sync sends it again. Other people's notes only exist as copies.
        let own = Dictionary(published.map { ($0.value.id, $0.key) }, uniquingKeysWith: { first, _ in first })
        func written(_ thread: Library.Thread) -> (people: [String], body: String) {
            let names = model.names(for: thread)
            let body = model.resolvingHandles(thread.parts.last?.note?.body ?? "", names: names) { _, title in title }
            return (thread.people.compactMap { $0.map(names.name) }, body)
        }
        guard let me = self.me else { return }
        var folders = FolderSuggester.folders(spaces: me.spaces, notes: Array(copies.values)) { copy in
            guard let threadId = own[copy.id] else {
                return WorkspaceCopy.loadNote(copy.id).flatMap(FolderSuggester.example)
            }
            guard let thread = library.thread(threadId), thread.parts.last?.note != nil else { return nil }
            let note = written(thread)
            return FolderSuggester.Example(
                title: thread.title, date: thread.start, people: note.people,
                excerpt: FolderSuggester.excerpt(note.body, limit: FolderSuggester.excerptLength))
        }
        guard !folders.isEmpty else { return }
        let choices = FolderSuggester.fingerprint(folders)
        let due = library.threads.filter { thread in
            guard !thread.isUnsorted, !thread.isLive, thread.parts.last?.note != nil,
                let entry = published[thread.id], entry.spaceId == nil,
                now.timeIntervalSince(thread.lastTalked) < FolderSuggester.recent
            else { return false }
            guard let known = suggestions[thread.id] else { return true }
            // One that belonged nowhere gets another look once there are other folders.
            return known.state == .none && known.choices != choices
        }
        .prefix(FolderSuggester.batch)
        guard !due.isEmpty else { return }

        // What the owner turned down says what a folder isn't for.
        for index in folders.indices {
            folders[index].declined = suggestions
                .filter {
                    $0.value.state == .dismissed && $0.value.spaceId == folders[index].spaceId
                        && $0.value.folderId == folders[index].folderId
                }
                .sorted { $0.value.checkedAt > $1.value.checkedAt }
                .prefix(5)
                .compactMap { library.thread($0.key)?.title }
        }

        let candidates = due.enumerated().map { index, thread in
            let note = written(thread)
            return FolderSuggester.Candidate(
                label: "N\(index + 1)", threadId: thread.id, title: thread.title, date: thread.start,
                people: note.people, body: note.body)
        }

        let prompt = FolderSuggester.prompt(folders: folders, notes: candidates)
        let report = await Task.detached(priority: .utility) { await FolderSuggester.run(prompt) }.value
        // Forget ran meanwhile, and the agent may have read what's gone.
        // The notes are still due, so the next sync asks again.
        guard !Task.isCancelled, model.forgetCount == forgets else { return }
        guard let chosen = FolderSuggester.parse(report, folders: folders, notes: candidates) else {
            lastSuggestionFailure = now
            return
        }
        lastSuggestionFailure = nil
        for candidate in candidates {
            // Moved by hand while the agent was thinking: nothing to suggest.
            guard published[candidate.threadId]?.spaceId == nil else { continue }
            if let known = suggestions[candidate.threadId], known.state != .none { continue }
            let folder = chosen[candidate.threadId] ?? nil
            suggestions[candidate.threadId] = FolderSuggestion(
                state: folder == nil ? .none : .suggested, spaceId: folder?.spaceId, folderId: folder?.folderId,
                checkedAt: now, choices: choices)
        }
        FolderSuggestion.save(suggestions)
        // More than one run's worth were waiting.
        if due.count == FolderSuggester.batch {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.suggestFolders()
            }
        }
    }
}
