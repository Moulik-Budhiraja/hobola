import Foundation

/// Topics and which utterance belongs to which, saved in `topics.json` next to
/// the recordings. Assignments are keyed by utterance ID rather than by speaker
/// turn, because re-running speaker detection can rewrite an utterance's turns.
actor TopicStore {
    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("topics.json")

    struct Stored: Codable {
        var nextTopicId = 1
        var topics: [Topic] = []
        /// Utterance ID (uuidString) to assignment.
        var assignments: [String: TopicAssignment] = [:]
        /// Times the owner cut the conversation by hand that the segmenter
        /// hasn't reached yet. Everything said in person before a cut is
        /// sorted straight away, and the note open at the cut ends there.
        var cuts: [Date]? = nil
        /// The newest cut asked for. Notes for topics that ended before it
        /// are written without waiting for their lines to be fixed.
        var lastCut: Date? = nil
    }

    /// Read on first use, on the store's own executor rather than whichever
    /// thread made the store: stores are made on the main thread at launch.
    private(set) lazy var data: Stored = Self.read()

    init() {}

    /// What's saved, read straight from disk. Slow with a lot of topics, so
    /// it's for background threads.
    nonisolated static func read() -> Stored {
        guard let raw = try? Data(contentsOf: fileURL), let stored = try? decoder.decode(Stored.self, from: raw) else {
            return Stored()
        }
        return stored
    }

    var openTopic: Topic? {
        data.topics.last { !$0.isClosed }
    }

    func assignment(for segmentId: UUID) -> TopicAssignment? {
        data.assignments[segmentId.uuidString]
    }

    /// Saves a finished run: its assignments, and every topic it created or changed.
    /// `segmentTimes` gives each utterance's start, used to refresh topic line times.
    func apply(_ run: RunState, segmentTimes: [UUID: Date]) throws {
        // A note made by hand while the run was going took one of the
        // numbers the run was also giving out.
        let run = run.renumbered(storeNext: data.nextTopicId)
        let known = Set(data.topics.map(\.id))
        // A cut made while the run was going: lines after it wait for later runs.
        let cut = run.cut == nil ? data.cuts?.min() : nil
        for line in run.lines where line.region != .lookahead {
            // A line the owner filed by hand stays where they put it.
            if data.assignments[line.segmentId.uuidString]?.isManual == true { continue }
            if let cut, line.start >= cut { continue }
            if let assignment = line.assignment {
                data.assignments[line.segmentId.uuidString] = assignment
            } else {
                data.assignments.removeValue(forKey: line.segmentId.uuidString)
            }
        }
        for var topic in run.topics where run.editableTopicIds.contains(topic.id) {
            if let index = data.topics.firstIndex(where: { $0.id == topic.id }) {
                // A title given by hand stays, even one given while the run was going.
                topic.keepManualTitle(of: data.topics[index])
                data.topics[index] = topic
            } else {
                data.topics.append(topic)
            }
        }
        if cut != nil {
            // New topics that only had lines past the cut.
            let used = Set(data.assignments.values.compactMap(\.topic))
            data.topics.removeAll { !known.contains($0.id) && !used.contains($0.id) }
        }
        data.topics.sort { $0.id < $1.id }
        data.nextTopicId = max(data.nextTopicId, run.nextTopicId)
        refreshLineTimes(for: run.editableTopicIds, segmentTimes: segmentTimes)
        try save()
    }

    /// Makes a closed topic for each finished call that doesn't have one,
    /// holding every line of the call, so the note writer writes its note
    /// next. Returns the new topics.
    @discardableResult
    func addCalls(_ calls: [CallRecord], segments: [TranscriptSegment], now: Date = Date()) throws -> [Topic] {
        let plan = Self.callTopics(calls, segments: segments, existing: data, now: now)
        guard !plan.isEmpty else { return [] }
        var added: [Topic] = []
        for (call, lines) in plan {
            guard let first = lines.first, let last = lines.last else { continue }
            let topic = Topic(
                id: data.nextTopicId, title: "\(call.title) call",
                description: "A \(call.title) call recorded from \(Self.clock.string(from: call.startedAt)).",
                continues: nil, isClosed: true, firstLineAt: first.start, lastLineAt: last.start,
                createdAt: now, updatedAt: now, callId: call.id)
            data.nextTopicId += 1
            data.topics.append(topic)
            for line in lines {
                data.assignments[line.id.uuidString] = TopicAssignment(kind: .topic, topic: topic.id, note: nil)
            }
            added.append(topic)
        }
        try save()
        return added
    }

    /// A call whose speakers never got settled, such as when the speaker
    /// model isn't loaded, gets its topic this long after it ended anyway.
    static let unsettledCallWait: TimeInterval = 15 * 60

    /// Finished calls that need a topic, with their lines in time order.
    /// Calls nobody spoke on get none.
    static func callTopics(_ calls: [CallRecord], segments: [TranscriptSegment], existing: Stored, now: Date = Date())
        -> [(call: CallRecord, lines: [TranscriptSegment])]
    {
        let done = Set(existing.topics.compactMap(\.callId))
        // A call whose lines are already filed had its topic. If that topic
        // is gone, the owner moved the whole call into another note, and a
        // new topic here would take the lines back out of it.
        func isFiled(_ lines: [TranscriptSegment]) -> Bool {
            lines.contains { existing.assignments[$0.id.uuidString] != nil }
        }
        let byCall = Dictionary(grouping: segments.filter { $0.callId != nil }, by: { $0.callId! })
        return calls
            .filter { call in
                guard let ended = call.endedAt, !done.contains(call.id) else { return false }
                return call.speakersSettled == true || now.timeIntervalSince(ended) > unsettledCallWait
            }
            .sorted { $0.startedAt < $1.startedAt }
            .compactMap { call in
                guard let lines = byCall[call.id], !lines.isEmpty, !isFiled(lines) else { return nil }
                return (call, lines.sorted { $0.start < $1.start })
            }
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    /// Closes the open topic once nothing has been added to it for 6 hours.
    func closeStaleTopic(now: Date) throws {
        guard let open = openTopic, now.timeIntervalSince(open.lastLineAt) > TopicRules.maxGap,
            let index = data.topics.firstIndex(where: { $0.id == open.id })
        else { return }
        data.topics[index].isClosed = true
        data.topics[index].updatedAt = now
        try save()
    }

    /// The earliest cut still to be reached.
    var nextCut: Date? { data.cuts?.min() }

    /// Adds a cut at `time`, taking the open topic's lines from it on back
    /// out to be sorted again. False when it's already there.
    @discardableResult
    func addCut(_ time: Date, segmentTimes: [UUID: Date]) throws -> Bool {
        guard data.addCut(time, segmentTimes: segmentTimes) else { return false }
        try save()
        return true
    }

    /// Reaches every cut with nothing before it left to sort, which is
    /// every cut before `firstUnsorted`: the note open at the cut is closed
    /// there, and the cut is done. True when anything changed.
    @discardableResult
    func finishCuts(firstUnsorted: Date?, now: Date = Date()) throws -> Bool {
        guard data.finishCuts(firstUnsorted: firstUnsorted, now: now) else { return false }
        try save()
        return true
    }

    /// Gives an utterance that showed up after its time was already segmented the
    /// same place as the utterance before it. This happens when older audio is
    /// transcribed late.
    func assignLateArrival(_ segmentId: UUID, like previous: UUID?) throws {
        let assignment = previous.flatMap { data.assignments[$0.uuidString] }
            ?? TopicAssignment(kind: .noise, topic: nil, note: "Arrived after its time was segmented")
        data.assignments[segmentId.uuidString] = assignment
        try save()
    }

    /// Gives a topic the owner's title, which later runs keep.
    func rename(_ id: Int, to title: String) throws {
        if data.rename(id, to: title) { try save() }
    }

    /// Files these utterances under another topic, or a new one when
    /// `destination` is nil. Nil when there was nothing to move.
    func move(_ segmentIds: Set<UUID>, to destination: Int?, segmentTimes: [UUID: Date]) throws -> Stored.Move? {
        guard let move = data.move(segmentIds, to: destination, segmentTimes: segmentTimes) else { return nil }
        try save()
        return move
    }

    /// Deletes a topic and where its lines were filed, for a note deleted by hand.
    func remove(_ id: Int) throws {
        if data.removeTopic(id) { try save() }
    }

    /// Drops where forgotten utterances were filed, and what the topics
    /// they were in say about them. A topic left with no lines is removed. One
    /// that keeps some loses its title and description, which were written
    /// from the lines that are gone and are shown to later agent runs.
    func forget(_ segmentIds: Set<UUID>) throws {
        var touched: Set<Int> = []
        for id in segmentIds {
            if let topic = data.assignments.removeValue(forKey: id.uuidString)?.topic { touched.insert(topic) }
        }
        guard !touched.isEmpty else { return }
        let remaining = Set(data.assignments.values.compactMap(\.topic))
        let emptied = touched.subtracting(remaining)
        data.topics.removeAll { emptied.contains($0.id) }
        for index in data.topics.indices {
            if let earlier = data.topics[index].continues, emptied.contains(earlier) {
                data.topics[index].continues = nil
            }
            guard touched.contains(data.topics[index].id) else { continue }
            data.topics[index].title = "Conversation"
            data.topics[index].manualTitle = nil
            data.topics[index].description = "Part of this conversation was forgotten."
            data.topics[index].updatedAt = Date()
        }
        try save()
    }

    private func refreshLineTimes(for ids: Set<Int>, segmentTimes: [UUID: Date]) {
        data.refreshLineTimes(for: ids, segmentTimes: segmentTimes)
    }

    private func save() throws {
        try FileManager.default.createDirectory(
            at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(data).write(to: Self.fileURL, options: .atomic)
    }

    static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
