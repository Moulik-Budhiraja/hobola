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
}

/// Owns the diarizer and the global speaker list. Each utterance is diarized on
/// its own, then every local voice is matched against the saved profiles by
/// cosine distance between voice embeddings.
actor SpeakerRegistry {
    /// Below this cosine distance a voice is the same speaker. On real recordings
    /// the same person's clips were 0.3 to 0.45 apart and different people about
    /// 0.7. Erring low splits one person into two profiles, which a merge fixes;
    /// erring high mixes two people into one, which is much harder to undo.
    private static let matchThreshold: Float = 0.5
    /// Below this distance (and with enough speech) the match also refines the centroid.
    private static let updateThreshold: Float = 0.3
    private static let minUpdateSeconds: Double = 2
    /// Voices inside one utterance closer than this are the same person.
    private static let sameVoiceThreshold: Float = 0.5
    /// Shorter voices can match an existing speaker but never create a new one.
    private static let minNewSpeakerSeconds: Double = 3
    /// The embedding model takes at most a 10 s window.
    private static let maxEmbeddingSamples = 10 * VadManager.sampleRate
    /// A provisional speaker gets a number after this much total speech.
    private static let promotionSeconds: Double = 30
    /// Provisional speakers not heard for this long are deleted.
    private static let provisionalLifetime: TimeInterval = 14 * 24 * 3600

    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("speakers.json")

    private let diarizer: DiarizerManager
    private var profiles: [UUID: SpeakerProfile] = [:]
    private var nextNumber = 1

    /// Called with the full profile list after every change.
    private var onChange: (@Sendable ([SpeakerProfile]) -> Void)?

    init(models: DiarizerModels) {
        // Segments down to 0.5 s so quick replies get their own speaker.
        let diarizer = DiarizerManager(config: DiarizerConfig(minSpeechDuration: 0.5))
        diarizer.initialize(models: models)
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
        diarizer.speakerManager.reset()
        guard let result = try? diarizer.performCompleteDiarization(samples) else { return [] }

        // The diarizer gives every voice in each 10 s chunk its own embedding, then
        // clusters them with a loose threshold that merges different people talking
        // back and forth. Skip that clustering: segments that share an embedding are
        // one voice in one chunk.
        var grouped: [[Float]: [TimedSpeakerSegment]] = [:]
        for segment in result.segments where segment.embedding.count == SpeakerManager.embeddingSize {
            grouped[segment.embedding, default: []].append(segment)
        }
        var voices = grouped.map { chunkEmbedding, segments in
            Voice(segments: segments, embedding: voiceEmbedding(segments, in: samples) ?? normalized(chunkEmbedding))
        }
        combineSameVoices(&voices, in: samples)

        var spans: [SpeakerSpan] = []
        for voice in voices {
            let id = match(voice.embedding, seconds: voice.seconds, at: date)
            spans += voice.segments.map {
                SpeakerSpan(
                    speakerId: id, start: TimeInterval($0.startTimeSeconds), end: TimeInterval($0.endTimeSeconds))
            }
        }
        save()
        return spans.sorted { $0.start < $1.start }
    }

    private struct Voice {
        var segments: [TimedSpeakerSegment]
        var embedding: [Float]

        var seconds: Double { segments.reduce(0) { $0 + Double($1.durationSeconds) } }
    }

    /// The same person shows up as separate voices on each side of a 10 s chunk
    /// boundary. Repeatedly joins the two closest voices while they are close
    /// enough, re-embedding the joined audio each time.
    private func combineSameVoices(_ voices: inout [Voice], in samples: [Float]) {
        while voices.count > 1 {
            var closest: (i: Int, j: Int, distance: Float)?
            for i in voices.indices {
                for j in voices.indices where j > i {
                    let distance = SpeakerUtilities.cosineDistance(voices[i].embedding, voices[j].embedding)
                    if distance < (closest?.distance ?? .infinity) { closest = (i, j, distance) }
                }
            }
            guard let (i, j, distance) = closest, distance < Self.sameVoiceThreshold else { return }
            let segments = voices[i].segments + voices[j].segments
            let embedding = voiceEmbedding(segments, in: samples) ?? voices[i].embedding
            voices[i] = Voice(segments: segments, embedding: embedding)
            voices.remove(at: j)
        }
    }

    /// The chunk embeddings come from masking a 10 s window that other people also
    /// talk in, which makes them noisy. Re-embedding just this voice's audio (up to
    /// 10 s, longest segments first) gives a much cleaner signature.
    private func voiceEmbedding(_ segments: [TimedSpeakerSegment], in samples: [Float]) -> [Float]? {
        let sampleRate = Float(VadManager.sampleRate)
        var clip: [Float] = []
        for segment in segments.sorted(by: { $0.durationSeconds > $1.durationSeconds }) {
            let lower = max(Int(segment.startTimeSeconds * sampleRate), 0)
            let upper = min(Int(segment.endTimeSeconds * sampleRate), samples.count)
            guard lower < upper else { continue }
            clip += samples[lower..<upper].prefix(Self.maxEmbeddingSamples - clip.count)
            if clip.count >= Self.maxEmbeddingSamples { break }
        }
        guard clip.count >= VadManager.sampleRate / 2,
            let embedding = try? diarizer.extractSpeakerEmbedding(from: clip)
        else { return nil }
        return normalized(embedding)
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
