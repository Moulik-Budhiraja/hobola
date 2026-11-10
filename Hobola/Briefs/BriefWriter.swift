import Foundation

/// What is open between the owner and one person, written from the notes
/// they are both in. Shown when that person starts talking again.
struct Brief: Codable, Hashable {
    let speakerId: UUID
    /// `- ` bullets, or empty when nothing is open.
    var body: String
    /// The notes it was written from, newest last. It's written again when
    /// these are no longer the person's newest notes, or one of them has
    /// been written again since.
    var noteIds: [Int]
    var writtenAt: Date

    var bullets: [String] {
        body.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("- ") ? String(trimmed.dropFirst(2)) : nil
        }
    }
}

/// Keeps a brief for everyone the owner has named, with a Codex agent.
///
/// A brief is written from the person's eight newest notes, and again when a
/// new note with them is written. It is made ahead of time because the agent
/// takes a minute, and the brief has to be on screen the moment the person
/// starts talking.
actor BriefWriter {
    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("briefs.json")
    static let runsURL = TranscriptStore.dataURL.appendingPathComponent("Runs/briefs", isDirectory: true)
    static let runTimeout: TimeInterval = 10 * 60
    static let retryDelay: TimeInterval = 60 * 60
    /// Notes each brief is written from.
    static let notesPerBrief = 8
    /// Someone has to have talked this long in a note to count as being in it.
    static let minSeconds: TimeInterval = 10
    /// People not heard for this long don't get a new brief.
    static let recency: TimeInterval = 60 * 24 * 3600
    static let keptRuns = 40
    static let maxBullets = 5

    enum Outcome: CustomStringConvertible {
        case saved(name: String, folder: URL)
        case failed(name: String, folder: URL?, reason: String)

        var description: String {
            switch self {
            case .saved(let name, let folder): "Wrote the brief for \(name). Run folder: \(folder.path)"
            case .failed(let name, let folder, let reason):
                "Failed to write the brief for \(name): \(reason)\(folder.map { " Run folder: \($0.path)" } ?? "")"
            }
        }
    }

    private let codex = CodexRunner()
    private var isRunning = false
    private var failures: [UUID: Date] = [:]

    /// Goes up with every Forget, so a brief being written meanwhile isn't kept.
    private var forgets = 0

    /// Deletes the briefs written from these notes, and every run's working
    /// folder, since each holds copies of the notes it read. The briefs are
    /// written again from what's left.
    func forget(noteIds: Set<Int>) {
        guard !noteIds.isEmpty else { return }
        forgets += 1
        let briefs = Self.load()
        let kept = briefs.filter { noteIds.isDisjoint(with: $0.noteIds) }
        if kept.count != briefs.count {
            try? TopicStore.encoder.encode(kept).write(to: Self.fileURL, options: .atomic)
        }
        try? FileManager.default.removeItem(at: Self.runsURL)
    }

    static func load() -> [Brief] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? TopicStore.decoder.decode([Brief].self, from: data)) ?? []
    }

    /// Writes the briefs that are out of date, the most recently heard people first.
    func writeDueBriefs(now: Date = Date(), limit: Int = 3) async -> [Outcome] {
        guard !isRunning else { return [] }
        isRunning = true
        defer { isRunning = false }

        let topics = await TopicStore().data
        let notes = Dictionary(
            await NoteStore().data.notes.map { ($0.topicId, $0) }, uniquingKeysWith: { _, last in last })
        guard !notes.isEmpty else { return [] }
        let speakers = SpeakerDirectory.load()
        let segments = TranscriptStore.allSegments()

        // How long each person talked in each topic that has a note.
        var seconds: [UUID: [Int: TimeInterval]] = [:]
        for segment in segments {
            guard let assignment = topics.assignments[segment.id.uuidString], assignment.kind == .topic,
                let topic = assignment.topic, notes[topic] != nil
            else { continue }
            for turn in segment.turns ?? [] {
                guard let profile = speakers.resolve(turn.speakerId) else { continue }
                seconds[profile.id, default: [:]][topic, default: 0] += turn.end - turn.start
            }
        }

        let topicsById = Dictionary(topics.topics.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var briefs = Self.load()
        var due: [(profile: SpeakerProfile, topics: [Topic])] = []
        for profile in speakers.profiles.values
        where profile.mergedInto == nil && !profile.discarded && !profile.isMe && !(profile.name ?? "").isEmpty
            && now.timeIntervalSince(profile.lastSeen) < Self.recency
        {
            let theirs = (seconds[profile.id] ?? [:]).filter { $0.value >= Self.minSeconds }.keys
                .compactMap { topicsById[$0] }
                .sorted { $0.firstLineAt < $1.firstLineAt }
                .suffix(Self.notesPerBrief)
            guard !theirs.isEmpty else { continue }
            // Up to date while it was written from these same notes, and
            // none of them has been written again since.
            if let brief = briefs.first(where: { $0.speakerId == profile.id }), brief.noteIds == theirs.map(\.id),
                !theirs.contains(where: { (notes[$0.id]?.writtenAt ?? .distantPast) > brief.writtenAt })
            {
                continue
            }
            if let failed = failures[profile.id], now.timeIntervalSince(failed) < Self.retryDelay { continue }
            due.append((profile, Array(theirs)))
        }
        due.sort { $0.profile.lastSeen > $1.profile.lastSeen }

        var outcomes: [Outcome] = []
        for (profile, theirs) in due.prefix(limit) {
            let name = profile.name ?? "someone"
            let text = Self.notesText(theirs, notes: notes, topics: topicsById, speakers: speakers, seconds: seconds, name: name)
            let folder: URL
            do {
                folder = try prepareFolder(name: name, notes: text)
            } catch {
                outcomes.append(.failed(name: name, folder: nil, reason: "\(error)"))
                continue
            }
            let forgetsBefore = forgets
            let result = await codex.run(
                prompt: prompt(name: name, now: now), in: folder, timeout: Self.runTimeout, effort: "medium")
            // Something was forgotten while this ran, so it may have read it.
            if forgets != forgetsBefore {
                try? FileManager.default.removeItem(at: folder)
                break
            }
            briefs = Self.load()
            guard let written = try? String(contentsOf: folder.appendingPathComponent("brief.md"), encoding: .utf8),
                let body = Self.clean(written)
            else {
                failures[profile.id] = now
                outcomes.append(.failed(name: name, folder: folder, reason: "No usable brief.md. \(result.summary)"))
                continue
            }
            briefs.removeAll { $0.speakerId == profile.id }
            briefs.append(Brief(speakerId: profile.id, body: body, noteIds: theirs.map(\.id), writtenAt: now))
            do {
                try TopicStore.encoder.encode(briefs).write(to: Self.fileURL, options: .atomic)
                outcomes.append(.saved(name: name, folder: folder))
            } catch {
                outcomes.append(.failed(name: name, folder: folder, reason: "\(error)"))
            }
        }
        pruneOldRuns()
        return outcomes
    }

    /// The agent's brief as bullets, at most five. Empty for "none". Nil when
    /// it wrote something that isn't a brief.
    static func clean(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "none" { return "" }
        let bullets = trimmed.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("- ") && $0.count > 4 }
            .map { String($0.prefix(160)) }
        guard !bullets.isEmpty else { return nil }
        return bullets.prefix(maxBullets).joined(separator: "\n")
    }

    /// The person's notes as the agent reads them, oldest first, with names written out.
    private static func notesText(
        _ theirs: [Topic], notes: [Int: Note], topics: [Int: Topic], speakers: SpeakerDirectory,
        seconds: [UUID: [Int: TimeInterval]], name: String
    ) -> String {
        var names: [Int: String] = [:]
        for profile in speakers.profiles.values {
            guard let number = profile.number else { continue }
            let speaker = speakers.speaker(for: profile.id)
            names[number] = speaker.name + (speaker.isMe ? " (the owner)" : "")
        }
        var out = "# Notes from conversations \(name) took part in, oldest first.\n"
        for topic in theirs {
            guard let note = notes[topic.id] else { continue }
            let people = seconds.compactMap { id, perTopic -> String? in
                guard (perTopic[topic.id] ?? 0) >= minSeconds, let handle = speakers.speaker(for: id).handle,
                    handle.hasPrefix("S")
                else { return nil }
                return names[Int(handle.dropFirst()) ?? 0]
            }.sorted()
            var body = note.body.replacing(#/@S(\d+)/#) { match in
                Int(match.1).flatMap { names[$0] }?.replacingOccurrences(of: " (the owner)", with: "") ?? "someone"
            }
            body = body.replacing(#/@U-[0-9a-f]{4}/#, with: "someone")
            body = body.replacing(#/\[\[T(\d+)\]\]/#) { match in
                let id = Int(match.1) ?? 0
                return "\"\(notes[id]?.title ?? topics[id]?.title ?? "another note")\""
            }
            let day = topic.firstLineAt.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
            out += "\n== \(day) · \(note.title) · with \(people.joined(separator: ", ")) ==\n\(body)\n"
        }
        return out
    }

    private func prepareFolder(name: String, notes: String) throws -> URL {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let safe = name.filter { $0.isLetter || $0.isNumber }
        let folder = Self.runsURL.appendingPathComponent("\(safe)-\(stamp)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try notes.write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        return folder
    }

    private func prompt(name: String, now: Date) -> String {
        let base = Bundle.main.url(forResource: "brief-writer", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let today = now.formatted(.dateTime.weekday(.wide).day().month(.wide).year())
        return base + """


            ## This run

            You are writing the brief about \(name). Today is \(today). Their notes are in `notes.txt`.
            """
    }

    private func pruneOldRuns() {
        let fm = FileManager.default
        guard let runs = try? fm.contentsOfDirectory(at: Self.runsURL, includingPropertiesForKeys: [.creationDateKey]) else { return }
        let sorted = runs.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return a < b
        }
        for old in sorted.dropLast(Self.keptRuns) { try? fm.removeItem(at: old) }
    }
}
