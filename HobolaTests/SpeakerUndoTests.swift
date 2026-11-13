import XCTest

@testable import Hobola

final class SpeakerBookTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func profile(
        _ number: Int?, name: String? = nil, isMe: Bool = false, centroid: [Float] = [1, 0], seconds: Double = 100,
        mergedInto: UUID? = nil, memberId: String? = nil, contactId: String? = nil
    ) -> SpeakerProfile {
        SpeakerProfile(
            id: UUID(), number: number, name: name, isMe: isMe, centroid: centroid, speechSeconds: seconds,
            firstSeen: t0, lastSeen: t0.addingTimeInterval(seconds), mergedInto: mergedInto, memberId: memberId,
            contactId: contactId, voiceSeconds: 80)
    }

    private func book(_ profiles: [SpeakerProfile], nextNumber: Int = 10) -> SpeakerBook {
        SpeakerBook(profiles: Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) }), nextNumber: nextNumber)
    }

    // MARK: Merge

    func testUndoingAMergeRestoresBothSpeakers() throws {
        let sam = profile(3, name: "Sam", centroid: [0, 1], seconds: 400, memberId: "m-sam", contactId: "c-sam")
        let stranger = profile(5, centroid: [1, 0], seconds: 100)
        // Someone merged into Sam earlier follows Sam.
        let earlier = profile(2, centroid: [], mergedInto: sam.id)
        let other = profile(4, name: "Priya")
        var speakers = book([sam, stranger, earlier, other])
        let original = speakers.profiles

        let change = try XCTUnwrap(speakers.merge(sam.id, into: stranger.id))
        let merged = try XCTUnwrap(speakers.profiles[stranger.id])
        XCTAssertEqual(merged.name, "Sam")
        XCTAssertEqual(merged.contactId, "c-sam")
        XCTAssertEqual(merged.memberId, "m-sam")
        XCTAssertEqual(merged.speechSeconds, 500)
        XCTAssertNotEqual(merged.centroid, stranger.centroid)
        XCTAssertEqual(speakers.profiles[sam.id]?.mergedInto, stranger.id)
        XCTAssertEqual(speakers.profiles[sam.id]?.centroid, [])
        XCTAssertEqual(speakers.profiles[earlier.id]?.mergedInto, stranger.id)
        // Only the speakers the merge touched are kept for undoing it.
        XCTAssertEqual(Set(change.after.keys), [sam.id, stranger.id, earlier.id])

        speakers.undo(change)
        XCTAssertEqual(speakers.profiles, original)
        XCTAssertEqual(speakers.nextNumber, 10)
    }

    func testRedoingAMerge() throws {
        let sam = profile(3, name: "Sam", centroid: [0, 1], seconds: 400)
        let stranger = profile(5)
        var speakers = book([sam, stranger])
        let change = try XCTUnwrap(speakers.merge(sam.id, into: stranger.id))
        let merged = speakers.profiles
        speakers.undo(change)
        speakers.redo(change)
        XCTAssertEqual(speakers.profiles, merged)
        speakers.undo(change)
        XCTAssertEqual(speakers.profiles[sam.id], sam)
        XCTAssertEqual(speakers.profiles[stranger.id], stranger)
    }

    func testUndoingAMergeLeavesEveryoneElseAlone() throws {
        let sam = profile(3, name: "Sam", centroid: [0, 1])
        let stranger = profile(5)
        let other = profile(4, name: "Priya")
        var speakers = book([sam, stranger, other])
        let change = try XCTUnwrap(speakers.merge(sam.id, into: stranger.id))
        // A pass runs before the undo: Priya's voice is refined, a new voice turns up, and the
        // merged speaker's totals are recounted.
        speakers.addEmbedding([0.6, 0.8], seconds: 30, to: other.id)
        let newcomer = profile(nil, centroid: [0.5, 0.5])
        speakers.profiles[newcomer.id] = newcomer
        speakers.profiles[stranger.id]?.speechSeconds = 900
        let priya = speakers.profiles[other.id]

        speakers.undo(change)
        XCTAssertEqual(speakers.profiles[other.id], priya)
        XCTAssertEqual(speakers.profiles[newcomer.id], newcomer)
        XCTAssertEqual(speakers.profiles[sam.id], sam)
        XCTAssertEqual(speakers.profiles[stranger.id], stranger)
    }

    func testUndoingAMergeIntoAPassingVoiceGivesItsNumberBack() throws {
        let sam = profile(3, name: "Sam")
        let passing = profile(nil, seconds: 5)
        var speakers = book([sam, passing])
        let change = try XCTUnwrap(speakers.merge(sam.id, into: passing.id))
        // Named now, so it got a number.
        XCTAssertEqual(speakers.profiles[passing.id]?.number, 10)
        XCTAssertEqual(speakers.nextNumber, 11)
        speakers.undo(change)
        XCTAssertNil(speakers.profiles[passing.id]?.number)
        XCTAssertEqual(speakers.nextNumber, 10)
    }

    func testUndoingAMergeBringsBackADeletedSpeaker() throws {
        let sam = profile(3, name: "Sam")
        let stranger = profile(5)
        var speakers = book([sam, stranger])
        let change = try XCTUnwrap(speakers.merge(sam.id, into: stranger.id))
        speakers.profiles[sam.id] = nil
        speakers.undo(change)
        XCTAssertEqual(speakers.profiles[sam.id], sam)
    }

    func testMergingASpeakerIntoThemselvesDoesNothing() {
        let sam = profile(3, name: "Sam")
        var speakers = book([sam])
        XCTAssertNil(speakers.merge(sam.id, into: sam.id))
        XCTAssertNil(speakers.merge(sam.id, into: UUID()))
    }

    // MARK: Rename, me, discard

    func testUndoingARename() throws {
        let speaker = profile(3, name: "Sam", contactId: "c-sam")
        var speakers = book([speaker])
        let change = try XCTUnwrap(speakers.rename(speaker.id, to: "  Samuel "))
        XCTAssertEqual(speakers.profiles[speaker.id]?.name, "Samuel")
        XCTAssertNil(speakers.profiles[speaker.id]?.contactId)
        speakers.undo(change)
        XCTAssertEqual(speakers.profiles[speaker.id], speaker)
        speakers.redo(change)
        XCTAssertEqual(speakers.profiles[speaker.id]?.name, "Samuel")
    }

    func testRenamingToTheSameNameIsNotAnEdit() {
        let speaker = profile(3, name: "Sam")
        var speakers = book([speaker])
        XCTAssertNil(speakers.rename(speaker.id, to: "Sam"))
        XCTAssertNil(speakers.rename(UUID(), to: "Nobody"))
    }

    func testUndoingARenameKeepsWhatTheVoiceLearnedSince() throws {
        let speaker = profile(3, name: "Sam")
        var speakers = book([speaker])
        let change = try XCTUnwrap(speakers.rename(speaker.id, to: "Samuel"))
        speakers.addEmbedding([0, 1], seconds: 60, to: speaker.id)
        speakers.profiles[speaker.id]?.speechSeconds = 700
        let learned = try XCTUnwrap(speakers.profiles[speaker.id])
        speakers.undo(change)
        let undone = try XCTUnwrap(speakers.profiles[speaker.id])
        XCTAssertEqual(undone.name, "Sam")
        XCTAssertEqual(undone.centroid, learned.centroid)
        XCTAssertEqual(undone.voiceSeconds, learned.voiceSeconds)
        XCTAssertEqual(undone.speechSeconds, 700)
    }

    func testNamingAPassingVoiceNumbersItAndUndoingTakesTheNumberBack() throws {
        let passing = profile(nil, seconds: 5)
        let another = profile(nil, seconds: 5)
        var speakers = book([passing, another])
        let change = try XCTUnwrap(speakers.rename(passing.id, to: "Sam"))
        XCTAssertEqual(speakers.profiles[passing.id]?.number, 10)
        speakers.undo(change)
        XCTAssertNil(speakers.profiles[passing.id]?.number)
        XCTAssertNil(speakers.profiles[passing.id]?.name)
        XCTAssertEqual(speakers.nextNumber, 10)
        // Someone else takes the number before the rename is redone.
        XCTAssertNotNil(speakers.rename(another.id, to: "Priya"))
        XCTAssertEqual(speakers.profiles[another.id]?.number, 10)
        speakers.redo(change)
        XCTAssertEqual(speakers.profiles[passing.id]?.name, "Sam")
        XCTAssertEqual(speakers.profiles[passing.id]?.number, 11)
        XCTAssertEqual(speakers.nextNumber, 12)
    }

    func testUndoingThisIsMeGivesItBackToWhoItWas() throws {
        let me = profile(1, name: "Moulik", isMe: true)
        let other = profile(2, name: "Sam")
        var speakers = book([me, other])
        let change = try XCTUnwrap(speakers.setMe(other.id, true))
        XCTAssertEqual(speakers.profiles[me.id]?.isMe, false)
        XCTAssertEqual(speakers.profiles[other.id]?.isMe, true)
        speakers.undo(change)
        XCTAssertEqual(speakers.profiles, [me.id: me, other.id: other])
        speakers.redo(change)
        XCTAssertEqual(speakers.profiles.values.filter(\.isMe).map(\.id), [other.id])
    }

    func testUndoingADiscard() throws {
        let me = profile(1, name: "Moulik", isMe: true)
        var speakers = book([me])
        let change = try XCTUnwrap(speakers.setDiscarded(me.id, true))
        XCTAssertEqual(speakers.profiles[me.id]?.discarded, true)
        // Discarding also stops them being the owner, and undoing gives that back.
        XCTAssertEqual(speakers.profiles[me.id]?.isMe, false)
        speakers.undo(change)
        XCTAssertEqual(speakers.profiles[me.id], me)
        let restore = try XCTUnwrap(speakers.setDiscarded(me.id, true).flatMap { _ in speakers.setDiscarded(me.id, false) })
        speakers.undo(restore)
        XCTAssertEqual(speakers.profiles[me.id]?.discarded, true)
    }

    // MARK: Assigning a line

    func testUndoingAnAssignedLineTakesItsVoiceBackOut() throws {
        let from = profile(3, name: "Sam", centroid: [0, 1], seconds: 100)
        let to = profile(4, name: "Priya", centroid: [1, 0], seconds: 50)
        var speakers = book([from, to])
        let change = try XCTUnwrap(speakers.reassign(embedding: [0, 1], seconds: 10, from: from.id, to: to.id))
        XCTAssertEqual(speakers.profiles[from.id]?.speechSeconds, 90)
        XCTAssertEqual(speakers.profiles[to.id]?.speechSeconds, 60)
        XCTAssertNotEqual(speakers.profiles[to.id]?.centroid, to.centroid)
        speakers.undo(change)
        XCTAssertEqual(speakers.profiles, [from.id: from, to.id: to])
        speakers.redo(change)
        XCTAssertEqual(speakers.profiles[to.id]?.speechSeconds, 60)
        XCTAssertNotEqual(speakers.profiles[to.id]?.centroid, to.centroid)
    }

    func testUndoingANewSpeakerRemovesThem() throws {
        let from = profile(3, name: "Sam")
        var speakers = book([from])
        let made = speakers.createSpeaker(embedding: [0, 1], seconds: 10, from: from.id, at: t0)
        let change = try XCTUnwrap(made.change)
        XCTAssertEqual(change.created, [made.id])
        XCTAssertEqual(speakers.profiles[made.id]?.number, 10)
        XCTAssertEqual(speakers.profiles[made.id]?.speechSeconds, 10)
        XCTAssertEqual(speakers.profiles[from.id]?.speechSeconds, 90)
        XCTAssertEqual(speakers.nextNumber, 11)
        let after = speakers.profiles

        speakers.undo(change)
        XCTAssertEqual(speakers.profiles, [from.id: from])
        XCTAssertEqual(speakers.nextNumber, 10)
        speakers.redo(change)
        XCTAssertEqual(speakers.profiles, after)
        XCTAssertEqual(speakers.nextNumber, 11)
    }

    func testANewSpeakerWithOtherLinesStays() throws {
        let from = profile(3, name: "Sam")
        var speakers = book([from])
        let made = speakers.createSpeaker(embedding: nil, seconds: 10, from: from.id, at: t0)
        speakers.undo(try XCTUnwrap(made.change), keeping: [made.id])
        XCTAssertNotNil(speakers.profiles[made.id])
        XCTAssertEqual(speakers.profiles[from.id]?.speechSeconds, 100)
    }
}

final class LineLabelsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private let sam = UUID()
    private let earlier = UUID()
    private let priya = UUID()
    private let other = UUID()

    private func segment(_ turns: [SpeakerTurn]?) -> TranscriptSegment {
        TranscriptSegment(
            id: UUID(), start: t0, end: t0.addingTimeInterval(10), text: "words", confidence: 1, audioFile: "a.m4a", turns: turns)
    }

    private func turn(_ speaker: UUID?, _ start: TimeInterval, _ end: TimeInterval, manual: Bool? = nil) -> SpeakerTurn {
        SpeakerTurn(speakerId: speaker, start: start, end: end, text: "words", isManual: manual)
    }

    /// Sam was merged into Priya, so both of Sam's IDs stand for Priya.
    private func resolve(_ id: UUID?) -> UUID? {
        id == sam || id == earlier ? priya : id
    }

    func testLinesAPassGaveToTheDestinationGoBack() {
        var line = segment([turn(sam, 0, 4), turn(priya, 4, 7), turn(earlier, 7, 10)])
        let untouched = segment([turn(sam, 0, 5), turn(other, 5, 10)])
        let labels = LineLabels(of: [sam, earlier], in: [line, untouched])
        // A pass after the merge hears Sam as Priya.
        line.turns = [turn(priya, 0, 4), turn(priya, 4, 7), turn(priya, 7, 10)]

        let updates = labels.restoring(in: [line, untouched], from: priya, resolve: resolve)
        // Priya's own line in the middle stays hers.
        XCTAssertEqual(updates[line.id], [turn(sam, 0, 4), turn(priya, 4, 7), turn(earlier, 7, 10)])
        // Lines still pointing at Sam come back by themselves.
        XCTAssertNil(updates[untouched.id])
    }

    func testTurnsCutDifferentlyGoToWhoeverSaidMostOfThem() {
        var line = segment([turn(sam, 0, 6), turn(priya, 6, 10)])
        let labels = LineLabels(of: [sam], in: [line])
        // The pass cut the segment into three, all given to Priya.
        line.turns = [turn(priya, 0, 3), turn(priya, 3, 5.5), turn(priya, 5.5, 10)]
        let updates = labels.restoring(in: [line], from: priya, resolve: resolve)
        XCTAssertEqual(updates[line.id], [turn(sam, 0, 3), turn(sam, 3, 5.5), turn(priya, 5.5, 10)])
    }

    func testLinesGivenByHandOrToSomeoneElseAreLeftAlone() {
        var line = segment([turn(sam, 0, 5), turn(sam, 5, 10)])
        let labels = LineLabels(of: [sam], in: [line])
        line.turns = [turn(priya, 0, 5, manual: true), turn(other, 5, 10)]
        XCTAssertTrue(labels.restoring(in: [line], from: priya, resolve: resolve).isEmpty)
    }

    func testSegmentsWithoutTheSpeakerAreNotKept() {
        let labels = LineLabels(of: [sam], in: [segment([turn(priya, 0, 10)]), segment(nil)])
        XCTAssertTrue(labels.spans.isEmpty)
    }

    func testMovingOneLine() {
        let assigned = turn(priya, 0, 5, manual: true)
        let before = turn(sam, 0, 5)
        let turns = [assigned, turn(other, 5, 10)]
        XCTAssertEqual(
            LineLabels.moving(turns, at: 0, from: assigned, to: before), [turn(sam, 0, 5), turn(other, 5, 10)])
        // Given to someone else since, out of range, or no turns at all.
        XCTAssertNil(LineLabels.moving(turns, at: 1, from: assigned, to: before))
        XCTAssertNil(LineLabels.moving(turns, at: 2, from: assigned, to: before))
        XCTAssertNil(LineLabels.moving(nil, at: 0, from: assigned, to: before))
    }
}

@MainActor
final class SpeakerHistoryTests: XCTestCase {
    func testUndoAndRedoKeepTheirNames() {
        let history = SpeakerHistory()
        var log: [String] = []
        history.record("Merge Speakers", undo: { log.append("unmerge") }, redo: { log.append("merge") })
        XCTAssertTrue(history.manager.canUndo)
        XCTAssertFalse(history.manager.canRedo)
        XCTAssertEqual(history.manager.undoMenuItemTitle, "Undo Merge Speakers")

        history.manager.undo()
        XCTAssertEqual(log, ["unmerge"])
        XCTAssertFalse(history.manager.canUndo)
        XCTAssertEqual(history.manager.redoMenuItemTitle, "Redo Merge Speakers")

        history.manager.redo()
        XCTAssertEqual(log, ["unmerge", "merge"])
        XCTAssertEqual(history.manager.undoMenuItemTitle, "Undo Merge Speakers")
        XCTAssertFalse(history.manager.canRedo)

        history.manager.undo()
        XCTAssertEqual(log, ["unmerge", "merge", "unmerge"])
    }

    func testEditsAreUndoneNewestFirst() {
        let history = SpeakerHistory()
        var log: [String] = []
        history.record("Rename Speaker", undo: { log.append("undo rename") }, redo: { log.append("redo rename") })
        // Edits made in the same turn of the run loop would be undone together.
        history.manager.endUndoGrouping()
        history.manager.beginUndoGrouping()
        history.record("Merge Speakers", undo: { log.append("undo merge") }, redo: { log.append("redo merge") })
        XCTAssertEqual(history.manager.undoMenuItemTitle, "Undo Merge Speakers")
        history.manager.undo()
        XCTAssertEqual(history.manager.undoMenuItemTitle, "Undo Rename Speaker")
        history.manager.undo()
        XCTAssertEqual(log, ["undo merge", "undo rename"])
        history.manager.redo()
        history.manager.redo()
        XCTAssertEqual(log, ["undo merge", "undo rename", "redo rename", "redo merge"])
    }

    func testEditsRunInOrder() async {
        let history = SpeakerHistory()
        var log: [Int] = []
        // The first takes longest, and still finishes first.
        for (index, delay) in [30, 10, 0].enumerated() {
            history.perform {
                try? await Task.sleep(for: .milliseconds(delay))
                log.append(index)
            }
        }
        await history.settle()
        XCTAssertEqual(log, [0, 1, 2])
    }
}
