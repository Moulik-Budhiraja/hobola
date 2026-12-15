import Foundation
import Observation

extension Library {
    /// Calls that ran straight on from one another with the same people,
    /// such as a call that dropped and was picked up again, which made a
    /// note each. Lists show them together under who was there. Each note is
    /// still filed, shared and moved by itself. Notes from talking in person
    /// are never grouped, however closely they follow one another.
    struct Session: Identifiable, Hashable {
        /// Newest first, as lists show notes.
        let threads: [Thread]

        /// The oldest note's ID, which stays the same as later notes join.
        var id: Int { threads[threads.count - 1].id }
        var start: Date { threads.compactMap { $0.conversations.last?.start }.min() ?? .distantPast }
        var end: Date { threads.map(\.lastTalked).max() ?? .distantPast }
        var duration: TimeInterval { max(end.timeIntervalSince(start), 60) }
        var isLive: Bool { threads.contains(where: \.isLive) }

        /// Everyone identified in this stretch of any of its notes, most talk
        /// first, with the owner last. Someone who only talked about one of
        /// the subjects another day isn't counted.
        var people: [SpeakerProfile?] {
            var seconds: [UUID: (speaker: SpeakerProfile, seconds: TimeInterval)] = [:]
            for thread in threads {
                for (id, talk) in Library.latestTalk(in: thread) {
                    seconds[id, default: (talk.speaker, 0)].seconds += talk.seconds
                }
            }
            let ranked = seconds.values
                .sorted { ($0.seconds, $0.speaker.id.uuidString) > ($1.seconds, $1.speaker.id.uuidString) }
                .map(\.speaker)
            return ranked.filter { !$0.isMe } + ranked.filter(\.isMe)
        }

        /// "11 notes · 51m".
        var summary: String { "\(threads.count) notes · \(Format.duration(duration))" }
    }

    /// Every note of the call `thread` is from, oldest first: notes with
    /// lines from the same call, and calls that ran straight on from it, as
    /// lists group them. `callOf` gives each call line's call. Empty when the
    /// note has no call lines.
    static func callNotes(of thread: Thread, in threads: [Thread], callOf: [UUID: String]) -> [Thread] {
        func calls(_ thread: Thread) -> Set<String> {
            Set(thread.lines.compactMap { callOf[$0.segmentId] })
        }
        guard !calls(thread).isEmpty else { return [] }
        let sorted = threads.filter { !$0.isUnsorted }
        var ids: Set<Int> = [thread.id]
        if let session = sessions(sorted.sorted { $0.lastStarted > $1.lastStarted })
            .first(where: { $0.threads.contains { $0.id == thread.id } })
        {
            ids.formUnion(session.threads.map(\.id))
        }
        // Notes made from a call's lines, such as ones moved out of it.
        let callIds = sorted.filter { ids.contains($0.id) }.reduce(into: Set<String>()) { $0.formUnion(calls($1)) }
        for other in sorted where !calls(other).isDisjoint(with: callIds) { ids.insert(other.id) }
        return sorted.filter { ids.contains($0.id) }.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// Calls this soon after one another are one stretch of talking. The
    /// same silence that splits a note's transcript into conversations.
    static let sessionGap = conversationGap

    /// Groups a list of notes, newest first, into sessions. A note that
    /// stands alone is a session of one.
    static func sessions(_ threads: [Thread]) -> [Session] {
        var groups: [[Thread]] = []
        for thread in threads {
            if let newer = groups.last?.last, follows(newer, thread) {
                groups[groups.count - 1].append(thread)
            } else {
                groups.append([thread])
            }
        }
        return groups.map(Session.init)
    }

    /// Whether `newer` carried straight on from `older`: both are calls, with
    /// no long silence between their latest conversations, and someone
    /// other than the owner in both of those. A call with nobody else
    /// identified goes with the call it's next to.
    static func follows(_ newer: Thread, _ older: Thread) -> Bool {
        guard newer.isCall, older.isCall, let later = newer.conversations.last,
            let earlier = older.conversations.last,
            later.start.timeIntervalSince(earlier.end) <= sessionGap
        else { return false }
        let theirs = others(in: newer)
        let ours = others(in: older)
        return theirs.isEmpty || ours.isEmpty || !theirs.isDisjoint(with: ours)
    }

    /// How long each identified person talked in a note's latest
    /// conversation, the one that puts it where it is in a list. A note
    /// talked about on several days has other people in its earlier ones.
    fileprivate static func latestTalk(in thread: Thread) -> [UUID: (speaker: SpeakerProfile, seconds: TimeInterval)] {
        var seconds: [UUID: (speaker: SpeakerProfile, seconds: TimeInterval)] = [:]
        for line in thread.conversations.last?.lines ?? [] where !line.isAside {
            guard let speaker = line.speaker, speaker.number != nil else { continue }
            seconds[speaker.id, default: (speaker, 0)].seconds += line.end.timeIntervalSince(line.start)
        }
        return seconds
    }

    private static func others(in thread: Thread) -> Set<UUID> {
        Set(latestTalk(in: thread).values.filter { !$0.speaker.isMe }.map(\.speaker.id))
    }
}

/// Which sessions are folded up in lists, kept across launches.
@MainActor
@Observable
final class SessionFolds {
    static let shared = SessionFolds()

    private static let key = ServerProfile.current.key("foldedSessions")
    /// The most that are remembered. Older ones open again.
    private static let kept = 500

    private(set) var folded: [Int] = UserDefaults.standard.array(forKey: SessionFolds.key) as? [Int] ?? []

    func isFolded(_ session: Library.Session) -> Bool {
        folded.contains(session.id)
    }

    func toggle(_ session: Library.Session) {
        if let index = folded.firstIndex(of: session.id) {
            folded.remove(at: index)
        } else {
            folded.append(session.id)
            folded = Array(folded.suffix(Self.kept))
        }
        UserDefaults.standard.set(folded, forKey: Self.key)
    }
}
