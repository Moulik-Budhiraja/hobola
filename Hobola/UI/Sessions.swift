import Foundation
import Observation

extension Library {
    /// Notes that came out of one stretch of talking: a long conversation or
    /// call that covered several subjects, which the segmenter split into a
    /// note each. Lists show them together under who was there. Each note is
    /// still filed, shared and moved by itself.
    struct Session: Identifiable, Hashable {
        /// Newest first, as lists show notes.
        let threads: [Thread]

        /// The oldest note's ID, which stays the same as later notes join.
        var id: Int { threads[threads.count - 1].id }
        var start: Date { threads.compactMap { $0.conversations.last?.start }.min() ?? .distantPast }
        var end: Date { threads.map(\.lastTalked).max() ?? .distantPast }
        var duration: TimeInterval { max(end.timeIntervalSince(start), 60) }
        var isLive: Bool { threads.contains(where: \.isLive) }

        /// Everyone identified in any of its notes, most talk first, with the owner last.
        var people: [SpeakerProfile?] {
            var seconds: [UUID: (speaker: SpeakerProfile, seconds: TimeInterval)] = [:]
            for thread in threads {
                for talk in thread.talk {
                    guard let speaker = talk.speaker, speaker.number != nil else { continue }
                    seconds[speaker.id, default: (speaker, 0)].seconds += talk.seconds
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

    /// Notes this soon after one another are one stretch of talking. The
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

    /// Whether `newer` carried straight on from `older`: no long silence
    /// between them, and someone other than the owner in both. A note with
    /// nobody else identified goes with whatever it's next to.
    static func follows(_ newer: Thread, _ older: Thread) -> Bool {
        guard !newer.isUnsorted, !older.isUnsorted, let later = newer.conversations.last,
            let earlier = older.conversations.last,
            later.start.timeIntervalSince(earlier.end) <= sessionGap
        else { return false }
        let theirs = others(in: newer)
        let ours = others(in: older)
        return theirs.isEmpty || ours.isEmpty || theirs.contains(where: ours.contains)
    }

    private static func others(in thread: Thread) -> [UUID] {
        thread.talk.compactMap { talk in
            guard let speaker = talk.speaker, speaker.number != nil, !speaker.isMe else { return nil }
            return speaker.id
        }
    }
}

/// Which sessions are folded up in lists, kept across launches.
@MainActor
@Observable
final class SessionFolds {
    static let shared = SessionFolds()

    private static let key = "foldedSessions"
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
