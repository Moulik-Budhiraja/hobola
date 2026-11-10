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
    }

    private(set) var data: Stored

    init() {
        if let raw = try? Data(contentsOf: Self.fileURL),
            let stored = try? Self.decoder.decode(Stored.self, from: raw)
        {
            data = stored
        } else {
            data = Stored()
        }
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
        for line in run.lines where line.region != .lookahead {
            if let assignment = line.assignment {
                data.assignments[line.segmentId.uuidString] = assignment
            } else {
                data.assignments.removeValue(forKey: line.segmentId.uuidString)
            }
        }
        for topic in run.topics where run.editableTopicIds.contains(topic.id) {
            if let index = data.topics.firstIndex(where: { $0.id == topic.id }) {
                data.topics[index] = topic
            } else {
                data.topics.append(topic)
            }
        }
        data.topics.sort { $0.id < $1.id }
        data.nextTopicId = max(data.nextTopicId, run.nextTopicId)
        refreshLineTimes(for: run.editableTopicIds, segmentTimes: segmentTimes)
        try save()
    }

    /// Closes the open topic once nothing has been added to it for 6 hours.
    func closeStaleTopic(now: Date) throws {
        guard let open = openTopic, now.timeIntervalSince(open.lastLineAt) > TopicRules.maxGap,
            let index = data.topics.firstIndex(where: { $0.id == open.id })
        else { return }
        data.topics[index].isClosed = true
        data.topics[index].updatedAt = now
        try save()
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
            data.topics[index].description = "Part of this conversation was forgotten."
            data.topics[index].updatedAt = Date()
        }
        try save()
    }

    private func refreshLineTimes(for ids: Set<Int>, segmentTimes: [UUID: Date]) {
        var first: [Int: Date] = [:]
        var last: [Int: Date] = [:]
        for (key, assignment) in data.assignments {
            guard let id = assignment.topic, ids.contains(id), let uuid = UUID(uuidString: key),
                let time = segmentTimes[uuid]
            else { continue }
            first[id] = min(first[id] ?? time, time)
            last[id] = max(last[id] ?? time, time)
        }
        for index in data.topics.indices {
            let id = data.topics[index].id
            if let time = first[id] { data.topics[index].firstLineAt = time }
            if let time = last[id] { data.topics[index].lastLineAt = time }
        }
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
