import Foundation

/// A stretch of conversation about one subject. Topics form a straight sequence
/// in time: only the most recent one is open, and closed topics are final.
struct Topic: Codable, Identifiable, Hashable {
    let id: Int
    var title: String
    var description: String
    /// An earlier topic this one returns to.
    var continues: Int?
    var isClosed: Bool
    var firstLineAt: Date
    var lastLineAt: Date
    var createdAt: Date
    var updatedAt: Date
    /// The call this topic is, for a call's note. A call is its own topic
    /// and the segmenter never sees its lines.
    var callId: String? = nil
    /// The title the owner gave it by hand. The segmenter and note writer
    /// keep it when they write the topic and its note again.
    var manualTitle: String? = nil

    var label: String { "T\(id)" }
}

/// Where one utterance went.
struct TopicAssignment: Codable, Hashable {
    enum Kind: String, Codable {
        /// Part of the topic's conversation.
        case topic
        /// A short detour inside the topic. The note writer can leave it out.
        case aside
        /// Not part of any conversation: TV, music, someone else's talk.
        case noise
    }

    var kind: Kind
    /// Nil for noise.
    var topic: Int?
    /// What an aside was about, or what the noise was.
    var note: String?
    /// Set when the owner moved the line here by hand, so a segmenter run
    /// that began before the move doesn't put it back.
    var isManual: Bool? = nil
}

/// Compact 8-byte representation of a `TopicAssignment`'s routing fields
/// (`kind` and `topic`) kept in `AppModel` for every saved utterance.
struct CompactTopicAssignment: Hashable, Sendable {
    private let raw: UInt64

    init(kind: TopicAssignment.Kind, topic: Int?) {
        let kindBits: UInt64 = switch kind {
        case .topic: 0
        case .aside: 1
        case .noise: 2
        }
        let hasTopic: UInt64 = topic != nil ? (1 << 2) : 0
        let topicBits = UInt64(bitPattern: Int64(Int32(topic ?? 0))) & 0xFFFF_FFFF
        raw = kindBits | hasTopic | (topicBits << 32)
    }

    init(_ assignment: TopicAssignment) {
        self.init(kind: assignment.kind, topic: assignment.topic)
    }

    var kind: TopicAssignment.Kind {
        switch raw & 0b11 {
        case 1: .aside
        case 2: .noise
        default: .topic
        }
    }

    var topic: Int? {
        guard (raw & (1 << 2)) != 0 else { return nil }
        return Int(Int32(truncatingIfNeeded: raw >> 32))
    }
}

/// Rules shared by the `topics` command the agent runs and the app's final check.
enum TopicRules {
    /// Silence longer than this always starts a new topic.
    static let maxGap: TimeInterval = 6 * 3600
}

// MARK: - Run state

/// One line of transcript in a segmenter run, which is one saved utterance.
struct RunLine: Codable, Hashable {
    enum Region: String, Codable {
        case context
        case decide
        case lookahead
    }

    /// "L12". Numbered per run.
    let label: String
    let segmentId: UUID
    let start: Date
    let end: Date
    let region: Region
    /// Rendered speakers and text, e.g. `[S2 Jeffrey] text [S1 Moulik (me)] text`.
    let text: String
    var assignment: TopicAssignment?
}

/// Everything one segmenter run works on. The app writes it into the run's
/// working folder, the agent changes it only through `./topics`, and the app
/// reads it back and saves the result.
struct RunState: Codable {
    var lines: [RunLine]
    /// Recent topics for context, plus the open topic and any created this run.
    var topics: [Topic]
    var openTopicId: Int?
    /// Topics this run may change: the one open at the start, and new ones.
    var editableTopicIds: Set<Int>
    var nextTopicId: Int
    /// The first number this run could give a new topic, which is the
    /// store's next number when the run began. Nil in runs from before this
    /// was kept.
    var baseTopicId: Int? = nil
    /// Whether the open topic has lines from before this run's context.
    var openTopicHasEarlierLines: Bool
    /// The topic that was open when the run started.
    let initialOpenTopicId: Int?
    let initialOpenTopicHasEarlierLines: Bool
    let createdAt: Date
    /// The cut this run stops at, when it was run for one. Nil in runs
    /// made the usual way, and in runs from before cuts.
    var cut: Date? = nil

    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    // MARK: Lookup

    func index(of label: String) throws -> Int {
        let normalized = label.uppercased().hasPrefix("L") ? label.uppercased() : "L\(label)"
        guard let index = lines.firstIndex(where: { $0.label == normalized }) else {
            throw Failure("There is no line \(label). Lines in this run are \(lines.first?.label ?? "-") to \(lines.last?.label ?? "-").")
        }
        return index
    }

    func topic(_ id: Int) -> Topic? {
        topics.first { $0.id == id }
    }

    func topicId(from text: String) throws -> Int {
        let digits = text.uppercased().hasPrefix("T") ? String(text.dropFirst()) : text
        guard let id = Int(digits), topic(id) != nil else {
            throw Failure("There is no topic \(text) in this run. Run ./topics list to see them.")
        }
        return id
    }

    func range(_ region: RunLine.Region) -> ClosedRange<Int>? {
        guard let first = lines.firstIndex(where: { $0.region == region }),
            let last = lines.lastIndex(where: { $0.region == region })
        else { return nil }
        return first...last
    }

    /// A line this run may assign: anything in the decide region, or a line
    /// already in the open topic.
    private func isEditable(_ index: Int) -> Bool {
        let line = lines[index]
        switch line.region {
        case .decide: return true
        case .lookahead: return false
        case .context:
            guard let open = openTopicId, let assignment = line.assignment else { return false }
            return assignment.topic == open || (assignment.kind == .noise && isInsideOpenTopic(index))
        }
    }

    private func isInsideOpenTopic(_ index: Int) -> Bool {
        guard let open = openTopicId else { return false }
        let earlier = lines[..<index].last { $0.assignment?.kind != .noise && $0.assignment != nil }
        return earlier?.assignment?.topic == open
    }

    private func requireEditable(_ range: ClosedRange<Int>) throws {
        for index in range where !isEditable(index) {
            let line = lines[index]
            switch line.region {
            case .lookahead:
                throw Failure("\(line.label) is in the look-ahead. Read it, but leave it for the next run.")
            default:
                throw Failure("\(line.label) belongs to a closed topic, which is final.")
            }
        }
    }

    private func requireOpenTopic() throws -> Int {
        guard let open = openTopicId else {
            throw Failure("There is no open topic yet. Start one with ./topics new.")
        }
        return open
    }

    /// Refreshes a topic's line times from this run's lines. The app recomputes
    /// them from all saved lines when it saves the run.
    private mutating func touch(_ id: Int) {
        guard let index = topics.firstIndex(where: { $0.id == id }) else { return }
        let assigned = lines.filter { $0.assignment?.topic == id }
        if let first = assigned.first {
            topics[index].firstLineAt = min(topics[index].firstLineAt, first.start)
        }
        if let last = assigned.last {
            topics[index].lastLineAt = last.start
        }
        topics[index].updatedAt = Date()
    }

    private func lineRange(_ from: String, _ to: String) throws -> ClosedRange<Int> {
        let start = try index(of: from)
        let end = try index(of: to)
        guard start <= end else { throw Failure("\(from) comes after \(to).") }
        return start...end
    }

    // MARK: Commands

    /// Assigns every unassigned line up to `label` to the open topic.
    mutating func extend(to label: String) throws -> String {
        let open = try requireOpenTopic()
        let target = try index(of: label)
        guard let decide = range(.decide), target >= decide.lowerBound else {
            throw Failure("\(label) is not in the decide region. Extend only into the decide region.")
        }
        guard target <= decide.upperBound else {
            throw Failure("\(label) is in the look-ahead. Read it, but leave it for the next run.")
        }

        var assigned = 0
        var previousTime = topic(open)?.lastLineAt
        for index in lines.indices where index <= target {
            let line = lines[index]
            if line.assignment?.topic == open || line.assignment?.kind == .noise {
                if line.assignment?.kind != .noise { previousTime = line.start }
                continue
            }
            guard line.assignment == nil, line.region == .decide else { continue }
            if let previousTime, line.start.timeIntervalSince(previousTime) > TopicRules.maxGap {
                throw Failure(
                    "\(line.label) comes more than 6 hours after the topic's previous line, so it must start a new topic. "
                        + "Run ./topics new --from \(line.label) (with --continues \(topicLabel(open)) if it is the same subject). "
                        + "Lines before \(line.label) were assigned.")
            }
            lines[index].assignment = TopicAssignment(kind: .topic, topic: open)
            previousTime = line.start
            assigned += 1
        }
        touch(open)
        return "Assigned \(assigned) line\(assigned == 1 ? "" : "s") to \(topicLabel(open)). It now runs through \(label.uppercased())."
    }

    /// Starts a new topic at `label` and closes the open one.
    mutating func newTopic(from label: String, title: String, description: String, continues: String?) throws -> String {
        let start = try index(of: label)
        try requireEditable(start...start)
        let startLine = lines[start]
        guard startLine.assignment?.kind != .noise else {
            throw Failure("\(startLine.label) is marked as noise. Start the topic at the first line of real conversation.")
        }
        try requireTitle(title, description: description)
        let continuesId = try continues.map { try topicId(from: $0) }

        // Every line before the new topic must already belong somewhere.
        if let decide = range(.decide) {
            let gaps = lines.indices.filter { $0 >= decide.lowerBound && $0 < start && lines[$0].assignment == nil }
            if let first = gaps.first, let last = gaps.last {
                throw Failure(
                    "\(lines[first].label)–\(lines[last].label) before \(startLine.label) are unassigned. "
                        + "Extend the open topic over them or mark them as noise first.")
            }
        }

        if let open = openTopicId {
            let remaining = lines.indices.filter { $0 < start && lines[$0].assignment?.topic == open }
            if remaining.isEmpty && !openTopicHasEarlierLines {
                throw Failure(
                    "Starting at \(startLine.label) would leave \(topicLabel(open)) with no lines. "
                        + "If \(topicLabel(open)) is about something else, retitle it with ./topics update instead.")
            }
            // Lines from the start onward leave the old topic. Noise stays noise.
            for index in lines.indices where index >= start && lines[index].assignment?.topic == open {
                lines[index].assignment = nil
            }
            if let topicIndex = topics.firstIndex(where: { $0.id == open }) {
                topics[topicIndex].isClosed = true
            }
            touch(open)
        }

        let id = nextTopicId
        nextTopicId += 1
        let now = Date()
        topics.append(
            Topic(
                id: id, title: title, description: description, continues: continuesId, isClosed: false,
                firstLineAt: startLine.start, lastLineAt: startLine.start, createdAt: now, updatedAt: now))
        lines[start].assignment = TopicAssignment(kind: .topic, topic: id)
        let closed = openTopicId.map { " \(topicLabel($0)) is now closed." } ?? ""
        openTopicId = id
        openTopicHasEarlierLines = false
        editableTopicIds.insert(id)
        return "Started T\(id) \"\(title)\" at \(startLine.label).\(closed) Use ./topics extend to add the lines after it."
    }

    mutating func markAside(from: String, to: String, note: String) throws -> String {
        let open = try requireOpenTopic()
        let range = try lineRange(from, to)
        try requireEditable(range)
        guard !note.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw Failure("Give the aside a --note saying what it was about.")
        }
        if let first = lines.firstIndex(where: { $0.assignment?.topic == open }), range.lowerBound <= first,
            !openTopicHasEarlierLines
        {
            throw Failure("An aside can't start a topic. \(lines[range.lowerBound].label) is at or before the start of \(topicLabel(open)).")
        }
        for index in range where lines[index].assignment?.kind != .noise {
            lines[index].assignment = TopicAssignment(kind: .aside, topic: open, note: note)
        }
        touch(open)
        return "Marked \(Self.compact(range.map { lines[$0].label })) as an aside in \(topicLabel(open))."
    }

    mutating func markNoise(from: String, to: String, reason: String) throws -> String {
        let range = try lineRange(from, to)
        try requireEditable(range)
        guard !reason.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw Failure("Give a --reason saying what the noise was.")
        }
        let touched = Set(range.compactMap { lines[$0].assignment?.topic })
        for index in range {
            lines[index].assignment = TopicAssignment(kind: .noise, topic: nil, note: reason)
        }
        for id in touched { touch(id) }
        return "Marked \(Self.compact(range.map { lines[$0].label })) as noise."
    }

    mutating func update(_ topicText: String?, title: String?, description: String?) throws -> String {
        let id = try topicText.map { try topicId(from: $0) } ?? requireOpenTopic()
        guard editableTopicIds.contains(id), let index = topics.firstIndex(where: { $0.id == id }) else {
            throw Failure("\(topicLabel(id)) was closed before this run, so it is final.")
        }
        guard title != nil || description != nil else {
            throw Failure("Pass --title, --description or both.")
        }
        try requireTitle(title ?? topics[index].title, description: description ?? topics[index].description)
        if let title { topics[index].title = title }
        if let description { topics[index].description = description }
        topics[index].updatedAt = Date()
        return "Updated \(topicLabel(id))."
    }

    mutating func link(_ topicText: String, continues earlierText: String) throws -> String {
        let id = try topicId(from: topicText)
        let earlier = try topicId(from: earlierText)
        guard editableTopicIds.contains(id), let index = topics.firstIndex(where: { $0.id == id }) else {
            throw Failure("\(topicLabel(id)) was closed before this run, so it is final.")
        }
        guard earlier < id else {
            throw Failure("A topic can only continue an earlier topic. \(topicLabel(earlier)) is not earlier than \(topicLabel(id)).")
        }
        topics[index].continues = earlier
        topics[index].updatedAt = Date()
        return "\(topicLabel(id)) now continues \(topicLabel(earlier))."
    }

    /// Problems that would stop the app from saving this run.
    func problems() -> [String] {
        var problems: [String] = []
        if let decide = range(.decide) {
            let unassigned = decide.filter { lines[$0].assignment == nil }.map { lines[$0].label }
            if !unassigned.isEmpty {
                problems.append("Unassigned lines in the decide region: \(Self.compact(unassigned)).")
            }
        }
        if let lookahead = range(.lookahead) {
            let assigned = lookahead.filter { lines[$0].assignment != nil }.map { lines[$0].label }
            if !assigned.isEmpty {
                problems.append("Look-ahead lines must stay unassigned: \(Self.compact(assigned)).")
            }
        }
        for id in editableTopicIds.sorted() {
            guard let topic = topic(id) else { continue }
            let hasLines = lines.contains { $0.assignment?.topic == id && $0.assignment?.kind == .topic }
            let hadEarlier = id == initialOpenTopicId && initialOpenTopicHasEarlierLines
            if !hasLines && !hadEarlier {
                problems.append("\(topic.label) has no lines of conversation. Remove it by starting the next topic at its first line, or give it lines.")
            }
            if topic.title.trimmingCharacters(in: .whitespaces).isEmpty || topic.description.trimmingCharacters(in: .whitespaces).isEmpty {
                problems.append("\(topic.label) needs a title and a description.")
            }
        }
        return problems
    }

    // MARK: Helpers

    func topicLabel(_ id: Int) -> String {
        if let topic = topic(id) { return "\(topic.label) \"\(topic.title)\"" }
        return "T\(id)"
    }

    private func requireTitle(_ title: String, description: String) throws {
        let words = title.split(separator: " ").count
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty, words <= 12 else {
            throw Failure("Keep the title to 3 to 8 words. \"\(title)\" has \(words).")
        }
        guard !description.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw Failure("Give the topic a --description of one or two sentences.")
        }
    }

    /// "L1–L4, L9" from a list of labels in order.
    static func compact(_ labels: [String]) -> String {
        let numbers = labels.compactMap { Int($0.dropFirst()) }
        var parts: [String] = []
        var runStart: Int?
        var previous: Int?
        for number in numbers + [Int.min] {
            if let prev = previous, number == prev + 1 {
                previous = number
                continue
            }
            if let start = runStart, let prev = previous {
                parts.append(start == prev ? "L\(start)" : "L\(start)–L\(prev)")
            }
            runStart = number
            previous = number
        }
        return parts.joined(separator: ", ")
    }
}
