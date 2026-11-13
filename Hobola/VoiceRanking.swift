import Foundation

/// How alike two voices sound, from their signatures. Used to put the likely
/// people first when a voice is merged or named.
enum VoiceRanking {
    /// Under this distance two voices count as sounding alike.
    static let alike: Float = 0.6
    /// Under this one the match is strong enough to offer by default.
    static let strong: Float = 0.35

    /// Cosine distance: 0 for the same direction, 1 for unrelated.
    static func distance(_ a: [Float], _ b: [Float]) -> Float? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        var dot: Float = 0
        var lengthA: Float = 0
        var lengthB: Float = 0
        for index in a.indices {
            dot += a[index] * b[index]
            lengthA += a[index] * a[index]
            lengthB += b[index] * b[index]
        }
        guard lengthA > 0, lengthB > 0 else { return nil }
        return 1 - dot / (lengthA.squareRoot() * lengthB.squareRoot())
    }

    /// `people` by how close they sound to `voice`, closest first. People
    /// with no signature come last, in the order given.
    static func nearest(to voice: SpeakerProfile, among people: [SpeakerProfile]) -> [(person: SpeakerProfile, distance: Float?)] {
        let measured = people.filter { $0.id != voice.id }.map { (person: $0, distance: distance(voice.centroid, $0.centroid)) }
        return measured.filter { $0.distance != nil }.sorted { $0.distance! < $1.distance! }
            + measured.filter { $0.distance == nil }
    }

    /// 1 for the same voice down to 0 at the edge of sounding alike, for the closeness bar.
    static func closeness(_ distance: Float) -> Double {
        Double(max(0, min(1, 1 - distance / alike)))
    }
}

/// Changes made by hand wait this long before they leave the Mac, so an
/// undo straight after costs nothing: no note is sent twice and no brief is
/// written twice.
struct ChangeHoldOff: Sendable {
    static let seconds: TimeInterval = 10
    private(set) var changedAt: Date = .distantPast

    mutating func touch(at now: Date = Date()) { changedAt = now }

    func remaining(at now: Date = Date()) -> TimeInterval {
        max(0, Self.seconds - now.timeIntervalSince(changedAt))
    }

    func isHolding(at now: Date = Date()) -> Bool { remaining(at: now) > 0 }
}
