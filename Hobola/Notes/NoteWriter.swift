import Foundation

/// Writes a note for each closed topic with a Codex agent.
///
/// A topic is closed once a newer topic starts after it or 6 hours pass with
/// nothing added, so its note is written once. Notes go oldest first, so when a
/// topic continues an earlier one, the earlier note already exists.
actor NoteWriter {
    static let runsURL = TranscriptStore.dataURL.appendingPathComponent("Runs/notes", isDirectory: true)
    static let runTimeout: TimeInterval = 20 * 60
    static let retryDelay: TimeInterval = 30 * 60
    /// Recent topics whose transcripts each run can read with `./notes transcript`.
    static let recentTranscripts = 10
    static let keptRuns = 100
    /// How long a note waits for `LineReview` to fix its lines, from the last one.
    static let reviewWait: TimeInterval = 3 * 3600

    enum Outcome: CustomStringConvertible {
        case saved(topic: Int, folder: URL)
        case failed(topic: Int, folder: URL?, reason: String)

        var description: String {
            switch self {
            case .saved(let topic, let folder): "Wrote the note for T\(topic). Run folder: \(folder.path)"
            case .failed(let topic, let folder, let reason):
                "Failed to write T\(topic): \(reason)\(folder.map { " Run folder: \($0.path)" } ?? "")"
            }
        }
    }

    let notes = NoteStore()
    private let transcripts = TranscriptStore()
    private let codex = CodexRunner()
    private var isRunning = false
    /// Asked for while a batch was going, which goes round again for it.
    private var isAskedAgain = false
    private var failures: [Int: Date] = [:]
    /// Goes up with every Forget, so a batch that began before it stops:
    /// it read the transcript before the lines were deleted.
    private var forgets = 0

    func forgot() {
        forgets += 1
    }

    /// Writes the notes that are due. Asked while a batch is going, the
    /// batch goes round again once it's done, for topics that closed meanwhile.
    func writeDueNotes(now: @autoclosure () -> Date = Date(), limit: Int = 20) async -> [Outcome] {
        guard !isRunning else {
            isAskedAgain = true
            return []
        }
        isRunning = true
        defer { isRunning = false }
        var outcomes: [Outcome] = []
        repeat {
            isAskedAgain = false
            outcomes += await writeBatch(now: now(), limit: limit)
        } while isAskedAgain
        return outcomes
    }

    private var lastTopicsStamp: FileStamp?
    private var lastNotesStamp: FileStamp?
    private var lastIdleHadNoDue = false

    private func writeBatch(now: Date, limit: Int) async -> [Outcome] {
        // Fast path: if neither topics.json nor notes.json changed since our last
        // check found nothing due (and no failures are retrying), skip parsing.
        let tStamp = FileStamp.of(path: TopicStore.fileURL.path)
        let nStamp = FileStamp.of(path: NoteStore.fileURL.path)
        if lastIdleHadNoDue && failures.isEmpty && tStamp == lastTopicsStamp && nStamp == lastNotesStamp {
            return []
        }
        // Check topics via compact read first so idle checks don't allocate
        // 34k UUID strings when nothing is due.
        let compact = TopicStore.readCompact()
        var due: [Topic] = []
        for topic in compact.topics where topic.isClosed {
            if await notes.note(for: topic.id) != nil { continue }
            if let failed = failures[topic.id], now.timeIntervalSince(failed) < Self.retryDelay { continue }
            due.append(topic)
        }
        guard !due.isEmpty else {
            lastTopicsStamp = tStamp
            lastNotesStamp = nStamp
            lastIdleHadNoDue = true
            return []
        }
        lastIdleHadNoDue = false
        let topics = TopicStore.read()

        let segments = await loadSegments()
        let waiting = Self.awaitingReview(due, topics: topics, segments: segments, now: now)
        due.removeAll { waiting.contains($0.id) }
        guard !due.isEmpty else { return [] }
        var outcomes: [Outcome] = []
        let forgetsBefore = forgets
        for topic in due.prefix(limit) {
            guard forgets == forgetsBefore else { break }
            let outcome = await write(topic, topics: topics, segments: segments)
            if case .failed = outcome, forgets == forgetsBefore { failures[topic.id] = now }
            outcomes.append(outcome)
        }
        pruneOldRuns()
        return outcomes
    }

    private func write(_ topic: Topic, topics: TopicStore.Stored, segments: [TranscriptSegment]) async -> Outcome {
        let speakers = SpeakerDirectory.load()
        let lines = topicLines(topic.id, topics: topics, segments: segments)
        guard !lines.isEmpty else {
            return .failed(topic: topic.id, folder: nil, reason: "The topic has no transcript lines.")
        }

        // People in the topic, most lines first.
        var counts: [String: (speaker: SpeakerDirectory.Speaker, lines: Int)] = [:]
        for (segment, _) in lines {
            for turn in segment.turns ?? [] {
                let speaker = speakers.speaker(for: turn.speakerId)
                let key = speaker.handle ?? "?"
                counts[key, default: (speaker, 0)].lines += 1
            }
        }
        let participants = counts.values
            .sorted { $0.lines > $1.lines }
            .map { NoteRunContext.Participant(handle: $0.speaker.handle, name: $0.speaker.name, isMe: $0.speaker.isMe, lineCount: $0.lines) }

        // Transcripts the agent can look up: the continuation chain and recent topics.
        var included: [Int] = []
        var next = topic.continues
        while let id = next, !included.contains(id) {
            included.append(id)
            next = topics.topics.first { $0.id == id }?.continues
        }
        included += topics.topics.filter { $0.id < topic.id }.suffix(Self.recentTranscripts).map(\.id)
        var transcriptsById: [String: String] = [:]
        for id in Set(included) {
            let rows = topicLines(id, topics: topics, segments: segments).enumerated().map { index, item in
                TranscriptText.Row(
                    label: "L\(index + 1)", start: item.segment.start, end: item.segment.end,
                    text: (item.isAside ? "(aside) " : "") + speakers.render(item.segment))
            }
            transcriptsById[String(id)] = TranscriptText.render(rows)
        }

        let rows = lines.enumerated().map { index, item in
            TranscriptText.Row(
                label: "L\(index + 1)", start: item.segment.start, end: item.segment.end,
                text: (item.isAside ? "(aside) " : "") + speakers.render(item.segment))
        }
        let context = NoteRunContext(
            topic: topic,
            lines: lines.enumerated().map { index, item in
                NoteRunContext.Line(label: "L\(index + 1)", segmentId: item.segment.id, start: item.segment.start, isAside: item.isAside)
            },
            participants: participants,
            topics: topics.topics,
            notes: await notes.data.notes,
            transcripts: transcriptsById,
            vocabulary: Vocabulary.load())

        let folder: URL
        do {
            folder = try prepareFolder(topic: topic, context: context, transcript: TranscriptText.render(rows))
        } catch {
            return .failed(topic: topic.id, folder: nil, reason: "\(error)")
        }

        let forgetsBefore = forgets
        let result = await codex.run(prompt: prompt(topic: topic, lines: rows.count), in: folder, timeout: Self.runTimeout)
        // Something was forgotten while this ran, and it may have read it.
        // The topic is still due, so the next batch writes it from what's left.
        guard forgets == forgetsBefore else {
            try? FileManager.default.removeItem(at: folder)
            return .failed(topic: topic.id, folder: nil, reason: "Forget ran while the note was being written.")
        }

        let problems = NotesCLI.check(folder: folder, context: context)
        guard problems.isEmpty,
            let text = try? String(contentsOf: folder.appendingPathComponent(NotesCLI.noteFile), encoding: .utf8),
            let parsed = NotesCLI.parse(text)
        else {
            return .failed(topic: topic.id, folder: folder, reason: "\(problems.joined(separator: " ")) \(result.summary)")
        }

        // A title the owner gave by hand stays, even one given while this ran.
        let manualTitle = await TopicStore().data.topics.first { $0.id == topic.id }?.manualTitle
        // Forget can run while that's read, and while the note saves. A note
        // written for the first time isn't one Forget knows to remove, so it
        // goes here, and the next batch writes it from what's left.
        let forgotten = "Forget ran while the note was being written."
        guard forgets == forgetsBefore else {
            try? FileManager.default.removeItem(at: folder)
            return .failed(topic: topic.id, folder: nil, reason: forgotten)
        }
        do {
            try await notes.save(
                Note(topicId: topic.id, title: manualTitle ?? parsed.title, body: parsed.body, writtenAt: Date()))
        } catch {
            return .failed(topic: topic.id, folder: folder, reason: "\(error)")
        }
        guard forgets == forgetsBefore else {
            try? await notes.remove([topic.id])
            try? FileManager.default.removeItem(at: folder)
            return .failed(topic: topic.id, folder: nil, reason: forgotten)
        }
        // Names and terms the agent worked out, for every later run.
        if let words = try? TopicStore.decoder.decode(
            [VocabularyTerm].self, from: Data(contentsOf: folder.appendingPathComponent(NotesCLI.wordsFile)))
        {
            Vocabulary.add(words.map { word in
                var word = word
                word.sources = [topic.id]
                return word
            })
        }
        return .saved(topic: topic.id, folder: folder)
    }

    /// The topics whose notes wait for `LineReview` to fix their lines, so
    /// they are written once, from the fixed lines. A topic waits until its
    /// lines are read, or `reviewWait` after its last line when they aren't,
    /// such as while Codex can't run. Notes go oldest first, so the topics
    /// after one that waits wait too.
    ///
    /// Topics that ended before the owner's last cut never wait: a cut asks
    /// for the notes now. When their lines are fixed later, the notes are
    /// written again.
    static func awaitingReview(_ due: [Topic], topics: TopicStore.Stored, segments: [TranscriptSegment], now: Date)
        -> Set<Int>
    {
        func isCut(_ topic: Topic) -> Bool {
            topic.callId == nil && topics.lastCut.map { topic.lastLineAt < $0 } == true
        }
        var unread: Set<Int> = []
        for segment in segments where segment.reviewed != true && now.timeIntervalSince(segment.end) < reviewWait {
            if let topic = topics.assignments[segment.id.uuidString]?.topic { unread.insert(topic) }
        }
        guard let first = due.firstIndex(where: { unread.contains($0.id) && !isCut($0) }) else { return [] }
        return Set(due[first...].filter { !isCut($0) }.map(\.id))
    }

    /// A topic's utterances in time order, with whether each is an aside. Noise is left out.
    private func topicLines(_ id: Int, topics: TopicStore.Stored, segments: [TranscriptSegment])
        -> [(segment: TranscriptSegment, isAside: Bool)]
    {
        segments.compactMap { segment in
            guard let assignment = topics.assignments[segment.id.uuidString], assignment.topic == id,
                assignment.kind != .noise
            else { return nil }
            return (segment, assignment.kind == .aside)
        }
    }

    private func loadSegments() async -> [TranscriptSegment] {
        await transcripts.loadAllSegments()
    }

    private func prepareFolder(topic: Topic, context: NoteRunContext, transcript: String) throws -> URL {
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let folder = Self.runsURL.appendingPathComponent("T\(topic.id)-\(stamp)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try TopicStore.encoder.encode(context).write(to: folder.appendingPathComponent(NotesCLI.contextFile))

        let header = "# Transcript of T\(topic.id) \"\(topic.title)\". Noise is removed and asides are marked (aside).\n"
        try (header + transcript).write(to: folder.appendingPathComponent("topic.txt"), atomically: true, encoding: .utf8)

        // `./notes` runs this same binary in its command-line mode.
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let script = "#!/bin/sh\nexec '\(executable.replacingOccurrences(of: "'", with: "'\\''"))' notes \"$@\"\n"
        let scriptURL = folder.appendingPathComponent("notes")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return folder
    }

    private func prompt(topic: Topic, lines: Int) -> String {
        let base = Bundle.main.url(forResource: "note-writer", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        return base + Vocabulary.promptSection() + """


            ## This run

            You are writing the note for T\(topic.id) "\(topic.title)". Its transcript is `topic.txt`, lines L1–L\(lines). Your working folder also has `context.json`, which `./notes` reads. Never edit it directly.
            \(callContext(topic))
            Start with `./notes topic`.
            """
    }

    /// What the note writer needs to know about a call: see "Calls" in the prompt.
    private func callContext(_ topic: Topic) -> String {
        guard let callId = topic.callId else { return "" }
        let call = CallStore.load().first { $0.id == callId }
        let app = call?.title ?? "a call app"
        var minutes = ""
        if let call, let end = call.endedAt {
            minutes = ", \(max(1, Int(end.timeIntervalSince(call.startedAt) / 60))) min"
        }
        return """

            This topic is a whole call on \(app)\(minutes). Lines marked (me) came from the owner's microphone; everyone else was on the other end of the call. Title the note after what the call was about, not the app.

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
