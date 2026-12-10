import Foundation

/// The transcript, topics and notes arranged the way the app shows them.
///
/// Each topic is one note page. A topic that returns to an earlier subject
/// links to it rather than merging into it, so continuations are separate
/// pages joined by a link. Speech the segmenter hasn't reached yet shows as
/// "Not sorted yet", or as part of the open topic when it follows straight on.
struct Library {
    /// Reference box for a speaker profile so tens of thousands of `Line`s share
    /// an 8-byte pointer instead of embedding a ~170-byte struct by value.
    fileprivate final class SpeakerBox: @unchecked Sendable {
        let profile: SpeakerProfile
        init(_ profile: SpeakerProfile) { self.profile = profile }
    }

    /// One speaker's words inside a saved utterance.
    struct Line: Identifiable, Hashable {
        let segmentId: UUID
        let turnIndex: Int
        let start: Date
        let end: Date
        private let speakerBox: SpeakerBox?
        let text: String
        let isAside: Bool

        /// After following merges. Nil when nobody could be determined.
        var speaker: SpeakerProfile? { speakerBox?.profile }

        var id: String { "\(segmentId.uuidString)-\(turnIndex)" }

        init(
            segmentId: UUID, turnIndex: Int, start: Date, end: Date,
            speaker: SpeakerProfile?, text: String, isAside: Bool
        ) {
            self.segmentId = segmentId
            self.turnIndex = turnIndex
            self.start = start
            self.end = end
            self.speakerBox = speaker.map(SpeakerBox.init)
            self.text = text
            self.isAside = isAside
        }

        fileprivate init(
            segmentId: UUID, turnIndex: Int, start: Date, end: Date,
            speakerBox: SpeakerBox?, text: String, isAside: Bool
        ) {
            self.segmentId = segmentId
            self.turnIndex = turnIndex
            self.start = start
            self.end = end
            self.speakerBox = speakerBox
            self.text = text
            self.isAside = isAside
        }

        static func == (lhs: Line, rhs: Line) -> Bool {
            lhs.segmentId == rhs.segmentId
                && lhs.turnIndex == rhs.turnIndex
                && lhs.start == rhs.start
                && lhs.end == rhs.end
                && lhs.text == rhs.text
                && lhs.isAside == rhs.isAside
                && (lhs.speakerBox === rhs.speakerBox || lhs.speakerBox?.profile == rhs.speakerBox?.profile)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(segmentId)
            hasher.combine(turnIndex)
            hasher.combine(start)
            hasher.combine(end)
            hasher.combine(speakerBox?.profile)
            hasher.combine(text)
            hasher.combine(isAside)
        }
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
        /// Whether its newest part is a call's note.
        var isCall: Bool { parts.last?.topic.callId != nil }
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

    struct PersonStats: Hashable {
        var notes = 0
        var seconds: TimeInterval = 0
        var lastHeard: Date = .distantPast
        /// A long line they said recently, for the People page.
        var quote: Line?
    }

    static let unsortedId = -1
    /// The most of a line the People page plays to let a voice be heard.
    static let sampleSeconds: TimeInterval = 15
    /// Silence longer than this splits a conversation.
    static let conversationGap: TimeInterval = 15 * 60
    /// Unsorted speech this soon after the open topic is shown as part of it.
    static let attachGap: TimeInterval = 30 * 60
    /// A thread is live while speech in it ended this recently.
    static let liveWindow: TimeInterval = 10 * 60

    /// Most recently talked first.
    var threads: [Thread] = []
    var threadIdByTopic: [Int: Int] = [:]
    var people: [UUID: PersonStats] = [:]
    /// A line to hear each voice by when none of their speech is in a
    /// thread: voices in something filed as background noise.
    var samples: [UUID: Line] = [:]
    /// Speech heard today, in seconds.
    var todaySeconds: TimeInterval = 0

    /// Where each thread is in `threads`.
    private var positions: [Int: Int] = [:]

    var live: Thread? { threads.first(where: \.isLive) }

    func thread(_ id: Int) -> Thread? { positions[id].map { threads[$0] } }

    init() {}

    /// The threads of the last build with what each was built from. A thread
    /// whose lines, topic and note haven't changed is kept as it is, so a new
    /// line rebuilds one thread and not every thread there is, and views
    /// showing the others see the very same values and have nothing to update.
    final class Cache: @unchecked Sendable {
        fileprivate struct Entry {
            let stamp: Int
            let topic: Topic?
            let note: Note?
            /// Without the live flags, which are set on a copy.
            let thread: Thread
            let people: [UUID: PersonStats]
        }
        fileprivate var entries: [Int: Entry] = [:]

        func clear() {
            entries.removeAll(keepingCapacity: false)
        }
    }

    init(
        segments: [TranscriptSegment], topics: [Topic], notes: [Int: Note],
        assignments: [UUID: TopicAssignment], cuts: [Date] = [],
        isListening: Bool, now: Date, cache: Cache? = nil, speaker: (UUID?) -> SpeakerProfile?
    ) {
        self.init(
            segments: segments, topics: topics, notes: notes,
            assignmentLookup: { assignments[$0].map { ($0.kind, $0.topic) } },
            cuts: cuts, isListening: isListening, now: now, cache: cache, speaker: speaker)
    }

    init(
        segments: [TranscriptSegment], topics: [Topic], notes: [Int: Note],
        compactAssignments: [UUID: CompactTopicAssignment], cuts: [Date] = [],
        isListening: Bool, now: Date, cache: Cache? = nil, speaker: (UUID?) -> SpeakerProfile?
    ) {
        self.init(
            segments: segments, topics: topics, notes: notes,
            assignmentLookup: { compactAssignments[$0].map { ($0.kind, $0.topic) } },
            cuts: cuts, isListening: isListening, now: now, cache: cache, speaker: speaker)
    }

    private init(
        segments: [TranscriptSegment], topics: [Topic], notes: [Int: Note],
        assignmentLookup: (UUID) -> (kind: TopicAssignment.Kind, topic: Int?)?, cuts: [Date] = [],
        isListening: Bool, now: Date, cache: Cache? = nil, speaker: (UUID?) -> SpeakerProfile?
    ) {
        var topicsById: [Int: Topic] = [:]
        for topic in topics {
            threadIdByTopic[topic.id] = topic.id
            topicsById[topic.id] = topic
        }

        // Each voice is looked up once, with a shared reference box and a number
        // that changes when anything shown about that speaker does.
        var resolved: [UUID: (box: SpeakerBox?, stamp: Int)] = [:]
        func resolve(_ id: UUID?) -> (box: SpeakerBox?, stamp: Int) {
            guard let id else { return (nil, 0) }
            if let known = resolved[id] { return known }
            let profile = speaker(id)
            var hasher = Hasher()
            hasher.combine(profile?.id)
            hasher.combine(profile?.number)
            hasher.combine(profile?.name)
            hasher.combine(profile?.isMe)
            hasher.combine(profile?.isDiscarded)
            hasher.combine(profile?.memberId)
            hasher.combine(profile?.contactId)
            let entry = (profile.map(SpeakerBox.init), hasher.finalize())
            resolved[id] = entry
            return entry
        }

        // Which thread each utterance is in.
        typealias Member = (segment: TranscriptSegment, isAside: Bool)
        var membersByThread: [Int: [Member]] = [:]
        var threadBySegment: [UUID: Int] = [:]
        var unassigned: [TranscriptSegment] = []
        // The model keeps them in order, so sorting is rarely needed, and
        // sorting 13,000 of them takes longer than everything else here.
        var isOrdered = true
        for index in segments.indices.dropFirst() where segments[index].start < segments[index - 1].start {
            isOrdered = false
            break
        }
        for segment in isOrdered ? segments : segments.sorted(by: { $0.start < $1.start }) {
            guard let assignment = assignmentLookup(segment.id) else {
                unassigned.append(segment)
                continue
            }
            guard assignment.kind != .noise, let topic = assignment.topic, let thread = threadIdByTopic[topic] else {
                // Not shown anywhere, but its voices can still be heard on the People page.
                for (index, turn) in (segment.turns ?? []).enumerated() where turn.end - turn.start >= 2 {
                    guard let box = resolve(turn.speakerId).box else { continue }
                    let profile = box.profile
                    // The longest thing they said, up to what a sample plays.
                    let length = min(turn.end - turn.start, Self.sampleSeconds)
                    if let known = samples[profile.id], known.end.timeIntervalSince(known.start) >= length { continue }
                    samples[profile.id] = Line(
                        segmentId: segment.id, turnIndex: index, start: segment.start.addingTimeInterval(turn.start),
                        end: segment.start.addingTimeInterval(turn.start + length), speakerBox: box, text: turn.text,
                        isAside: false)
                }
                continue
            }
            membersByThread[thread, default: []].append((segment, assignment.kind == .aside))
        }

        // Speech the segmenter hasn't reached yet. When it follows straight on
        // from the open topic it most likely belongs there, so it shows there.
        // Speech after a cut the segmenter hasn't reached yet is for later notes.
        if let open = topics.last(where: { !$0.isClosed }), let thread = threadIdByTopic[open.id] {
            // From the note's start: a line filed there by hand can be past the cut.
            let cut = cuts.filter { $0 > open.firstLineAt }.min() ?? .distantFuture
            let attaches = { (segment: TranscriptSegment) in segment.start > open.lastLineAt && segment.start < cut }
            let after = unassigned.filter(attaches)
            if let first = after.first, first.start.timeIntervalSince(open.lastLineAt) < Self.attachGap {
                membersByThread[thread, default: []] += after.map { ($0, false) }
                unassigned.removeAll(where: attaches)
            }
        }
        if !unassigned.isEmpty {
            membersByThread[Self.unsortedId] = unassigned.map { ($0, false) }
        }

        let latest = segments.max { $0.end < $1.end }
        let liveSegment = isListening && latest.map { now.timeIntervalSince($0.end) < Self.liveWindow } == true
            ? latest?.id : nil

        var entries: [Int: Cache.Entry] = [:]
        for (id, members) in membersByThread {
            if let liveSegment, members.contains(where: { $0.segment.id == liveSegment }) {
                threadBySegment[liveSegment] = id
            }
            var hasher = Hasher()
            for (segment, isAside) in members {
                hasher.combine(segment.id)
                hasher.combine(segment.start)
                hasher.combine(segment.end)
                hasher.combine(isAside)
                if let turns = segment.turns, !turns.isEmpty {
                    for turn in turns {
                        hasher.combine(resolve(turn.speakerId).stamp)
                        hasher.combine(turn.start)
                        hasher.combine(turn.end)
                        hasher.combine(turn.text)
                    }
                } else {
                    hasher.combine(segment.text)
                }
            }
            let stamp = hasher.finalize()
            let topic = topicsById[id]
            let note = notes[id]
            if let known = cache?.entries[id], known.stamp == stamp, known.topic == topic, known.note == note {
                entries[id] = known
            } else {
                entries[id] = Self.entry(
                    id: id, members: members, topic: topic, note: note, stamp: stamp, speaker: { resolve($0).box })
            }
        }
        cache?.entries = entries

        threads = entries.values.map { entry in
            var thread = entry.thread
            if let liveSegment, threadBySegment[liveSegment] == thread.id, let last = thread.conversations.indices.last,
                thread.conversations[last].lines.contains(where: { $0.segmentId == liveSegment })
            {
                var conversations = thread.conversations
                conversations[last].isLive = true
                thread = Thread(
                    id: thread.id, parts: thread.parts, conversations: conversations, talk: thread.talk, isLive: true)
            }
            return thread
        }
        threads.sort { ($0.lastTalked, $0.id) > ($1.lastTalked, $1.id) }
        for (position, thread) in threads.enumerated() { positions[thread.id] = position }

        // People.
        for thread in threads {
            for (id, theirs) in entries[thread.id]?.people ?? [:] {
                var stats = people[id] ?? PersonStats()
                stats.notes += theirs.notes
                stats.seconds += theirs.seconds
                stats.lastHeard = max(stats.lastHeard, theirs.lastHeard)
                if let quote = theirs.quote, quote.end >= stats.quote?.end ?? .distantPast { stats.quote = quote }
                people[id] = stats
            }
            if Calendar.current.isDate(thread.lastTalked, inSameDayAs: now) {
                todaySeconds += thread.conversations
                    .filter { Calendar.current.isDate($0.start, inSameDayAs: now) }
                    .reduce(0) { $0 + $1.duration }
            }
        }
    }

    /// One thread built from its utterances.
    private static func entry(
        id: Int, members: [(segment: TranscriptSegment, isAside: Bool)], topic: Topic?, note: Note?, stamp: Int,
        speaker: (UUID?) -> SpeakerBox?
    ) -> Cache.Entry {
        var lines: [Line] = []
        for (segment, isAside) in members {
            guard let turns = segment.turns, !turns.isEmpty else {
                lines.append(
                    Line(
                        segmentId: segment.id, turnIndex: 0, start: segment.start, end: segment.end,
                        speakerBox: nil, text: segment.text, isAside: isAside))
                continue
            }
            for (index, turn) in turns.enumerated() {
                lines.append(
                    Line(
                        segmentId: segment.id, turnIndex: index,
                        start: segment.start.addingTimeInterval(turn.start),
                        end: segment.start.addingTimeInterval(max(turn.end, turn.start)),
                        speakerBox: speaker(turn.speakerId), text: turn.text, isAside: isAside))
            }
        }
        lines.sort { $0.start < $1.start }

        var seconds: [UUID?: (SpeakerProfile?, TimeInterval)] = [:]
        for line in lines where !line.isAside {
            seconds[line.speaker?.id, default: (line.speaker, 0)].1 += line.end.timeIntervalSince(line.start)
        }
        let talk = seconds.values.map { Talk(speaker: $0.0, seconds: $0.1) }.sorted {
            ($0.seconds, $0.id) > ($1.seconds, $1.id)
        }

        var conversations: [Conversation] = []
        var current: [Line] = []
        for line in lines {
            if let last = current.last, line.start.timeIntervalSince(last.end) > Self.conversationGap {
                conversations.append(Conversation(lines: current))
                current = []
            }
            current.append(line)
        }
        if !current.isEmpty { conversations.append(Conversation(lines: current)) }

        var people: [UUID: PersonStats] = [:]
        for talk in talk {
            guard let id = talk.speaker?.id else { continue }
            people[id, default: PersonStats()].notes += 1
            people[id, default: PersonStats()].seconds += talk.seconds
        }
        for line in lines {
            guard let id = line.speaker?.id else { continue }
            var stats = people[id] ?? PersonStats()
            stats.lastHeard = max(stats.lastHeard, line.end)
            // A recent line of 6 to 20 words.
            if line.end >= stats.quote?.end ?? .distantPast, (6...20).contains(line.text.split(separator: " ").count) {
                stats.quote = line
            }
            people[id] = stats
        }

        let parts = topic.map { [Part(topic: $0, note: note, people: talk.map(\.speaker))] } ?? []
        return Cache.Entry(
            stamp: stamp, topic: topic, note: note,
            thread: Thread(id: id, parts: parts, conversations: conversations, talk: talk), people: people)
    }
}
