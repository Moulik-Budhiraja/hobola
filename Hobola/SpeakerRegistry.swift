import FluidAudio
import Foundation

/// A voice Hobola has heard. Profiles start provisional (no number) and get a
/// permanent "Speaker N" number once they have spoken enough or been named.
struct SpeakerProfile: Codable, Identifiable, Hashable {
    let id: UUID
    var number: Int?
    var name: String?
    var isMe: Bool
    /// L2-normalized mean of the voice embeddings matched to this speaker.
    var centroid: [Float]
    var speechSeconds: Double
    var firstSeen: Date
    var lastSeen: Date
    /// Set when this speaker was merged into another. Old transcript lines
    /// still point at this id, so the profile stays as a redirect.
    var mergedInto: UUID?
    /// The notes server account this voice belongs to, once linked.
    var memberId: String?

    var isProvisional: Bool { number == nil }

    var displayName: String {
        if let name, !name.isEmpty { return name }
        if isMe { return "Me" }
        if let number { return "Speaker \(number)" }
        return "Unknown voice"
    }
}

/// Who spoke when inside one utterance, in seconds from the utterance start.
struct SpeakerSpan {
    let speakerId: UUID?
    let start: TimeInterval
    let end: TimeInterval
    /// How strongly this speaker is active in the span. Decides who gets a
    /// word when two people talk over each other.
    let activity: Float
}

/// Owns the diarizer and the global speaker list. Sortformer finds who spoke
/// when inside each utterance, then every voice it finds is embedded from its
/// own audio and matched against the saved profiles by cosine distance.
actor SpeakerRegistry {
    /// Below this cosine distance a voice is the same speaker. On real recordings
    /// the same person's clips were 0.3 to 0.45 apart and different people about
    /// 0.7. Erring low splits one person into two profiles, which a merge fixes;
    /// erring high mixes two people into one, which is much harder to undo.
    private static let matchThreshold: Float = 0.5
    /// Below this distance (and with enough speech) the match also refines the centroid.
    private static let updateThreshold: Float = 0.3
    private static let minUpdateSeconds: Double = 2
    /// Sortformer voices with less speech than this in an utterance are
    /// usually a blip inside someone else's speech, so they are ignored.
    private static let minVoiceSeconds: Double = 0.4
    /// Shorter voices can match an existing speaker but never create a new one.
    private static let minNewSpeakerSeconds: Double = 3
    /// The embedding model takes at most a 10 s window.
    private static let maxEmbeddingSamples = 10 * VadManager.sampleRate
    /// A provisional speaker gets a number after this much total speech.
    private static let promotionSeconds: Double = 30
    /// Provisional speakers not heard for this long are deleted.
    private static let provisionalLifetime: TimeInterval = 14 * 24 * 3600

    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("speakers.json")

    /// Who spoke when. One pass covers a whole utterance (up to ~30 s), and it
    /// separates quick back-and-forth and overlapping speech far better than
    /// the pyannote diarizer, which works in 10 s windows.
    private let sortformer: OfflineSortformerDiarizer
    /// Only used to embed voices (WeSpeaker), not to diarize.
    private let diarizer: DiarizerManager
    private var profiles: [UUID: SpeakerProfile] = [:]
    private var nextNumber = 1

    /// Called with the full profile list after every change.
    private var onChange: (@Sendable ([SpeakerProfile]) -> Void)?

    init(sortformer: OfflineSortformerDiarizer, embeddingModels: DiarizerModels) {
        self.sortformer = sortformer
        let diarizer = DiarizerManager()
        diarizer.initialize(models: embeddingModels)
        self.diarizer = diarizer

        if let stored = Self.loadStored() {
            nextNumber = stored.nextNumber
            profiles = Dictionary(uniqueKeysWithValues: stored.profiles.map { ($0.id, $0) })
        }
        // Drop provisional voices nobody has heard in a while, e.g. strangers in a café.
        let cutoff = Date().addingTimeInterval(-Self.provisionalLifetime)
        profiles = profiles.filter { !($1.isProvisional && $1.mergedInto == nil && $1.lastSeen < cutoff) }
    }

    func setOnChange(_ handler: @escaping @Sendable ([SpeakerProfile]) -> Void) {
        onChange = handler
        handler(Array(profiles.values))
    }

    // MARK: - Identification

    func identify(_ samples: [Float], at date: Date) -> [SpeakerSpan] {
        guard let timeline = try? sortformer.processComplete(samples) else { return [] }
        let voices = timeline.speakers.values
            .map { $0.finalizedSegments.map { (start: Double($0.startTime), end: Double($0.endTime), activity: $0.activity) } }
            .filter { segments in segments.reduce(0) { $0 + $1.end - $1.start } >= Self.minVoiceSeconds }

        var spans: [SpeakerSpan] = []
        for (index, segments) in voices.enumerated() {
            let others = voices.enumerated().filter { $0.offset != index }.flatMap(\.element)
            let seconds = segments.reduce(0) { $0 + $1.end - $1.start }
            let id = embedding(for: Self.soloAudio(segments, excluding: others, in: samples))
                .flatMap { match($0, seconds: seconds, at: date) }
            spans += segments.map { SpeakerSpan(speakerId: id, start: $0.start, end: $0.end, activity: $0.activity) }
        }
        save()
        return spans.sorted { $0.start < $1.start }
    }

    /// The audio where this voice talks and nobody else does, so overlapping
    /// speech does not blur its embedding. Falls back to all of its audio when
    /// it never talks alone.
    private static func soloAudio(
        _ segments: [(start: Double, end: Double, activity: Float)],
        excluding others: [(start: Double, end: Double, activity: Float)],
        in samples: [Float]
    ) -> [Float] {
        func audio(_ start: Double, _ end: Double) -> ArraySlice<Float> {
            let rate = Double(VadManager.sampleRate)
            let lower = min(max(Int(start * rate), 0), samples.count)
            let upper = min(max(Int(end * rate), lower), samples.count)
            return samples[lower..<upper]
        }

        var solo: [Float] = []
        var all: [Float] = []
        for segment in segments {
            all += audio(segment.start, segment.end)
            // Split the segment around any overlap with other voices.
            var cursor = segment.start
            for other in others.sorted(by: { $0.start < $1.start }) where other.end > cursor && other.start < segment.end {
                if other.start > cursor { solo += audio(cursor, other.start) }
                cursor = max(cursor, other.end)
            }
            if cursor < segment.end { solo += audio(cursor, segment.end) }
        }
        return solo.count >= VadManager.sampleRate / 2 ? solo : all
    }

    /// Returns the matching speaker, a new provisional speaker, or nil when the
    /// voice is too short to trust as a new person.
    private func match(_ embedding: [Float], seconds: Double, at date: Date) -> UUID? {
        let best = profiles.values
            .filter { $0.mergedInto == nil && !$0.centroid.isEmpty }
            .map { ($0.id, SpeakerUtilities.cosineDistance(embedding, $0.centroid)) }
            .min { $0.1 < $1.1 }

        if let (id, distance) = best, distance < Self.matchThreshold {
            if distance < Self.updateThreshold && seconds >= Self.minUpdateSeconds {
                addEmbedding(embedding, seconds: seconds, to: id)
            }
            profiles[id]?.speechSeconds += seconds
            profiles[id]?.lastSeen = date
            promoteIfReady(id)
            return id
        }

        guard seconds >= Self.minNewSpeakerSeconds else { return nil }
        let profile = SpeakerProfile(
            id: UUID(), number: nil, name: nil, isMe: false, centroid: embedding,
            speechSeconds: seconds, firstSeen: date, lastSeen: date, mergedInto: nil)
        profiles[profile.id] = profile
        promoteIfReady(profile.id)
        return profile.id
    }

    private func promoteIfReady(_ id: UUID) {
        guard let profile = profiles[id], profile.isProvisional,
            profile.speechSeconds >= Self.promotionSeconds || profile.name != nil || profile.isMe
        else { return }
        profiles[id]?.number = nextNumber
        nextNumber += 1
    }

    // MARK: - Editing

    /// Voice embedding for a clip of one person talking, or nil if it is too short.
    func embedding(for clip: [Float]) -> [Float]? {
        guard clip.count >= VadManager.sampleRate / 2,
            let embedding = try? diarizer.extractSpeakerEmbedding(from: clip.prefix(Self.maxEmbeddingSamples))
        else { return nil }
        return normalized(embedding)
    }

    /// The numbered or named speaker this voice matches, if any. Used to
    /// re-check unknown lines, so provisional voices are not candidates.
    func knownSpeaker(matching embedding: [Float]) -> UUID? {
        let best = profiles.values
            .filter { $0.mergedInto == nil && !$0.isProvisional && !$0.centroid.isEmpty }
            .map { ($0.id, SpeakerUtilities.cosineDistance(embedding, $0.centroid)) }
            .min { $0.1 < $1.1 }
        guard let (id, distance) = best, distance < Self.matchThreshold else { return nil }
        return id
    }

    /// Moves a line's speech from one speaker to another after the user
    /// reassigns it. The user has confirmed the voice, so the embedding updates
    /// the target's centroid whatever its distance.
    func reassign(embedding: [Float]?, seconds: Double, from sourceId: UUID?, to destinationId: UUID) {
        guard sourceId != destinationId, profiles[destinationId] != nil else { return }
        if let sourceId, let source = profiles[sourceId] {
            profiles[sourceId]?.speechSeconds = max(source.speechSeconds - seconds, 0)
        }
        if let embedding, seconds >= Self.minUpdateSeconds {
            addEmbedding(embedding, seconds: seconds, to: destinationId)
        }
        profiles[destinationId]?.speechSeconds += seconds
        promoteIfReady(destinationId)
        save()
    }

    /// Creates a numbered speaker for a line the user says is someone new.
    func createSpeaker(embedding: [Float]?, seconds: Double, from sourceId: UUID?, at date: Date) -> UUID {
        let profile = SpeakerProfile(
            id: UUID(), number: nextNumber, name: nil, isMe: false, centroid: embedding ?? [],
            speechSeconds: 0, firstSeen: date, lastSeen: date, mergedInto: nil)
        nextNumber += 1
        profiles[profile.id] = profile
        reassign(embedding: nil, seconds: seconds, from: sourceId, to: profile.id)
        return profile.id
    }

    private func addEmbedding(_ embedding: [Float], seconds: Double, to id: UUID) {
        guard let profile = profiles[id] else { return }
        if profile.centroid.isEmpty {
            profiles[id]?.centroid = embedding
            return
        }
        let weight = Float(min(profile.speechSeconds, 300))
        profiles[id]?.centroid = normalized(
            zip(profile.centroid, embedding).map { $0 * weight + $1 * Float(seconds) })
    }

    func rename(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[id]?.name = trimmed.isEmpty ? nil : trimmed
        promoteIfReady(id)
        save()
    }

    func setMe(_ id: UUID, _ isMe: Bool) {
        if isMe {
            for key in profiles.keys { profiles[key]?.isMe = false }
        }
        profiles[id]?.isMe = isMe
        promoteIfReady(id)
        save()
    }

    func linkMember(_ id: UUID, to memberId: String?) {
        profiles[id]?.memberId = memberId
        save()
    }

    /// Folds `sourceId` into `destinationId`. The source stays as a redirect so
    /// transcript lines that point at it show the destination speaker.
    func merge(_ sourceId: UUID, into destinationId: UUID) {
        guard sourceId != destinationId,
            let source = profiles[sourceId], var destination = profiles[destinationId]
        else { return }

        let sourceWeight = Float(source.speechSeconds)
        let destinationWeight = Float(destination.speechSeconds)
        if destination.centroid.isEmpty {
            destination.centroid = source.centroid
        } else if !source.centroid.isEmpty {
            destination.centroid = normalized(
                zip(destination.centroid, source.centroid).map { $0 * destinationWeight + $1 * sourceWeight })
        }
        destination.speechSeconds += source.speechSeconds
        destination.firstSeen = min(destination.firstSeen, source.firstSeen)
        destination.lastSeen = max(destination.lastSeen, source.lastSeen)
        destination.name = destination.name ?? source.name
        destination.isMe = destination.isMe || source.isMe
        destination.memberId = destination.memberId ?? source.memberId
        profiles[destinationId] = destination

        // Anything already redirected to the source now goes to the destination.
        for (key, profile) in profiles where profile.mergedInto == sourceId {
            profiles[key]?.mergedInto = destinationId
        }
        profiles[sourceId]?.mergedInto = destinationId
        profiles[sourceId]?.centroid = []
        profiles[sourceId]?.isMe = false

        promoteIfReady(destinationId)
        save()
    }

    // MARK: - Persistence

    private struct Stored: Codable {
        var nextNumber: Int
        var profiles: [SpeakerProfile]
    }

    private static func loadStored() -> Stored? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(Stored.self, from: data)
    }

    private func save() {
        let stored = Stored(nextNumber: nextNumber, profiles: Array(profiles.values))
        do {
            try FileManager.default.createDirectory(
                at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(stored).write(to: Self.fileURL, options: .atomic)
        } catch {
            print("Failed to save speakers: \(error)")
        }
        onChange?(Array(profiles.values))
    }

    private func normalized(_ vector: [Float]) -> [Float] {
        let norm = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard norm > 0 else { return vector }
        return vector.map { $0 / norm }
    }
}
