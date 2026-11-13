import Foundation

// Edits to speakers that Edit › Undo takes back. A change to one speaker's
// details is undone by putting those details back. A merge and an assigned
// line also touch the transcript, so they put its labels back too.

extension AppModel {
    /// An edit to speakers' details, such as a rename, that can be undone.
    func editSpeaker(_ name: String, _ edit: @escaping @Sendable (inout SpeakerBook) -> SpeakerChange?) {
        speakerHistory.perform { [self] in
            guard let change = await editSpeakers(edit) ?? nil else { return }
            speakerHistory.record(
                name,
                undo: { [self] in speakerHistory.perform { _ = await self.editSpeakers { $0.undo(change) } } },
                redo: { [self] in speakerHistory.perform { _ = await self.editSpeakers { $0.redo(change) } } })
        }
    }

    // MARK: - Merging

    func merge(_ sourceId: UUID, into destinationId: UUID) {
        speakerHistory.perform { [self] in
            // The speaker and everyone already merged into them.
            let family = Set(speakers.keys.filter { mergeTarget($0) == sourceId })
            let labels = LineLabels(of: family, in: segments)
            guard let change = await editSpeakers({ $0.merge(sourceId, into: destinationId) }) ?? nil else { return }
            let mergedAt = Date()
            speakerHistory.record(
                "Merge Speakers",
                undo: { [self] in
                    speakerHistory.perform {
                        await self.unmerge(change, destinationId: destinationId, labels: labels, mergedAt: mergedAt)
                    }
                },
                redo: { [self] in
                    speakerHistory.perform {
                        _ = await self.editSpeakers { $0.redo(change) }
                        await self.recountSpeech()
                    }
                })
        }
    }

    /// Splits a merged speaker back out: both profiles as they were, and
    /// every line with whoever it belonged to.
    private func unmerge(_ change: SpeakerChange, destinationId: UUID, labels: LineLabels, mergedAt: Date) async {
        // Worked out while the merge still stands. Lines that still point
        // at the merged speaker come back with their profile. Lines a pass
        // has given straight to the destination since are put back here.
        let destination = mergeTarget(destinationId)
        let relabelled = labels.restoring(in: segments, from: destination) { id in id.map { self.mergeTarget($0) } }
        _ = await editSpeakers { $0.undo(change) }
        await setTurns(relabelled)
        await recountSpeech()
        // Speech heard since the merge was matched against the two as one
        // voice, so those conversations are labelled again with them apart.
        if segments.contains(where: { $0.end > mergedAt }) {
            Task { await relabelSpeakers(from: mergedAt, to: Date()) }
        }
    }

    /// The speaker an ID stands for now, following merges. Unlike
    /// `speaker(for:)`, a discarded voice is still itself.
    private func mergeTarget(_ id: UUID) -> UUID {
        var id = id
        // Merges never loop, but a damaged file shouldn't hang the app.
        for _ in 0..<speakers.count {
            guard let next = speakers[id]?.mergedInto else { break }
            id = next
        }
        return id
    }

    /// Counts again how much each speaker says, after lines changed hands.
    private func recountSpeech() async {
        await applySpeakers(SpeakerPass.Update())
    }

    // MARK: - Assigning a line

    /// Makes a line just given to a speaker by hand undoable. `change` is
    /// what it did to the speakers, such as teaching one the line's voice.
    func recordAssignment(segmentId: UUID, turnIndex: Int, from old: SpeakerTurn, to new: SpeakerTurn, change: SpeakerChange?) {
        guard old.speakerId != new.speakerId || old.isManual != new.isManual else { return }
        speakerHistory.record(
            "Assign Line",
            undo: { [self] in
                speakerHistory.perform {
                    await self.setSpeaker(of: segmentId, turnIndex, from: new, to: old)
                    if let change {
                        // A speaker made for this line stays if other lines have been given to them since.
                        let used = change.created.filter { id in
                            self.segments.contains { $0.turns?.contains { $0.speakerId == id } ?? false }
                        }
                        _ = await self.editSpeakers { $0.undo(change, keeping: Set(used)) }
                    }
                    await self.recountSpeech()
                }
            },
            redo: { [self] in
                speakerHistory.perform {
                    if let change { _ = await self.editSpeakers { $0.redo(change) } }
                    await self.setSpeaker(of: segmentId, turnIndex, from: old, to: new)
                    await self.recountSpeech()
                }
            })
    }

    /// Moves one line between two speakers, if it's still with the first.
    private func setSpeaker(of segmentId: UUID, _ turnIndex: Int, from: SpeakerTurn, to: SpeakerTurn) async {
        guard let segment = segments.first(where: { $0.id == segmentId }) else { return }
        guard let turns = LineLabels.moving(segment.turns, at: turnIndex, from: from, to: to) else { return }
        await setTurns([segmentId: turns])
    }
}

extension LineLabels {
    /// A segment's turns with the one at `index` handed from one speaker to
    /// another. The line keeps its words and times as they are now, which a
    /// language pass may have rewritten. Nil when it isn't with `from` any more.
    static func moving(_ turns: [SpeakerTurn]?, at index: Int, from: SpeakerTurn, to: SpeakerTurn) -> [SpeakerTurn]? {
        guard var turns, turns.indices.contains(index), turns[index].speakerId == from.speakerId else { return nil }
        let turn = turns[index]
        turns[index] = SpeakerTurn(speakerId: to.speakerId, start: turn.start, end: turn.end, text: turn.text, isManual: to.isManual)
        return turns
    }
}
