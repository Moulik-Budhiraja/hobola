import Foundation

/// The speaker list and the next free number, as a value: what an edit by
/// hand changes. `SpeakerRegistry` runs its edits through one of these, so
/// they can be tested, and undone, without the models the registry needs.
struct SpeakerBook {
    /// A provisional speaker gets a number after this much total speech.
    static let promotionSeconds: Double = 30
    /// A voice needs this much speech to change a speaker's signature.
    static let minUpdateSeconds: Double = 2

    var profiles: [UUID: SpeakerProfile]
    var nextNumber: Int

    mutating func promoteIfReady(_ id: UUID) {
        guard let profile = profiles[id], profile.isProvisional, !profile.discarded,
            profile.speechSeconds >= Self.promotionSeconds || profile.name != nil || profile.isMe
        else { return }
        profiles[id]?.number = nextNumber
        nextNumber += 1
    }

    mutating func addEmbedding(_ embedding: [Float], seconds: Double, to id: UUID) {
        guard let profile = profiles[id] else { return }
        profiles[id]?.voiceSeconds = profile.heardSeconds + seconds
        if profile.centroid.isEmpty {
            profiles[id]?.centroid = embedding
            return
        }
        let weight = Float(min(profile.speechSeconds, 300))
        profiles[id]?.centroid = Self.normalized(
            zip(profile.centroid, embedding).map { $0 * weight + $1 * Float(seconds) })
    }

    static func normalized(_ vector: [Float]) -> [Float] {
        let norm = sqrt(vector.reduce(0) { $0 + $1 * $1 })
        guard norm > 0 else { return vector }
        return vector.map { $0 / norm }
    }

    // MARK: - Edits by hand

    // Each returns what it changed, for undoing, or nil if it changed nothing.

    /// A name typed by hand drops the contact the old name came from.
    mutating func rename(_ id: UUID, to name: String, contactId: String? = nil) -> SpeakerChange? {
        recording {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            $0.profiles[id]?.name = trimmed.isEmpty ? nil : trimmed
            $0.profiles[id]?.contactId = trimmed.isEmpty ? nil : contactId
            $0.promoteIfReady(id)
        }
    }

    mutating func setMe(_ id: UUID, _ isMe: Bool) -> SpeakerChange? {
        recording {
            if isMe {
                for key in $0.profiles.keys { $0.profiles[key]?.isMe = false }
            }
            $0.profiles[id]?.isMe = isMe
            $0.promoteIfReady(id)
        }
    }

    /// Hides a voice that isn't someone worth knowing, or brings it back.
    mutating func setDiscarded(_ id: UUID, _ discarded: Bool) -> SpeakerChange? {
        recording {
            $0.profiles[id]?.isDiscarded = discarded ? true : nil
            if discarded { $0.profiles[id]?.isMe = false }
            $0.promoteIfReady(id)
        }
    }

    /// Folds `sourceId` into `destinationId`. The source stays as a redirect so
    /// transcript lines that point at it show the destination speaker.
    mutating func merge(_ sourceId: UUID, into destinationId: UUID) -> SpeakerChange? {
        guard sourceId != destinationId,
            let source = profiles[sourceId], var destination = profiles[destinationId]
        else { return nil }
        return recording {
            let sourceWeight = Float(source.speechSeconds)
            let destinationWeight = Float(destination.speechSeconds)
            if destination.centroid.isEmpty {
                destination.centroid = source.centroid
            } else if !source.centroid.isEmpty {
                destination.centroid = Self.normalized(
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
            $0.profiles[destinationId] = destination

            // Anything already redirected to the source now goes to the destination.
            for (key, profile) in $0.profiles where profile.mergedInto == sourceId {
                $0.profiles[key]?.mergedInto = destinationId
            }
            $0.profiles[sourceId]?.mergedInto = destinationId
            $0.profiles[sourceId]?.centroid = []
            $0.profiles[sourceId]?.isMe = false

            $0.promoteIfReady(destinationId)
        }
    }

    /// Moves a line's speech from one speaker to another after the user
    /// reassigns it. The user has confirmed the voice, so the embedding updates
    /// the target's centroid whatever its distance.
    mutating func reassign(embedding: [Float]?, seconds: Double, from sourceId: UUID?, to destinationId: UUID) -> SpeakerChange? {
        guard sourceId != destinationId, profiles[destinationId] != nil else { return nil }
        return recording {
            if let sourceId, let source = $0.profiles[sourceId] {
                $0.profiles[sourceId]?.speechSeconds = max(source.speechSeconds - seconds, 0)
            }
            if let embedding, seconds >= Self.minUpdateSeconds {
                $0.addEmbedding(embedding, seconds: seconds, to: destinationId)
            }
            $0.profiles[destinationId]?.speechSeconds += seconds
            $0.promoteIfReady(destinationId)
        }
    }

    /// Creates a numbered speaker for a line the user says is someone new.
    mutating func createSpeaker(
        embedding: [Float]?, seconds: Double, from sourceId: UUID?, at date: Date
    ) -> (id: UUID, change: SpeakerChange?) {
        let id = UUID()
        let change = recording {
            $0.profiles[id] = SpeakerProfile(
                id: id, number: $0.nextNumber, name: nil, isMe: false, centroid: embedding ?? [],
                speechSeconds: 0, firstSeen: date, lastSeen: date, mergedInto: nil)
            $0.nextNumber += 1
            _ = $0.reassign(embedding: nil, seconds: seconds, from: sourceId, to: id)
        }
        return (id, change)
    }

    // MARK: - Undo

    /// Makes an edit and notes every speaker it changed, as they were and as
    /// they are after.
    private mutating func recording(_ edit: (inout SpeakerBook) -> Void) -> SpeakerChange? {
        let old = self
        edit(&self)
        var change = SpeakerChange(numberBefore: old.nextNumber, numberAfter: nextNumber)
        for (id, profile) in profiles where old.profiles[id] != profile {
            change.after[id] = profile
            change.before[id] = old.profiles[id]
        }
        return change.after.isEmpty && change.numberBefore == change.numberAfter ? nil : change
    }

    /// Takes an edit back. Only what the edit changed goes back to how it
    /// was: undoing a rename long after leaves alone what the voice has
    /// learned since. A speaker the edit made is removed, unless it's in
    /// `keeping` because lines have been given to it since.
    mutating func undo(_ change: SpeakerChange, keeping: Set<UUID> = []) {
        for (id, after) in change.after {
            if let before = change.before[id] {
                put(before, back: SpeakerFields.changed(from: before, to: after))
            } else if !keeping.contains(id) {
                profiles[id] = nil
            }
        }
        // The numbers it handed out are free again if nobody has taken one since.
        if nextNumber == change.numberAfter { nextNumber = change.numberBefore }
    }

    /// Makes an undone edit again, by putting back what it had changed
    /// rather than working it out again from speakers that may have moved on.
    mutating func redo(_ change: SpeakerChange) {
        for (id, after) in change.after {
            put(after, back: change.before[id].map { SpeakerFields.changed(from: $0, to: after) } ?? .all)
        }
        nextNumber = max(nextNumber, change.numberAfter)
    }

    private mutating func put(_ saved: SpeakerProfile, back fields: SpeakerFields) {
        guard var profile = profiles[saved.id] else {
            // Deleted since, such as a passing voice tidied away.
            profiles[saved.id] = saved
            return
        }
        profile.restore(fields, from: saved)
        // A number someone else was given meanwhile stays theirs.
        if fields.contains(.number), let number = profile.number,
            profiles.values.contains(where: { $0.id != profile.id && $0.number == number })
        {
            profile.number = nextNumber
            nextNumber += 1
        }
        profiles[saved.id] = profile
    }
}

/// What an edit by hand changed, kept so it can be undone and redone.
struct SpeakerChange: Sendable {
    /// The speakers it changed, as they were. One it made isn't here.
    var before: [UUID: SpeakerProfile] = [:]
    /// The same speakers after it.
    var after: [UUID: SpeakerProfile] = [:]
    /// The next free speaker number before and after.
    var numberBefore: Int
    var numberAfter: Int

    /// Speakers the edit made.
    var created: [UUID] { after.keys.filter { before[$0] == nil } }
}

/// The parts of a speaker an edit can change, so undoing puts back only those.
struct SpeakerFields: OptionSet, Sendable {
    let rawValue: Int

    /// The name and the contact it came from.
    static let name = SpeakerFields(rawValue: 1 << 0)
    static let me = SpeakerFields(rawValue: 1 << 1)
    static let discarded = SpeakerFields(rawValue: 1 << 2)
    static let number = SpeakerFields(rawValue: 1 << 3)
    /// The voice signature and how much speech it comes from.
    static let voice = SpeakerFields(rawValue: 1 << 4)
    /// Who it's merged into, and its notes server account.
    static let links = SpeakerFields(rawValue: 1 << 5)
    /// How much it has said, and when. Recounted from the transcript after every pass.
    static let stats = SpeakerFields(rawValue: 1 << 6)

    static let all: SpeakerFields = [.name, .me, .discarded, .number, .voice, .links, .stats]

    static func changed(from old: SpeakerProfile, to new: SpeakerProfile) -> SpeakerFields {
        var fields: SpeakerFields = []
        if old.name != new.name || old.contactId != new.contactId { fields.insert(.name) }
        if old.isMe != new.isMe { fields.insert(.me) }
        if old.isDiscarded != new.isDiscarded { fields.insert(.discarded) }
        if old.number != new.number { fields.insert(.number) }
        if old.centroid != new.centroid || old.voiceSeconds != new.voiceSeconds { fields.insert(.voice) }
        if old.mergedInto != new.mergedInto || old.memberId != new.memberId { fields.insert(.links) }
        if old.speechSeconds != new.speechSeconds || old.firstSeen != new.firstSeen || old.lastSeen != new.lastSeen {
            fields.insert(.stats)
        }
        return fields
    }
}

extension SpeakerProfile {
    mutating func restore(_ fields: SpeakerFields, from saved: SpeakerProfile) {
        if fields.contains(.name) {
            name = saved.name
            contactId = saved.contactId
        }
        if fields.contains(.me) { isMe = saved.isMe }
        if fields.contains(.discarded) { isDiscarded = saved.isDiscarded }
        if fields.contains(.number) { number = saved.number }
        if fields.contains(.voice) {
            centroid = saved.centroid
            voiceSeconds = saved.voiceSeconds
        }
        if fields.contains(.links) {
            mergedInto = saved.mergedInto
            memberId = saved.memberId
        }
        if fields.contains(.stats) {
            speechSeconds = saved.speechSeconds
            firstSeen = saved.firstSeen
            lastSeen = saved.lastSeen
        }
    }
}

/// Whose lines were whose before a merge. Lines keep pointing at the speaker
/// that was merged away and follow the redirect, so undoing the merge brings
/// most of them back by itself. But a speaker pass that runs in between gives
/// lines in the conversations it covers straight to the destination, and
/// these labels are what puts those back.
struct LineLabels: Sendable {
    struct Span: Sendable, Equatable {
        let start: TimeInterval
        let end: TimeInterval
        let speakerId: UUID
    }

    /// The stretches each of these speakers said, by segment.
    private(set) var spans: [UUID: [Span]] = [:]

    init(of speakers: Set<UUID>, in segments: [TranscriptSegment]) {
        for segment in segments {
            let said = (segment.turns ?? []).compactMap { turn in
                turn.speakerId.flatMap { speakers.contains($0) ? Span(start: turn.start, end: turn.end, speakerId: $0) : nil }
            }
            if !said.isEmpty { spans[segment.id] = said }
        }
    }

    /// The turns to save so the lines these labels cover belong to who they
    /// did, where they now belong to `destination`. `resolve` follows merges
    /// as they are now, before the merge is undone. A pass may have cut a
    /// segment into different turns since, so each turn goes back to whoever
    /// said most of it. Lines given a speaker by hand are left alone.
    func restoring(
        in segments: [TranscriptSegment], from destination: UUID, resolve: (UUID?) -> UUID?
    ) -> [UUID: [SpeakerTurn]] {
        var updates: [UUID: [SpeakerTurn]] = [:]
        for segment in segments {
            guard let said = spans[segment.id], var turns = segment.turns else { continue }
            var changed = false
            for (index, turn) in turns.enumerated() {
                guard turn.isManual != true, resolve(turn.speakerId) == destination,
                    !said.contains(where: { $0.speakerId == turn.speakerId })
                else { continue }
                let length = turn.end - turn.start
                func overlap(_ span: Span) -> TimeInterval { min(span.end, turn.end) - max(span.start, turn.start) }
                guard let span = said.max(by: { overlap($0) < overlap($1) }), overlap(span) > 0, overlap(span) >= length / 2
                else { continue }
                turns[index] = SpeakerTurn(
                    speakerId: span.speakerId, start: turn.start, end: turn.end, text: turn.text, isManual: turn.isManual)
                changed = true
            }
            if changed { updates[segment.id] = turns }
        }
        return updates
    }
}

/// Undo and redo for edits to speakers, behind the main window's Edit menu.
/// Edits reach the registry one at a time, in the order they were made.
@MainActor
final class SpeakerHistory {
    let manager: UndoManager = {
        let manager = UndoManager()
        // A merge keeps the labels of every line the speaker had, so the
        // history has an end. Typing in the window's text fields counts
        // towards it while a field is being edited.
        manager.levelsOfUndo = 100
        return manager
    }()

    private var last: Task<Void, Never>?

    /// Runs an edit after the ones before it have finished.
    func perform(_ work: @escaping @MainActor () async -> Void) {
        let previous = last
        last = Task {
            await previous?.value
            await work()
        }
    }

    /// Waits for every edit made so far.
    func settle() async {
        await last?.value
    }

    /// Adds an edit that has just been made to the Edit menu, as "Undo
    /// `name`". Undoing it runs `undo` and offers "Redo `name`", and so on.
    func record(_ name: String, undo: @escaping @MainActor () -> Void, redo: @escaping @MainActor () -> Void) {
        register(name, undoes: true, undo: undo, redo: redo)
    }

    private func register(
        _ name: String, undoes: Bool, undo: @escaping @MainActor () -> Void, redo: @escaping @MainActor () -> Void
    ) {
        manager.registerUndo(withTarget: self) { history in
            MainActor.assumeIsolated {
                (undoes ? undo : redo)()
                // Registered while undoing, this is the redo, and the other way round.
                history.register(name, undoes: !undoes, undo: undo, redo: redo)
            }
        }
        manager.setActionName(name)
    }
}
