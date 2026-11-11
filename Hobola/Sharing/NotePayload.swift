import CryptoKit
import Foundation

/// What syncing a note sends: its Markdown with `@S2` handles kept, the
/// transcript text, and who each handle is. Audio never leaves the Mac.
struct NotePayload: Encodable {
    struct Line: Encodable {
        let speaker: String?
        let start: String
        let text: String
        let aside: Bool

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(speaker, forKey: .speaker)
            try container.encode(start, forKey: .start)
            try container.encode(text, forKey: .text)
            try container.encode(aside, forKey: .aside)
        }

        enum CodingKeys: String, CodingKey { case speaker, start, text, aside }
    }

    struct Conversation: Encodable {
        let start: String
        let end: String
        let lines: [Line]
    }

    struct Person: Encodable {
        let handle: String
        /// What the owner calls them here, shown to others as a hint.
        let label: String
        let isOwner: Bool
        let memberId: String?

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(handle, forKey: .handle)
            try container.encode(label, forKey: .label)
            try container.encode(isOwner, forKey: .isOwner)
            try container.encode(memberId, forKey: .memberId)
        }

        enum CodingKeys: String, CodingKey { case handle, label, isOwner, memberId }
    }

    let sourceKey: String
    /// Nil keeps it in the owner's My notes only.
    let spaceId: String?
    let folderId: String?
    let title: String
    let body: String
    let startedAt: String
    let endedAt: String
    let durationSeconds: Int
    let transcript: [Conversation]
    let people: [Person]

    enum CodingKeys: String, CodingKey {
        case sourceKey, spaceId, folderId, title, body, startedAt, endedAt, durationSeconds, transcript, people
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(sourceKey, forKey: .sourceKey)
        try container.encode(spaceId, forKey: .spaceId)
        try container.encode(folderId, forKey: .folderId)
        try container.encode(title, forKey: .title)
        try container.encode(body, forKey: .body)
        try container.encode(startedAt, forKey: .startedAt)
        try container.encode(endedAt, forKey: .endedAt)
        try container.encode(durationSeconds, forKey: .durationSeconds)
        try container.encode(transcript, forKey: .transcript)
        try container.encode(people, forKey: .people)
    }

    /// `S2` for a numbered voice, `U-3f2a` for one without a number, as the
    /// segmenter and note writer name them.
    static func handle(for profile: SpeakerProfile) -> String {
        if let number = profile.number { return "S\(number)" }
        return "U-\(profile.id.uuidString.prefix(4).lowercased())"
    }

    /// Fingerprint of everything but where it's filed, to tell when a
    /// published note needs sending again.
    var contentHash: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let content = (try? encoder.encode([title, body])) ?? Data()
        let rest = (try? encoder.encode(transcript.map { $0.lines.map { "\($0.speaker ?? "")\($0.text)" } })) ?? Data()
        let people = self.people.map { "\($0.handle)|\($0.label)|\($0.memberId ?? "")|\($0.isOwner)" }.joined(separator: ",")
        var hasher = SHA256()
        hasher.update(data: content)
        hasher.update(data: rest)
        hasher.update(data: Data(people.utf8))
        hasher.update(data: Data("\(startedAt)\(endedAt)\(durationSeconds)".utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

extension NotePayload {
    /// Builds the payload for a note. `publishedIds` maps topic IDs to their
    /// published note IDs, so links to notes that are also published keep working.
    @MainActor
    init(
        thread: Library.Thread, model: AppModel, sourceKey: String, spaceId: String?, folderId: String?,
        publishedIds: [Int: String], ownerMemberId: String?
    ) {
        var handles: [String: SpeakerProfile] = [:]
        func handle(_ profile: SpeakerProfile?) -> String? {
            guard let profile else { return nil }
            let handle = Self.handle(for: profile)
            handles[handle] = profile
            return handle
        }

        // Handles as they are now: a voice merged into another uses the other's number.
        var body = thread.parts.last?.note?.body ?? ""
        body = body.replacing(#/@S(\d+)/#) { match in
            guard let number = Int(match.1),
                let profile = model.speakers.values.first(where: { $0.number == number }),
                let current = model.speaker(for: profile.id)
            else { return String(match.0) }
            return "@\(handle(current) ?? "S\(number)")"
        }
        for match in body.matches(of: #/@U-([0-9a-f]{4})/#) {
            if let profile = model.speakers.values.first(where: {
                $0.id.uuidString.lowercased().hasPrefix(String(match.1))
            }) {
                handles["U-\(match.1)"] = model.speaker(for: profile.id) ?? profile
            }
        }
        body = body.replacing(#/\[\[T(\d+)\]\]/#) { match in
            guard let id = Int(match.1) else { return String(match.0) }
            let title = model.notes[id]?.title ?? model.topics.first { $0.id == id }?.title ?? "T\(id)"
            let threadId = model.library.threadIdByTopic[id] ?? id
            if let published = publishedIds[threadId] { return "[\(title)](/notes/\(published))" }
            return title
        }

        let transcript = thread.conversations.map { conversation in
            Conversation(
                start: NotesServer.iso(conversation.start), end: NotesServer.iso(conversation.end),
                lines: conversation.lines.map { line in
                    Line(
                        speaker: handle(line.speaker), start: NotesServer.iso(line.start), text: line.text,
                        aside: line.isAside)
                })
        }

        let people = handles.sorted { $0.key < $1.key }.map { handle, profile in
            Person(
                handle: handle,
                label: profile.isProvisional ? "Unknown voice" : profile.displayName,
                isOwner: profile.isMe,
                memberId: profile.isMe ? ownerMemberId : profile.memberId)
        }

        self.init(
            sourceKey: sourceKey, spaceId: spaceId, folderId: folderId, title: thread.title,
            body: body.trimmingCharacters(in: .whitespacesAndNewlines),
            startedAt: NotesServer.iso(thread.start), endedAt: NotesServer.iso(thread.lastTalked),
            durationSeconds: Int(thread.duration.rounded()), transcript: transcript, people: people)
    }
}

/// A fingerprint of everything a note's payload is built from, which costs
/// far less than building the payload: no dates are formatted and no JSON is
/// written. Two equal stamps mean the payload would come out the same.
@MainActor
struct SyncStamp {
    /// What every note depends on: who each speaker is now, and the owner.
    private let people: String
    private let model: AppModel
    private let publishedIds: [Int: String]

    init(model: AppModel, publishedIds: [Int: String], ownerMemberId: String?) {
        self.model = model
        self.publishedIds = publishedIds
        people = model.speakers.values
            .sorted { $0.id.uuidString < $1.id.uuidString }
            .map {
                "\($0.id.uuidString)|\($0.number ?? 0)|\($0.name ?? "")|\($0.isMe)|\($0.memberId ?? "")|\($0.mergedInto?.uuidString ?? "")|\($0.discarded)"
            }
            .joined(separator: ",") + "#" + (ownerMemberId ?? "")
    }

    func stamp(_ thread: Library.Thread) -> String {
        var hasher = SHA256()
        func add(_ text: String) {
            hasher.update(data: Data(text.utf8))
            hasher.update(data: Data([0]))
        }
        add(people)
        add(thread.title)
        let body = thread.parts.last?.note?.body ?? ""
        add(body)
        // Notes it links to are written out by title and published ID.
        for id in Self.linkedTopics(in: body) {
            let threadId = model.library.threadIdByTopic[id] ?? id
            add("\(id)|\(model.notes[id]?.title ?? "")|\(publishedIds[threadId] ?? "")")
        }
        for conversation in thread.conversations {
            add("\(conversation.start.timeIntervalSinceReferenceDate)|\(conversation.end.timeIntervalSinceReferenceDate)")
            for line in conversation.lines {
                add(line.speaker?.id.uuidString ?? "")
                add(line.text)
                add("\(line.start.timeIntervalSinceReferenceDate)\(line.isAside ? "a" : "")")
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The topic IDs in a body's `[[T42]]` links.
    static func linkedTopics(in body: String) -> [Int] {
        guard body.contains("[[T") else { return [] }
        return body.components(separatedBy: "[[T").dropFirst().compactMap { rest in
            Int(rest.prefix { $0.isNumber })
        }
    }
}
