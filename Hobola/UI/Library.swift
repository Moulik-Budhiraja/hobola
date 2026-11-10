import Foundation

/// The transcript, topics and notes arranged the way the app shows them.
///
/// Each topic is one note page. A topic that returns to an earlier subject
/// links to it rather than merging into it, so continuations are separate
/// pages joined by a link. Speech the segmenter hasn't reached yet shows as
/// "Not sorted yet", or as part of the open topic when it follows straight on.
struct Library {
    /// One speaker's words inside a saved utterance.
    struct Line: Identifiable, Hashable {
        let segmentId: UUID
        let turnIndex: Int
        let start: Date
        let end: Date
        /// After following merges. Nil when nobody could be determined.
        let speaker: SpeakerProfile?
        let text: String
        let isAside: Bool

        var id: String { "\(segmentId.uuidString)-\(turnIndex)" }
    }

    /// Lines with no long silence between them.
    struct Conversation: Identifiable, Hashable {
        let lines: [Line]
        var isLive = false

        var id: String { lines[0].id }
        var start: Date { lines[0].start }
        var end: Date { lines[lines.count - 1].end }
        var duration: TimeInterval { max(end.timeIntervalSince(start), 60) }
    }

    /// How long one person talked.
    struct Talk: Identifiable, Hashable {
        let speaker: SpeakerProfile?
        let seconds: TimeInterval
        var id: String { speaker?.id.uuidString ?? "unknown" }
    }

    /// One topic in a thread and its note, if it has been written.
    struct Part: Identifiable, Hashable {
        let topic: Topic
        let note: Note?
        /// Who talked in this topic, most talk first.
        var people: [SpeakerProfile?] = []
        var id: Int { topic.id }
    }

    struct Thread: Identifiable, Hashable {
        /// The first topic's ID, or `Library.unsortedId`.
        let id: Int
        /// Oldest first.
        let parts: [Part]
        let conversations: [Conversation]
        /// Most talk first.
        let talk: [Talk]
        var isLive = false

        var isUnsorted: Bool { id == Library.unsortedId }
        var lines: [Line] { conversations.flatMap(\.lines) }
        var start: Date { conversations.first?.start ?? .distantPast }
        var lastTalked: Date { conversations.last?.end ?? .distantPast }
        /// When the latest conversation started, the time lists show.
        var lastStarted: Date { conversations.last?.start ?? .distantPast }
        var duration: TimeInterval { conversations.reduce(0) { $0 + $1.duration } }

        var title: String {
            if isUnsorted { return "Not sorted yet" }
            guard let newest = parts.last else { return "Untitled" }
            return newest.note?.title ?? newest.topic.title
        }

        /// Everyone identified who talked, most talk first, with the owner last.
        /// Voices without a number yet are left out.
        var people: [SpeakerProfile?] {
            let identified = talk.compactMap(\.speaker).filter { $0.number != nil }
            return identified.filter { !$0.isMe } + identified.filter(\.isMe)
        }

        func contains(_ speakerId: UUID) -> Bool {
            talk.contains { $0.speaker?.id == speakerId }
        }

        /// "5 conversations · 1h 52m".
        var summary: String {
            let count = conversations.count
            return "\(count) conversation\(count == 1 ? "" : "s") · \(Format.duration(duration))"
        }
    }

    /// A speaker label the note writer thought was wrong.
    struct Review: Identifiable, Hashable {
        let flag: SpeakerFlag
        let threadId: Int
        let lines: [Line]
        var id: String { Library.reviewKey(flag) }
    }

    struct PersonStats: Hashable {
        var notes = 0
        var seconds: TimeInterval = 0
        var lastHeard: Date = .distantPast
        /// A long line they said recently, for the People page.
        var quote: Line?
    }

    static let unsortedId = -1
    /// Silence longer than this splits a conversation.
    static let conversationGap: TimeInterval = 15 * 60
    /// Unsorted speech this soon after the open topic is shown as part of it.
    static let attachGap: TimeInterval = 30 * 60
    /// A thread is live while speech in it ended this recently.
    static let liveWindow: TimeInterval = 10 * 60

    /// Most recently talked first.
    var threads: [Thread] = []
    var threadIdByTopic: [Int: Int] = [:]
    var reviews: [Review] = []
    var people: [UUID: PersonStats] = [:]
    /// Speech heard today, in seconds.
    var todaySeconds: TimeInterval = 0

    /// Where each thread is in `threads`.
    private var positions: [Int: Int] = [:]

    var live: Thread? { threads.first(where: \.isLive) }

    func thread(_ id: Int) -> Thread? { positions[id].map { threads[$0] } }

    static func reviewKey(_ flag: SpeakerFlag) -> String {
        "\(flag.topicId)-\(flag.segmentId.uuidString)"
    }

    init() {}

    init(
        segments: [TranscriptSegment], topics: [Topic], notes: [Int: Note],
        assignments: [UUID: TopicAssignment], flags: [SpeakerFlag], dismissed: Set<String>,
        isListening: Bool, now: Date, speaker: (UUID?) -> SpeakerProfile?
    ) {
        for topic in topics { threadIdByTopic[topic.id] = topic.id }

        func lines(of segment: TranscriptSegment, isAside: Bool) -> [Line] {
            guard let turns = segment.turns, !turns.isEmpty else {
                return [
                    Line(
                        segmentId: segment.id, turnIndex: 0, start: segment.start, end: segment.end,
                        speaker: nil, text: segment.text, isAside: isAside)
                ]
            }
            return turns.enumerated().map { index, turn in
                Line(
                    segmentId: segment.id, turnIndex: index,
                    start: segment.start.addingTimeInterval(turn.start),
                    end: segment.start.addingTimeInterval(max(turn.end, turn.start)),
                    speaker: speaker(turn.speakerId), text: turn.text, isAside: isAside)
            }
        }

        var linesByThread: [Int: [Line]] = [:]
        var linesByTopic: [Int: [Line]] = [:]
        var unassigned: [TranscriptSegment] = []
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            guard let assignment = assignments[segment.id] else {
                unassigned.append(segment)
                continue
            }
            guard assignment.kind != .noise, let topic = assignment.topic, let thread = threadIdByTopic[topic] else {
                continue
            }
            let topicLines = lines(of: segment, isAside: assignment.kind == .aside)
            linesByThread[thread, default: []] += topicLines
            linesByTopic[topic, default: []] += topicLines
        }

        // Speech the segmenter hasn't reached yet. When it follows straight on
        // from the open topic it most likely belongs there, so it shows there.
        if let open = topics.last(where: { !$0.isClosed }), let thread = threadIdByTopic[open.id] {
            let after = unassigned.filter { $0.start > open.lastLineAt }
            if let first = after.first, first.start.timeIntervalSince(open.lastLineAt) < Self.attachGap {
                let attached = after.flatMap { lines(of: $0, isAside: false) }
                linesByThread[thread, default: []] += attached
                linesByTopic[open.id, default: []] += attached
                unassigned.removeAll { $0.start > open.lastLineAt }
            }
        }
        if !unassigned.isEmpty {
            linesByThread[Self.unsortedId] = unassigned.flatMap { lines(of: $0, isAside: false) }
        }

        let latest = segments.max { $0.end < $1.end }
        let liveSegment = isListening && latest.map { now.timeIntervalSince($0.end) < Self.liveWindow } == true
            ? latest?.id : nil

        func talk(_ lines: [Line]) -> [Talk] {
            var seconds: [String: (SpeakerProfile?, TimeInterval)] = [:]
            for line in lines where !line.isAside {
                let key = line.speaker?.id.uuidString ?? "unknown"
                seconds[key, default: (line.speaker, 0)].1 += line.end.timeIntervalSince(line.start)
            }
            return seconds.values.map { Talk(speaker: $0.0, seconds: $0.1) }.sorted { $0.seconds > $1.seconds }
        }

        var partsByThread: [Int: [Part]] = [:]
        for topic in topics.sorted(by: { $0.id < $1.id }) {
            let part = Part(topic: topic, note: notes[topic.id], people: talk(linesByTopic[topic.id] ?? []).map(\.speaker))
            partsByThread[threadIdByTopic[topic.id] ?? topic.id, default: []].append(part)
        }

        for (id, threadLines) in linesByThread {
            let sorted = threadLines.sorted { $0.start < $1.start }
            var conversations: [Conversation] = []
            var current: [Line] = []
            for line in sorted {
                if let last = current.last, line.start.timeIntervalSince(last.end) > Self.conversationGap {
                    conversations.append(Conversation(lines: current))
                    current = []
                }
                current.append(line)
            }
            if !current.isEmpty { conversations.append(Conversation(lines: current)) }

            var isLive = false
            if let liveSegment, let last = conversations.indices.last,
                conversations[last].lines.contains(where: { $0.segmentId == liveSegment })
            {
                conversations[last].isLive = true
                isLive = true
            }

            threads.append(
                Thread(
                    id: id, parts: partsByThread[id] ?? [], conversations: conversations, talk: talk(sorted),
                    isLive: isLive))
        }
        threads.sort { $0.lastTalked > $1.lastTalked }
        for (position, thread) in threads.enumerated() { positions[thread.id] = position }

        // People.
        for thread in threads {
            for talk in thread.talk {
                guard let id = talk.speaker?.id else { continue }
                people[id, default: PersonStats()].notes += 1
                people[id, default: PersonStats()].seconds += talk.seconds
            }
            for line in thread.lines {
                guard let id = line.speaker?.id else { continue }
                var stats = people[id] ?? PersonStats()
                stats.lastHeard = max(stats.lastHeard, line.end)
                // A recent line of 6 to 20 words.
                if (6...20).contains(line.text.split(separator: " ").count),
                    line.end >= stats.quote?.end ?? .distantPast
                {
                    stats.quote = line
                }
                people[id] = stats
            }
            if Calendar.current.isDate(thread.lastTalked, inSameDayAs: now) {
                todaySeconds += thread.conversations
                    .filter { Calendar.current.isDate($0.start, inSameDayAs: now) }
                    .reduce(0) { $0 + $1.duration }
            }
        }

        // Reviews.
        for flag in flags where !dismissed.contains(Self.reviewKey(flag)) {
            guard let threadId = threadIdByTopic[flag.topicId], let thread = thread(threadId) else { continue }
            let flagged = thread.lines.filter { $0.segmentId == flag.segmentId }
            guard !flagged.isEmpty else { continue }
            reviews.append(Review(flag: flag, threadId: threadId, lines: flagged))
        }
    }
}
