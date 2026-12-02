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
    /// Set when the owner discarded this voice: music, a film, a stranger.
    /// The profile stays, so the voice keeps matching it instead of coming
    /// back as someone new, but it's shown nowhere and its lines have no speaker.
    var isDiscarded: Bool? = nil
    /// The contact this speaker was named after, whose picture they get.
    var contactId: String? = nil
    /// How much solo speech the voice signature was made from. Missing on
    /// speakers saved before this was counted.
    var voiceSeconds: Double? = nil

    /// Speakers saved before `voiceSeconds` count as heard well once they have this much speech.
    static let wellHeardSpeechSeconds: Double = 300
    static let wellHeardSeconds: Double = 60

    var heardSeconds: Double {
        voiceSeconds ?? (speechSeconds >= Self.wellHeardSpeechSeconds ? Self.wellHeardSeconds : 0)
    }

    /// Whether the voice signature comes from enough speech to be trusted
    /// to tell this speaker from someone who sounds alike.
    var isWellHeard: Bool { heardSeconds >= Self.wellHeardSeconds }

    var discarded: Bool { isDiscarded == true }

    var isProvisional: Bool { number == nil }

    /// Only the ID is hashed. Hashing the 256 numbers of the voice signature
    /// for every transcript line a speaker has made the app slow.
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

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

/// A voice the conversation pass heard, before anyone decides who it is.
struct HeardVoice: Sendable {
    /// Nil when the voice spoke too little to embed.
    let embedding: [Float]?
    /// Seconds where only this voice talks.
    let soloSeconds: Double
    let date: Date
}

/// How much a speaker says in the transcript, counted after a pass.
struct SpeechStats: Sendable {
    var seconds: Double
    var first: Date
    var last: Date
}

/// Owns the global speaker list. Live, Sortformer finds who spoke when inside
/// each utterance and every voice it finds is matched against the saved
/// profiles by cosine distance. The conversation pass (`SpeakerPass`) later
/// decides again with the whole conversation, and is the only place new
/// voices are added.
actor SpeakerRegistry {
    /// Below this cosine distance a voice is the same speaker. On real recordings
    /// the same person's clips were 0.3 to 0.45 apart and different people about
    /// 0.7. Erring low splits one person into two profiles, which a merge fixes;
    /// erring high mixes two people into one, which is much harder to undo.
    private static let matchThreshold: Float = 0.5
    /// A voice with a minute or more of solo speech has to be this close to
    /// a speaker whose own signature comes from as much. Averaged over that
    /// much audio, the same person measured under 0.3 from their saved voice
    /// 99% of the time, while a different person with a similar voice stayed
    /// above 0.32.
    private static let sureThreshold: Float = 0.3
    private static let sureSeconds = SpeakerProfile.wellHeardSeconds
    /// How long after it is first heard a briefly heard speaker still matches a long voice loosely.
    private static let roughLifetime: TimeInterval = 24 * 3600
    /// Below this distance (and with enough speech) the match also refines the centroid.
    private static let updateThreshold: Float = 0.3
    private static let minUpdateSeconds: Double = 2
    /// Sortformer voices with less speech than this in an utterance are
    /// usually a blip inside someone else's speech, so they are ignored.
    private static let minVoiceSeconds: Double = 0.4
    /// Voices with less solo speech can match an existing speaker but never create a new one.
    private static let minNewSpeakerSeconds: Double = 3
    /// The conversation pass embeds up to this many 10 s windows of a voice and averages them.
    private static let maxEmbeddingWindows = 6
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

    /// Without `embeddingModels` the registry can only edit speakers, not
    /// recognise them, which is all an offline test run needs.
    init(sortformer: OfflineSortformerDiarizer, embeddingModels: DiarizerModels?) {
        self.sortformer = sortformer
        let diarizer = DiarizerManager()
        if let embeddingModels { diarizer.initialize(models: embeddingModels) }
        self.diarizer = diarizer

        if let stored = Self.loadStored() {
            nextNumber = stored.nextNumber
            profiles = Dictionary(uniqueKeysWithValues: stored.profiles.map { ($0.id, $0) })
        }
        // Drop provisional voices nobody has heard in a while, e.g. strangers in a café.
        let cutoff = Date().addingTimeInterval(-Self.provisionalLifetime)
        profiles = profiles.filter { !($1.isProvisional && $1.mergedInto == nil && $1.lastSeen < cutoff && !$1.discarded) }
    }

    func setOnChange(_ handler: @escaping @Sendable ([SpeakerProfile]) -> Void) {
        onChange = handler
        handler(Array(profiles.values))
    }

    // MARK: - Identification

    /// `excludingOwner` keeps the owner out of the matches, for the other
    /// side of a call, where the owner can't be.
    func identify(_ samples: [Float], at date: Date, excludingOwner: Bool = false) -> [SpeakerSpan] {
        guard let timeline = try? sortformer.processComplete(samples) else { return [] }
        let voices = timeline.speakers.values
            .map { $0.finalizedSegments.map { (start: Double($0.startTime), end: Double($0.endTime), activity: $0.activity) } }
            .filter { segments in segments.reduce(0) { $0 + $1.end - $1.start } >= Self.minVoiceSeconds }

        var spans: [SpeakerSpan] = []
        for (index, segments) in voices.enumerated() {
            let others = voices.enumerated().filter { $0.offset != index }.flatMap(\.element)
            let seconds = segments.reduce(0) { $0 + $1.end - $1.start }
            let id = embedding(for: Self.soloAudio(segments, excluding: others, in: samples))
                .flatMap { match($0, seconds: seconds, at: date, excludingOwner: excludingOwner) }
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

    /// Returns the matching speaker, or nil for a voice nobody has been heard
    /// with yet. Live matching sees one utterance, too little to tell a new
    /// person from a stray voice, so the conversation pass adds new voices.
    private func match(_ embedding: [Float], seconds: Double, at date: Date, excludingOwner: Bool = false) -> UUID? {
        guard let (id, distance) = closest(to: embedding, excludingOwner: excludingOwner) else { return nil }
        if distance < Self.updateThreshold && seconds >= Self.minUpdateSeconds {
            addEmbedding(embedding, seconds: seconds, to: id)
        }
        profiles[id]?.speechSeconds += seconds
        profiles[id]?.lastSeen = date
        promoteIfReady(id)
        return id
    }

    /// The nearest speaker under the match threshold. Numbered and named
    /// speakers win over passing voices that are also close enough.
    ///
    ///
    /// `soloSeconds` is how much solo speech the embedding comes from, heard
    /// at `date`. With a minute or more it has to be closer. The exception is
    /// a speaker first heard briefly within a day of it, whose rough signature
    /// is usually this same voice from earlier in the conversation.
    private func closest(
        to embedding: [Float], excludingOwner: Bool = false, soloSeconds: Double = 0, at date: Date = .distantFuture
    ) -> (UUID, Float)? {
        func threshold(_ profile: SpeakerProfile) -> Float {
            guard soloSeconds >= Self.sureSeconds else { return Self.matchThreshold }
            let isRoughAndRecent = !profile.isWellHeard && abs(profile.firstSeen.timeIntervalSince(date)) < Self.roughLifetime
            return isRoughAndRecent ? Self.matchThreshold : Self.sureThreshold
        }
        let candidates = profiles.values
            .filter { $0.mergedInto == nil && !$0.centroid.isEmpty && !(excludingOwner && $0.isMe) }
            .map { (profile: $0, distance: SpeakerUtilities.cosineDistance(embedding, $0.centroid)) }
            .filter { $0.distance < threshold($0.profile) }
        let known = candidates.filter { !$0.profile.isProvisional && !$0.profile.discarded }
        return (known.isEmpty ? candidates : known)
            .min { $0.distance < $1.distance }
            .map { ($0.profile.id, $0.distance) }
    }

    // MARK: - Conversation passes

    /// Embedding for a long stretch of one voice, given as the pieces of
    /// audio it's made of, laid end to end: the mean of up to six 10 s
    /// windows spread across it.
    func embedding(forSpeech parts: [ArraySlice<Float>]) -> [Float]? {
        let total = parts.reduce(0) { $0 + $1.count }
        let window = Self.maxEmbeddingSamples
        guard total > window else { return embedding(for: Self.samples(0..<total, of: parts)) }
        let count = min(Self.maxEmbeddingWindows, total / window)
        let step = (total - window) / max(count - 1, 1)
        var sum: [Float]?
        for index in 0..<count {
            let start = index * step
            guard let vector = embedding(for: Self.samples(start..<start + window, of: parts)) else { continue }
            sum = sum.map { zip($0, vector).map(+) } ?? vector
        }
        return sum.map(normalized)
    }

    /// `range` of the samples in `parts` laid end to end.
    static func samples(_ range: Range<Int>, of parts: [ArraySlice<Float>]) -> [Float] {
        var out: [Float] = []
        out.reserveCapacity(range.count)
        var offset = 0
        for part in parts {
            guard offset < range.upperBound else { break }
            let lower = max(range.lowerBound, offset)
            let upper = min(range.upperBound, offset + part.count)
            if lower < upper { out += part[(part.startIndex + lower - offset)..<(part.startIndex + upper - offset)] }
            offset += part.count
        }
        return out
    }

    /// Who each voice the pass heard in one conversation is. Voices match the
    /// saved speakers as live matching does, except that a voice heard for a
    /// minute or more has to match closely; a voice that matches nobody and
    /// spoke alone for 3 s or more becomes a new passing voice. An unnamed
    /// speaker first heard briefly takes the voice's signature once the voice
    /// has a minute of speech, which is a better one. With `learn`,
    /// close matches also refine the speaker's voice signature, which the
    /// pass only does once per conversation so the same audio isn't counted
    /// twice.
    func resolve(_ voices: [HeardVoice], learn: Bool, excludingOwner: Bool = false) -> [UUID?] {
        let ids = voices.map { voice -> UUID? in
            guard let embedding = voice.embedding else { return nil }
            if let (id, distance) = closest(
                to: embedding, excludingOwner: excludingOwner, soloSeconds: voice.soloSeconds, at: voice.date),
                let profile = profiles[id]
            {
                if voice.soloSeconds >= Self.sureSeconds, !profile.isWellHeard, profile.name == nil, !profile.isMe,
                    !profile.discarded
                {
                    profiles[id]?.centroid = embedding
                    profiles[id]?.voiceSeconds = voice.soloSeconds
                } else if learn, distance < Self.updateThreshold, voice.soloSeconds >= Self.minUpdateSeconds {
                    addEmbedding(embedding, seconds: voice.soloSeconds, to: id)
                }
                return id
            }
            guard voice.soloSeconds >= Self.minNewSpeakerSeconds else { return nil }
            return addVoice(centroid: embedding, seconds: voice.soloSeconds, at: voice.date)
        }
        save()
        return ids
    }

    /// Decides who everyone is from every conversation at once, for Recheck.
    /// Voices with 3 s or more of solo speech are grouped into people by
    /// average-linkage clustering, so one person's voice from many
    /// conversations ends up together. Each group becomes the saved speaker
    /// its voice matches, or a new passing voice, and the group's voice
    /// replaces that speaker's signature. Shorter voices join the nearest
    /// group or speaker under the match threshold.
    ///
    /// `remote` are the voices heard on the other side of a call, by index.
    /// They can't be the owner, as in live matching: a remote voice in a
    /// group that turns out to be the owner is taken out of it and matched
    /// on its own against everyone else, and adds nothing to the owner's
    /// signature.
    func rebuild(_ voices: [HeardVoice], remote: Set<Int> = []) -> [UUID?] {
        var ids = [UUID?](repeating: nil, count: voices.count)
        let core = voices.indices.filter {
            voices[$0].embedding != nil && voices[$0].soloSeconds >= Self.minNewSpeakerSeconds
        }
        let groups = Self.cluster(
            core.map { voices[$0].embedding! }, seconds: core.map { voices[$0].soloSeconds }, threshold: Self.matchThreshold,
            sureThreshold: Self.sureThreshold, sureSeconds: Self.sureSeconds)

        // Match every group against the speakers as they were, before any changes.
        var sums: [UUID: [Float]] = [:]
        var heard: [UUID: Double] = [:]
        var newVoices: [(centroid: [Float], seconds: Double, date: Date, members: [Int])] = []
        var anchors: [(id: UUID?, members: [Int], sum: [Float], seconds: Double)] = []
        for group in groups {
            var members = group.map { core[$0] }
            func weighted(_ members: [Int]) -> [Float] {
                var sum = [Float](repeating: 0, count: voices[members[0]].embedding!.count)
                for index in members {
                    sum = zip(sum, voices[index].embedding!).map { $0 + $1 * Float(voices[index].soloSeconds) }
                }
                return sum
            }
            func seconds(_ members: [Int]) -> Double { members.reduce(0) { $0 + voices[$1].soloSeconds } }
            func last(_ members: [Int]) -> Date { members.map { voices[$0].date }.max() ?? Date() }
            var sum = weighted(members)
            var anchor = closest(to: normalized(sum), soloSeconds: seconds(members), at: last(members))?.0
            if let id = anchor, profiles[id]?.isMe == true, members.contains(where: remote.contains) {
                // The owner's group keeps only what the owner's microphone heard.
                members.removeAll(where: remote.contains)
                guard !members.isEmpty else { continue }
                sum = weighted(members)
                anchor = closest(to: normalized(sum), soloSeconds: seconds(members), at: last(members))?.0
            }
            anchors.append((anchor, members, sum, seconds(members)))
        }
        for anchor in anchors {
            if let id = anchor.id {
                sums[id] = sums[id].map { zip($0, anchor.sum).map(+) } ?? anchor.sum
                heard[id, default: 0] += anchor.seconds
                for index in anchor.members { ids[index] = id }
            } else {
                let first = anchor.members.map { voices[$0].date }.min() ?? Date()
                newVoices.append((normalized(anchor.sum), anchor.seconds, first, anchor.members))
            }
        }
        for (id, sum) in sums {
            profiles[id]?.centroid = normalized(sum)
            profiles[id]?.voiceSeconds = heard[id]
        }
        for voice in newVoices {
            let id = addVoice(centroid: voice.centroid, seconds: voice.seconds, at: voice.date)
            for index in voice.members { ids[index] = id }
        }

        for index in voices.indices where ids[index] == nil {
            guard let embedding = voices[index].embedding else { continue }
            // Voices taken out of the owner's group are here too, and can be long.
            let voice = voices[index]
            ids[index] =
                closest(to: embedding, excludingOwner: remote.contains(index), soloSeconds: voice.soloSeconds, at: voice.date)?.0
                ?? (voice.soloSeconds >= Self.minNewSpeakerSeconds
                    ? addVoice(centroid: embedding, seconds: voice.soloSeconds, at: voice.date) : nil)
        }
        save()
        return ids
    }

    /// Sets each speaker's speech total and first and last time heard from the
    /// transcript as it is now, keyed by speaker after following merges. With
    /// `prune`, after a Recheck, speakers nobody is labelled with any more are
    /// tidied away: passing voices are deleted, and unnamed numbered speakers
    /// are merged into the speaker their voice matches so old notes that
    /// mention them still name someone.
    /// Saves how much each voice said. `countedWith` is each voice's merge as
    /// the count saw it: a count made before a merge or its undo landed here
    /// credits lines to the wrong voice, so it is dropped, and the next pass
    /// counts again. Pruning only removes voices the count knew about.
    func recount(_ stats: [UUID: SpeechStats], prune: Bool, countedWith: [UUID: UUID?]? = nil) {
        if let countedWith {
            for (id, merged) in countedWith where profiles[id].map({ $0.mergedInto != merged }) ?? false { return }
        }
        for (id, stat) in stats where profiles[id] != nil {
            profiles[id]?.speechSeconds = stat.seconds
            profiles[id]?.firstSeen = stat.first
            profiles[id]?.lastSeen = stat.last
        }
        if prune {
            let redirected = Set(profiles.values.compactMap(\.mergedInto))
            let unused = profiles.values.filter { profile in
                profile.mergedInto == nil && stats[profile.id] == nil && profile.name == nil && !profile.isMe
                    && profile.memberId == nil && !redirected.contains(profile.id) && !profile.discarded
                    && (countedWith.map { known in known[profile.id] != nil } ?? true)
            }
            for profile in unused {
                if profile.isProvisional {
                    profiles.removeValue(forKey: profile.id)
                    continue
                }
                profiles[profile.id]?.speechSeconds = 0
                let target = profiles.values
                    .filter { stats[$0.id] != nil && $0.mergedInto == nil && !$0.centroid.isEmpty }
                    .map { ($0.id, SpeakerUtilities.cosineDistance(profile.centroid, $0.centroid)) }
                    .filter { $0.1 < Self.matchThreshold }
                    .min { $0.1 < $1.1 }
                if !profile.centroid.isEmpty, let (id, _) = target {
                    merge(profile.id, into: id)
                }
            }
        }
        for id in profiles.keys { promoteIfReady(id) }
        save()
    }

    private func addVoice(centroid: [Float], seconds: Double, at date: Date) -> UUID {
        let profile = SpeakerProfile(
            id: UUID(), number: nil, name: nil, isMe: false, centroid: centroid,
            speechSeconds: 0, firstSeen: date, lastSeen: date, mergedInto: nil, voiceSeconds: seconds)
        profiles[profile.id] = profile
        return profile.id
    }

    /// Average-linkage clustering by cosine distance: groups keep joining
    /// while the mean distance between their members is under `threshold`.
    /// Two groups that each have `sureSeconds` of speech or more only join
    /// under `sureThreshold`, so two people with similar voices who were both
    /// heard at length stay apart. Returns groups of indexes into `vectors`.
    static func cluster(
        _ vectors: [[Float]], seconds: [Double]? = nil, threshold: Float, sureThreshold: Float? = nil,
        sureSeconds: Double = .infinity
    ) -> [[Int]] {
        var groups = vectors.indices.map { [$0] }
        var heard = seconds ?? [Double](repeating: 0, count: vectors.count)
        func limit(_ a: Int, _ b: Int) -> Float {
            heard[a] >= sureSeconds && heard[b] >= sureSeconds ? (sureThreshold ?? threshold) : threshold
        }
        var distance = vectors.map { a in vectors.map { b in SpeakerUtilities.cosineDistance(a, b) } }
        var alive = Array(repeating: true, count: vectors.count)
        while true {
            var best: (a: Int, b: Int, distance: Float)?
            for a in groups.indices where alive[a] {
                for b in groups.indices
                where b > a && alive[b] && distance[a][b] < limit(a, b) && distance[a][b] < (best?.distance ?? .infinity) {
                    best = (a, b, distance[a][b])
                }
            }
            guard let (a, b, _) = best else { break }
            // Lance-Williams update for average linkage.
            let sizeA = Float(groups[a].count)
            let sizeB = Float(groups[b].count)
            for c in groups.indices where alive[c] && c != a && c != b {
                let merged = (distance[a][c] * sizeA + distance[b][c] * sizeB) / (sizeA + sizeB)
                distance[a][c] = merged
                distance[c][a] = merged
            }
            groups[a] += groups[b]
            heard[a] += heard[b]
            alive[b] = false
        }
        return groups.indices.filter { alive[$0] }.map { groups[$0] }
    }

    private func promoteIfReady(_ id: UUID) {
        guard let profile = profiles[id], profile.isProvisional, !profile.discarded,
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
        profiles[id]?.voiceSeconds = profile.heardSeconds + seconds
        if profile.centroid.isEmpty {
            profiles[id]?.centroid = embedding
            return
        }
        let weight = Float(min(profile.speechSeconds, 300))
        profiles[id]?.centroid = normalized(
            zip(profile.centroid, embedding).map { $0 * weight + $1 * Float(seconds) })
    }

    /// The speaker marked as the owner, made now if there isn't one, for the
    /// microphone side of calls. A new owner has no voice yet, so the owner
    /// can merge the speaker they already were into it, or mark that one
    /// as them instead.
    func ensureOwner(at date: Date) -> UUID {
        if let owner = profiles.values.first(where: { $0.isMe && $0.mergedInto == nil }) {
            return owner.id
        }
        let profile = SpeakerProfile(
            id: UUID(), number: nextNumber, name: nil, isMe: true, centroid: [],
            speechSeconds: 0, firstSeen: date, lastSeen: date, mergedInto: nil)
        nextNumber += 1
        profiles[profile.id] = profile
        save()
        return profile.id
    }

    /// A name typed by hand drops the contact the old name came from.
    func rename(_ id: UUID, to name: String, contactId: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[id]?.name = trimmed.isEmpty ? nil : trimmed
        profiles[id]?.contactId = trimmed.isEmpty ? nil : contactId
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

    /// Hides a voice that isn't someone worth knowing, or brings it back.
    func setDiscarded(_ id: UUID, _ discarded: Bool) {
        profiles[id]?.isDiscarded = discarded ? true : nil
        if discarded { profiles[id]?.isMe = false }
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
        guard Self.merge(sourceId, into: destinationId, in: &profiles) else { return }
        promoteIfReady(destinationId)
        save()
    }

    /// The merge itself, on any set of profiles. False when there was nothing to merge.
    @discardableResult
    static func merge(_ sourceId: UUID, into destinationId: UUID, in profiles: inout [UUID: SpeakerProfile]) -> Bool {
        guard sourceId != destinationId,
            let source = profiles[sourceId], var destination = profiles[destinationId]
        else { return false }

        let sourceWeight = Float(source.speechSeconds)
        let destinationWeight = Float(destination.speechSeconds)
        if destination.centroid.isEmpty {
            destination.centroid = source.centroid
        } else if !source.centroid.isEmpty {
            destination.centroid = normalized(
                zip(destination.centroid, source.centroid).map { $0 * destinationWeight + $1 * sourceWeight })
        }
        if !source.centroid.isEmpty { destination.voiceSeconds = destination.heardSeconds + source.heardSeconds }
        destination.speechSeconds += source.speechSeconds
        destination.firstSeen = min(destination.firstSeen, source.firstSeen)
        destination.lastSeen = max(destination.lastSeen, source.lastSeen)
        // The contact goes with the name it was picked for.
        if destination.name == nil { destination.contactId = source.contactId }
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
        return true
    }

    // MARK: - Undo

    /// Something the owner does to a speaker by hand.
    enum Edit: Sendable {
        case rename(UUID, to: String, contactId: String?)
        case merge(UUID, into: UUID)
        case setDiscarded(UUID, Bool)
        case setMe(UUID, Bool)
    }

    /// The speakers an edit changed, as they were and as they are now.
    struct Change: Sendable, Equatable {
        var before: [SpeakerProfile] = []
        var after: [SpeakerProfile] = []
        /// Speakers the edit made, which undo takes away again.
        var created: [UUID] = []

        var isEmpty: Bool { before.isEmpty && after.isEmpty && created.isEmpty }
    }

    /// Makes an edit and says what it changed, so it can be undone.
    func perform(_ edit: Edit) -> Change {
        let before = profiles
        switch edit {
        case .rename(let id, let name, let contactId): rename(id, to: name, contactId: contactId)
        case .merge(let source, let destination): merge(source, into: destination)
        case .setDiscarded(let id, let discarded): setDiscarded(id, discarded)
        case .setMe(let id, let isMe): setMe(id, isMe)
        }
        return Self.change(from: before, to: profiles)
    }

    /// Takes a change back, or with `redo` makes it again. Only what the
    /// change itself altered is put back: an account linked since, or speech
    /// heard since by a speaker whose talk time the change didn't touch,
    /// stays as it is now.
    func apply(_ change: Change, redo: Bool = false) {
        Self.apply(change, redo: redo, in: &profiles)
        save()
    }

    static func apply(_ change: Change, redo: Bool, in profiles: inout [UUID: SpeakerProfile]) {
        let from = Dictionary(uniqueKeysWithValues: (redo ? change.before : change.after).map { ($0.id, $0) })
        let to = Dictionary(uniqueKeysWithValues: (redo ? change.after : change.before).map { ($0.id, $0) })
        for id in Set(from.keys).union(to.keys) {
            guard let target = to[id] else {
                // The speaker didn't exist on the side being returned to.
                profiles[id] = nil
                continue
            }
            guard let origin = from[id], let current = profiles[id] else {
                profiles[id] = target
                continue
            }
            profiles[id] = merging(current, fieldsChangedFrom: origin, to: target) ?? target
        }
    }

    /// `current` with only the fields that differ between `origin` and
    /// `target` set to `target`'s values.
    private static func merging(_ current: SpeakerProfile, fieldsChangedFrom origin: SpeakerProfile, to target: SpeakerProfile)
        -> SpeakerProfile?
    {
        func fields(_ profile: SpeakerProfile) -> [String: Any]? {
            (try? JSONEncoder().encode(profile)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        guard let old = fields(origin), let new = fields(target), var now = fields(current) else { return nil }
        for key in Set(old.keys).union(new.keys) {
            let before = old[key] as? NSObject
            let after = new[key] as? NSObject
            guard before != after else { continue }
            now[key] = new[key]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: now) else { return nil }
        return try? JSONDecoder().decode(SpeakerProfile.self, from: data)
    }

    static func change(from before: [UUID: SpeakerProfile], to after: [UUID: SpeakerProfile]) -> Change {
        var change = Change()
        for (id, profile) in after {
            guard let old = before[id] else {
                change.created.append(id)
                change.after.append(profile)
                continue
            }
            if old != profile {
                change.before.append(old)
                change.after.append(profile)
            }
        }
        // Deleted by the edit: undo brings them back.
        for (id, old) in before where after[id] == nil { change.before.append(old) }
        return change
    }

    // MARK: - Persistence

    private struct Stored: Codable {
        var nextNumber: Int
        var profiles: [SpeakerProfile]
    }

    /// The saved speakers, read straight from disk.
    static func savedProfiles() -> [SpeakerProfile] {
        loadStored()?.profiles ?? []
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

    private func normalized(_ vector: [Float]) -> [Float] { Self.normalized(vector) }

    static func normalized(_ vector: [Float]) -> [Float] {
        let norm = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard norm > 0 else { return vector }
        return vector.map { $0 / norm }
    }
}
