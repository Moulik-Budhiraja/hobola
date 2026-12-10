import Darwin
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

    /// Compact snapshot for `AppModel` and idle checks: avoids retaining a
    /// duplicate `[String: TopicAssignment]` dictionary and 34k UUID strings.
    struct CompactStored: Sendable {
        var topics: [Topic] = []
        var assignments: [UUID: CompactTopicAssignment] = [:]
        var cuts: [Date] = []
    }

    /// Loaded on demand and droppable when idle so `Segmenter`'s actor doesn't
    /// pin a full `[String: TopicAssignment]` copy in memory between runs.
    private var loaded: Stored?
    var data: Stored {
        get {
            if let loaded { return loaded }
            let fresh = Self.read()
            loaded = fresh
            return fresh
        }
        _modify {
            var current = loaded ?? Self.read()
            loaded = nil
            defer { loaded = current }
            yield &current
        }
    }
    /// Incremented whenever this store changes `data`, so readers can tell
    /// whether their cached view of assignments and topics is still current.
    private(set) var revision = 0
    private var cachedAssignedIds: Set<UUID>?

    init() {}

    /// Releases the in-memory `Stored` copy and `Set<UUID>` when the segmenter
    /// finishes an idle or active run.
    func unload() {
        loaded = nil
        cachedAssignedIds = nil
    }

    /// What's saved, read straight from disk. Slow with a lot of topics, so
    /// it's for background threads.
    nonisolated static func read() -> Stored {
        readWithIds().stored
    }

    /// Reads topics, compact assignments, and cuts directly from `topics.json`
    /// without allocating 36-byte UUID strings or `TopicAssignment.note` strings.
    nonisolated static func readCompact() -> CompactStored {
        if let compact = parseFastCompact(path: fileURL.path) {
            return compact
        }
        let stored = read()
        var assignments: [UUID: CompactTopicAssignment] = [:]
        assignments.reserveCapacity(stored.assignments.count)
        for (key, value) in stored.assignments {
            if let uuid = UUID(uuidString: key) {
                assignments[uuid] = CompactTopicAssignment(value)
            }
        }
        return CompactStored(topics: stored.topics, assignments: assignments, cuts: stored.cuts ?? [])
    }

    nonisolated private static func readWithIds() -> (stored: Stored, assignedIds: Set<UUID>?) {
        guard FileStamp.of(path: fileURL.path) != nil else {
            return (Stored(), nil)
        }
        if let parsed = parseFast(path: fileURL.path) {
            return parsed
        }
        guard let raw = try? Data(contentsOf: fileURL), let stored = try? decoder.decode(Stored.self, from: raw) else {
            return (Stored(), nil)
        }
        return (stored, nil)
    }

    var openTopic: Topic? {
        data.topics.last { !$0.isClosed }
    }

    func assignment(for segmentId: UUID) -> TopicAssignment? {
        data.assignments[segmentId.uuidString]
    }

    /// Every segment ID currently present in `data.assignments`, cached across ticks.
    func assignedUUIDs() -> Set<UUID> {
        if let cachedAssignedIds { return cachedAssignedIds }
        if loaded == nil {
            let parsed = Self.readWithIds()
            loaded = parsed.stored
            if let ids = parsed.assignedIds {
                cachedAssignedIds = ids
                return ids
            }
        }
        var ids = Set<UUID>()
        ids.reserveCapacity(data.assignments.count)
        for key in data.assignments.keys {
            if let id = UUID(uuidString: key) { ids.insert(id) }
        }
        cachedAssignedIds = ids
        return ids
    }

    /// Finished calls that don't have a topic yet and are settled (or past the
    /// settle wait), without reading any transcripts.
    func callsNeedingTopics(_ calls: [CallRecord], now: Date = Date()) -> [CallRecord] {
        let done = Set(data.topics.compactMap(\.callId))
        return calls.filter { call in
            guard let ended = call.endedAt, !done.contains(call.id) else { return false }
            return call.speakersSettled == true || now.timeIntervalSince(ended) > Self.unsettledCallWait
        }
    }

    /// Saves a finished run: its assignments, and every topic it created or changed.
    /// `segmentTimes` gives each utterance's start, used to refresh topic line times.
    func apply(_ run: RunState, segmentTimes: [UUID: Date]) throws {
        // A note made by hand while the run was going took one of the
        // numbers the run was also giving out.
        let run = run.renumbered(storeNext: data.nextTopicId)
        let known = Set(data.topics.map(\.id))
        let cut = data.cutBefore(run)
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
        revision += 1
        cachedAssignedIds = nil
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

    /// Fast streaming UTF-8 parser for `topics.json`. Falls back to `JSONDecoder`
    /// (returning `nil`) on any unexpected syntax or non-UTC date format.
    nonisolated static func parseFast(path: String) -> (stored: Stored, assignedIds: Set<UUID>)? {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return nil }
        let length = Int(st.st_size)
        let mapped = Darwin.mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0)
        guard mapped != MAP_FAILED, let raw = mapped else { return nil }
        defer { Darwin.munmap(raw, length) }
        let bytes = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt8.self), count: length)
        var parser = TopicJSONParser(bytes: bytes)
        return parser.parseStored()
    }

    nonisolated static func parseFastCompact(path: String) -> CompactStored? {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 0 else { return nil }
        let length = Int(st.st_size)
        let mapped = Darwin.mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0)
        guard mapped != MAP_FAILED, let raw = mapped else { return nil }
        defer { Darwin.munmap(raw, length) }
        let bytes = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt8.self), count: length)
        var parser = TopicJSONParser(bytes: bytes)
        return parser.parseCompactStored()
    }
}

private struct TopicJSONParser {
    let bytes: UnsafeBufferPointer<UInt8>
    var pos = 0

    mutating func parseStored() -> (stored: TopicStore.Stored, assignedIds: Set<UUID>)? {
        skipWS()
        guard consume(0x7B) else { return nil } // '{'
        var stored = TopicStore.Stored()
        var assignedIds = Set<UUID>()
        var hasNextTopicId = false
        var hasTopics = false
        var hasAssignments = false

        skipWS()
        if !consume(0x7D) {
            while true {
                skipWS()
                guard let key = readSimpleSpan() else { return nil }
                skipWS()
                guard consume(0x3A) else { return nil }
                skipWS()
                switch key.count {
                case 4 where key.equals("cuts"):
                    if consumeNull() {
                        stored.cuts = nil
                    } else {
                        guard consume(0x5B) else { return nil }
                        var list: [Date] = []
                        skipWS()
                        if !consume(0x5D) {
                            while true {
                                skipWS()
                                guard let d = readISO8601() else { return nil }
                                list.append(d)
                                skipWS()
                                if consume(0x2C) { continue }
                                guard consume(0x5D) else { return nil }
                                break
                            }
                        }
                        stored.cuts = list
                    }
                case 6 where key.equals("topics"):
                    guard consume(0x5B) else { return nil }
                    var list: [Topic] = []
                    skipWS()
                    if !consume(0x5D) {
                        while true {
                            skipWS()
                            guard let t = readTopic() else { return nil }
                            list.append(t)
                            skipWS()
                            if consume(0x2C) { continue }
                            guard consume(0x5D) else { return nil }
                            break
                        }
                    }
                    stored.topics = list
                    hasTopics = true
                case 7 where key.equals("lastCut"):
                    if consumeNull() {
                        stored.lastCut = nil
                    } else {
                        guard let d = readISO8601() else { return nil }
                        stored.lastCut = d
                    }
                case 11 where key.equals("nextTopicId"):
                    guard let n = readInt() else { return nil }
                    stored.nextTopicId = n
                    hasNextTopicId = true
                case 11 where key.equals("assignments"):
                    guard consume(0x7B) else { return nil }
                    // Estimate capacity (~100 bytes per entry) to avoid rehashing.
                    let estimated = max(64, (bytes.count - pos) / 100)
                    var map: [String: TopicAssignment] = [:]
                    map.reserveCapacity(estimated)
                    assignedIds.reserveCapacity(estimated)
                    skipWS()
                    if !consume(0x7D) {
                        while true {
                            skipWS()
                            guard let idSpan = readSimpleSpan() else { return nil }
                            let keyString = String(
                                decoding: UnsafeBufferPointer(start: idSpan.base, count: idSpan.count), as: UTF8.self)
                            if let uuid = parseUUID(idSpan) {
                                assignedIds.insert(uuid)
                            }
                            skipWS()
                            guard consume(0x3A) else { return nil }
                            skipWS()
                            guard let assignment = readAssignment() else { return nil }
                            map[keyString] = assignment
                            skipWS()
                            if consume(0x2C) { continue }
                            guard consume(0x7D) else { return nil }
                            break
                        }
                    }
                    stored.assignments = map
                    hasAssignments = true
                default:
                    return nil
                }
                skipWS()
                if consume(0x2C) { continue }
                guard consume(0x7D) else { return nil }
                break
            }
        }
        skipWS()
        guard pos == bytes.count, hasNextTopicId, hasTopics, hasAssignments else { return nil }
        return (stored, assignedIds)
    }

    mutating func parseCompactStored() -> TopicStore.CompactStored? {
        skipWS()
        guard consume(0x7B) else { return nil }
        var compact = TopicStore.CompactStored()
        var hasNextTopicId = false
        var hasTopics = false
        var hasAssignments = false

        skipWS()
        if !consume(0x7D) {
            while true {
                skipWS()
                guard let key = readSimpleSpan() else { return nil }
                skipWS()
                guard consume(0x3A) else { return nil }
                skipWS()
                switch key.count {
                case 4 where key.equals("cuts"):
                    if consumeNull() {
                        compact.cuts = []
                    } else {
                        guard consume(0x5B) else { return nil }
                        var list: [Date] = []
                        skipWS()
                        if !consume(0x5D) {
                            while true {
                                skipWS()
                                guard let d = readISO8601() else { return nil }
                                list.append(d)
                                skipWS()
                                if consume(0x2C) { continue }
                                guard consume(0x5D) else { return nil }
                                break
                            }
                        }
                        compact.cuts = list
                    }
                case 6 where key.equals("topics"):
                    guard consume(0x5B) else { return nil }
                    var list: [Topic] = []
                    skipWS()
                    if !consume(0x5D) {
                        while true {
                            skipWS()
                            guard let t = readTopic() else { return nil }
                            list.append(t)
                            skipWS()
                            if consume(0x2C) { continue }
                            guard consume(0x5D) else { return nil }
                            break
                        }
                    }
                    compact.topics = list
                    hasTopics = true
                case 7 where key.equals("lastCut"):
                    if !consumeNull() {
                        guard readISO8601() != nil else { return nil }
                    }
                case 11 where key.equals("nextTopicId"):
                    guard readInt() != nil else { return nil }
                    hasNextTopicId = true
                case 11 where key.equals("assignments"):
                    guard consume(0x7B) else { return nil }
                    let estimated = max(64, (bytes.count - pos) / 100)
                    var map: [UUID: CompactTopicAssignment] = [:]
                    map.reserveCapacity(estimated)
                    skipWS()
                    if !consume(0x7D) {
                        while true {
                            skipWS()
                            guard let idSpan = readSimpleSpan() else { return nil }
                            let uuid = parseUUID(idSpan)
                            skipWS()
                            guard consume(0x3A) else { return nil }
                            skipWS()
                            guard let assignment = readCompactAssignment() else { return nil }
                            if let uuid { map[uuid] = assignment }
                            skipWS()
                            if consume(0x2C) { continue }
                            guard consume(0x7D) else { return nil }
                            break
                        }
                    }
                    compact.assignments = map
                    hasAssignments = true
                default:
                    return nil
                }
                skipWS()
                if consume(0x2C) { continue }
                guard consume(0x7D) else { return nil }
                break
            }
        }
        skipWS()
        guard pos == bytes.count, hasNextTopicId, hasTopics, hasAssignments else { return nil }
        return compact
    }

    private mutating func readCompactAssignment() -> CompactTopicAssignment? {
        guard consume(0x7B) else { return nil }
        var kind: TopicAssignment.Kind?
        var topic: Int?
        skipWS()
        if !consume(0x7D) {
            while true {
                skipWS()
                guard let key = readSimpleSpan() else { return nil }
                skipWS()
                guard consume(0x3A) else { return nil }
                skipWS()
                switch key.count {
                case 4 where key.equals("kind"):
                    guard let v = readSimpleSpan() else { return nil }
                    if v.equals("topic") { kind = .topic }
                    else if v.equals("aside") { kind = .aside }
                    else if v.equals("noise") { kind = .noise }
                    else { return nil }
                case 4 where key.equals("note"):
                    if !consumeNull() { guard skipString() else { return nil } }
                case 5 where key.equals("topic"):
                    if !consumeNull() {
                        guard let v = readInt() else { return nil }
                        topic = v
                    }
                case 8 where key.equals("isManual"):
                    if !consumeNull() { guard readBool() != nil else { return nil } }
                default:
                    return nil
                }
                skipWS()
                if consume(0x2C) { continue }
                guard consume(0x7D) else { return nil }
                break
            }
        }
        guard let kind else { return nil }
        return CompactTopicAssignment(kind: kind, topic: topic)
    }

    private mutating func skipString() -> Bool {
        guard pos < bytes.count && bytes[pos] == 0x22 else { return false }
        pos += 1
        while pos < bytes.count {
            let c = bytes[pos]
            if c == 0x22 {
                pos += 1
                return true
            }
            if c == 0x5C {
                pos += 2
                continue
            }
            if c < 0x20 { return false }
            pos += 1
        }
        return false
    }

    private mutating func readTopic() -> Topic? {
        guard consume(0x7B) else { return nil }
        var id: Int?
        var title: String?
        var description: String?
        var continues: Int?
        var isClosed: Bool?
        var firstLineAt: Date?
        var lastLineAt: Date?
        var createdAt: Date?
        var updatedAt: Date?
        var callId: String?
        var manualTitle: String?

        skipWS()
        if !consume(0x7D) {
            while true {
                skipWS()
                guard let key = readSimpleSpan() else { return nil }
                skipWS()
                guard consume(0x3A) else { return nil }
                skipWS()
                switch key.count {
                case 2 where key.equals("id"):
                    guard let v = readInt() else { return nil }
                    id = v
                case 5 where key.equals("title"):
                    guard let v = readString() else { return nil }
                    title = v
                case 6 where key.equals("callId"):
                    if !consumeNull() {
                        guard let v = readString() else { return nil }
                        callId = v
                    }
                case 8 where key.equals("isClosed"):
                    guard let v = readBool() else { return nil }
                    isClosed = v
                case 9 where key.equals("continues"):
                    if !consumeNull() {
                        guard let v = readInt() else { return nil }
                        continues = v
                    }
                case 9 where key.equals("createdAt"):
                    guard let v = readISO8601() else { return nil }
                    createdAt = v
                case 9 where key.equals("updatedAt"):
                    guard let v = readISO8601() else { return nil }
                    updatedAt = v
                case 10 where key.equals("lastLineAt"):
                    guard let v = readISO8601() else { return nil }
                    lastLineAt = v
                case 11 where key.equals("description"):
                    guard let v = readString() else { return nil }
                    description = v
                case 11 where key.equals("firstLineAt"):
                    guard let v = readISO8601() else { return nil }
                    firstLineAt = v
                case 11 where key.equals("manualTitle"):
                    if !consumeNull() {
                        guard let v = readString() else { return nil }
                        manualTitle = v
                    }
                default:
                    return nil
                }
                skipWS()
                if consume(0x2C) { continue }
                guard consume(0x7D) else { return nil }
                break
            }
        }
        guard let id, let title, let description, let isClosed,
            let firstLineAt, let lastLineAt, let createdAt, let updatedAt
        else { return nil }
        return Topic(
            id: id, title: title, description: description, continues: continues, isClosed: isClosed,
            firstLineAt: firstLineAt, lastLineAt: lastLineAt, createdAt: createdAt, updatedAt: updatedAt,
            callId: callId, manualTitle: manualTitle)
    }

    private mutating func readAssignment() -> TopicAssignment? {
        guard consume(0x7B) else { return nil }
        var kind: TopicAssignment.Kind?
        var topic: Int?
        var note: String?
        var isManual: Bool?

        skipWS()
        if !consume(0x7D) {
            while true {
                skipWS()
                guard let key = readSimpleSpan() else { return nil }
                skipWS()
                guard consume(0x3A) else { return nil }
                skipWS()
                switch key.count {
                case 4 where key.equals("kind"):
                    guard let v = readSimpleSpan() else { return nil }
                    if v.equals("topic") {
                        kind = .topic
                    } else if v.equals("aside") {
                        kind = .aside
                    } else if v.equals("noise") {
                        kind = .noise
                    } else {
                        return nil
                    }
                case 4 where key.equals("note"):
                    if !consumeNull() {
                        guard let v = readString() else { return nil }
                        note = v
                    }
                case 5 where key.equals("topic"):
                    if !consumeNull() {
                        guard let v = readInt() else { return nil }
                        topic = v
                    }
                case 8 where key.equals("isManual"):
                    if !consumeNull() {
                        guard let v = readBool() else { return nil }
                        isManual = v
                    }
                default:
                    return nil
                }
                skipWS()
                if consume(0x2C) { continue }
                guard consume(0x7D) else { return nil }
                break
            }
        }
        guard let kind else { return nil }
        return TopicAssignment(kind: kind, topic: topic, note: note, isManual: isManual)
    }

    private struct Span {
        let base: UnsafePointer<UInt8>
        let count: Int

        @inline(__always)
        func equals(_ literal: StaticString) -> Bool {
            guard count == literal.utf8CodeUnitCount else { return false }
            let target = literal.utf8Start
            for i in 0..<count where base[i] != target[i] { return false }
            return true
        }
    }

    @inline(__always)
    private mutating func skipWS() {
        while pos < bytes.count {
            let c = bytes[pos]
            if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D {
                pos += 1
            } else {
                break
            }
        }
    }

    @inline(__always)
    private mutating func consume(_ byte: UInt8) -> Bool {
        guard pos < bytes.count && bytes[pos] == byte else { return false }
        pos += 1
        return true
    }

    @inline(__always)
    private mutating func consumeNull() -> Bool {
        guard pos + 4 <= bytes.count,
            bytes[pos] == 0x6E, bytes[pos + 1] == 0x75, bytes[pos + 2] == 0x6C, bytes[pos + 3] == 0x6C
        else { return false }
        pos += 4
        return true
    }

    @inline(__always)
    private mutating func readBool() -> Bool? {
        if pos + 4 <= bytes.count,
            bytes[pos] == 0x74, bytes[pos + 1] == 0x72, bytes[pos + 2] == 0x75, bytes[pos + 3] == 0x65
        {
            pos += 4
            return true
        }
        if pos + 5 <= bytes.count,
            bytes[pos] == 0x66, bytes[pos + 1] == 0x61, bytes[pos + 2] == 0x6C,
            bytes[pos + 3] == 0x73, bytes[pos + 4] == 0x65
        {
            pos += 5
            return false
        }
        return nil
    }

    @inline(__always)
    private mutating func readInt() -> Int? {
        guard pos < bytes.count else { return nil }
        var neg = false
        if bytes[pos] == 0x2D {
            neg = true
            pos += 1
        }
        let start = pos
        var value = 0
        while pos < bytes.count {
            let c = bytes[pos]
            guard c >= 0x30 && c <= 0x39 else { break }
            let digit = Int(c - 0x30)
            let (mul, overflow1) = value.multipliedReportingOverflow(by: 10)
            if overflow1 { return nil }
            let (add, overflow2) = mul.addingReportingOverflow(digit)
            if overflow2 { return nil }
            value = add
            pos += 1
        }
        guard pos > start else { return nil }
        return neg ? -value : value
    }

    @inline(__always)
    private mutating func readSimpleSpan() -> Span? {
        guard pos < bytes.count && bytes[pos] == 0x22 else { return nil }
        pos += 1
        let start = pos
        while pos < bytes.count {
            let c = bytes[pos]
            if c == 0x22 {
                let span = Span(base: bytes.baseAddress! + start, count: pos - start)
                pos += 1
                return span
            }
            if c == 0x5C || c < 0x20 { return nil }
            pos += 1
        }
        return nil
    }

    private mutating func readString() -> String? {
        guard pos < bytes.count && bytes[pos] == 0x22 else { return nil }
        pos += 1
        let start = pos
        var hasEscape = false
        while pos < bytes.count {
            let c = bytes[pos]
            if c == 0x22 {
                if !hasEscape {
                    let s = String(
                        decoding: UnsafeBufferPointer(start: bytes.baseAddress! + start, count: pos - start),
                        as: UTF8.self)
                    pos += 1
                    return s
                }
                break
            }
            if c == 0x5C {
                hasEscape = true
                pos += 1
                guard pos < bytes.count else { return nil }
                pos += 1
                continue
            }
            if c < 0x20 { return nil }
            pos += 1
        }
        guard hasEscape else { return nil }
        // Re-scan with unescaping into a temporary UTF-8 buffer.
        pos = start
        var buf: [UInt8] = []
        var chunkStart = pos
        while pos < bytes.count {
            let c = bytes[pos]
            if c == 0x22 {
                if pos > chunkStart {
                    buf.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[chunkStart..<pos]))
                }
                pos += 1
                return String(decoding: buf, as: UTF8.self)
            }
            if c == 0x5C {
                if pos > chunkStart {
                    buf.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[chunkStart..<pos]))
                }
                pos += 1
                guard pos < bytes.count else { return nil }
                let esc = bytes[pos]
                pos += 1
                switch esc {
                case 0x22: buf.append(0x22)
                case 0x5C: buf.append(0x5C)
                case 0x2F: buf.append(0x2F)
                case 0x62: buf.append(0x08)
                case 0x66: buf.append(0x0C)
                case 0x6E: buf.append(0x0A)
                case 0x72: buf.append(0x0D)
                case 0x74: buf.append(0x09)
                case 0x75:
                    guard let u1 = readHex4() else { return nil }
                    let scalarValue: UInt32
                    if u1 >= 0xD800 && u1 <= 0xDBFF {
                        guard pos + 2 <= bytes.count, bytes[pos] == 0x5C, bytes[pos + 1] == 0x75 else { return nil }
                        pos += 2
                        guard let u2 = readHex4(), u2 >= 0xDC00 && u2 <= 0xDFFF else { return nil }
                        scalarValue = 0x10000 + ((UInt32(u1) - 0xD800) << 10) + (UInt32(u2) - 0xDC00)
                    } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                        return nil
                    } else {
                        scalarValue = UInt32(u1)
                    }
                    guard let scalar = UnicodeScalar(scalarValue) else { return nil }
                    for byte in scalar.utf8 { buf.append(byte) }
                default:
                    return nil
                }
                chunkStart = pos
                continue
            }
            pos += 1
        }
        return nil
    }

    @inline(__always)
    private mutating func readHex4() -> UInt16? {
        guard pos + 4 <= bytes.count else { return nil }
        var val: UInt16 = 0
        for _ in 0..<4 {
            guard let n = hexNibble(bytes[pos]) else { return nil }
            val = (val << 4) | UInt16(n)
            pos += 1
        }
        return val
    }

    @inline(__always)
    private func hexNibble(_ c: UInt8) -> UInt8? {
        if c >= 0x30 && c <= 0x39 { return c - 0x30 }
        if c >= 0x41 && c <= 0x46 { return c - 0x41 + 10 }
        if c >= 0x61 && c <= 0x66 { return c - 0x61 + 10 }
        return nil
    }

    private func parseUUID(_ span: Span) -> UUID? {
        guard span.count == 36 else { return nil }
        let b = span.base
        guard b[8] == 0x2D && b[13] == 0x2D && b[18] == 0x2D && b[23] == 0x2D else { return nil }
        @inline(__always)
        func byteAt(_ i: Int) -> UInt8? {
            guard let hi = hexNibble(b[i]), let lo = hexNibble(b[i + 1]) else { return nil }
            return (hi << 4) | lo
        }
        guard let b0 = byteAt(0), let b1 = byteAt(2), let b2 = byteAt(4), let b3 = byteAt(6),
            let b4 = byteAt(9), let b5 = byteAt(11),
            let b6 = byteAt(14), let b7 = byteAt(16),
            let b8 = byteAt(19), let b9 = byteAt(21),
            let b10 = byteAt(24), let b11 = byteAt(26), let b12 = byteAt(28),
            let b13 = byteAt(30), let b14 = byteAt(32), let b15 = byteAt(34)
        else { return nil }
        return UUID(uuid: (b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15))
    }

    private mutating func readISO8601() -> Date? {
        guard let span = readSimpleSpan() else { return nil }
        let b = span.base
        guard span.count == 20 || span.count == 24,
            b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54, b[13] == 0x3A, b[16] == 0x3A
        else { return nil }
        @inline(__always)
        func d(_ i: Int) -> Int64? {
            let c = b[i]
            guard c >= 0x30 && c <= 0x39 else { return nil }
            return Int64(c - 0x30)
        }
        guard let y0 = d(0), let y1 = d(1), let y2 = d(2), let y3 = d(3),
            let m0 = d(5), let m1 = d(6),
            let d0 = d(8), let d1 = d(9),
            let h0 = d(11), let h1 = d(12),
            let n0 = d(14), let n1 = d(15),
            let s0 = d(17), let s1 = d(18)
        else { return nil }
        var millis: Int64 = 0
        if span.count == 20 {
            guard b[19] == 0x5A else { return nil }
        } else {
            guard b[19] == 0x2E, b[23] == 0x5A,
                let f0 = d(20), let f1 = d(21), let f2 = d(22)
            else { return nil }
            millis = f0 * 100 + f1 * 10 + f2
        }
        let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
        let month = m0 * 10 + m1
        let day = d0 * 10 + d1
        let hour = h0 * 10 + h1
        let minute = n0 * 10 + n1
        let second = s0 * 10 + s1
        guard month >= 1 && month <= 12 && day >= 1 && day <= 31
            && hour <= 23 && minute <= 59 && second <= 59
        else { return nil }
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = (month + 9) % 12
        let doy = (153 * mp + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        let daysSince1970 = era * 146097 + doe - 719468
        let secondsSince1970 = daysSince1970 * 86400 + hour * 3600 + minute * 60 + second
        return Date(timeIntervalSince1970: Double(secondsSince1970) + Double(millis) / 1000.0)
    }
}
