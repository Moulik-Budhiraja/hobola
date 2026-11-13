import XCTest

@testable import Hobola

/// Phase 1 of the command palette: undo, the hold-off and voice ranking.
final class SpeakerUndoTests: XCTestCase {
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    private func profile(
        _ name: String?, number: Int?, voice: [Float], seconds: Double, mergedInto: UUID? = nil
    ) -> SpeakerProfile {
        SpeakerProfile(
            id: UUID(), number: number, name: name, isMe: false, centroid: voice, speechSeconds: seconds,
            firstSeen: day, lastSeen: day.addingTimeInterval(seconds), mergedInto: mergedInto, voiceSeconds: seconds)
    }

    func testUndoingAMergeRestoresBothProfilesExactly() {
        let archie = profile("Archie Shou", number: 47, voice: [0.6, 0.8, 0], seconds: 2040)
        let stranger = profile(nil, number: 46, voice: [0.8, 0.6, 0], seconds: 747)
        // An older voice already folded into the stranger: its redirect moves too.
        let older = profile(nil, number: 12, voice: [], seconds: 30, mergedInto: stranger.id)
        let bystander = profile("Jeffrey Zang", number: 1, voice: [0, 0, 1], seconds: 29_000)
        var profiles = Dictionary(uniqueKeysWithValues: [archie, stranger, older, bystander].map { ($0.id, $0) })
        let before = profiles

        XCTAssertTrue(SpeakerRegistry.merge(stranger.id, into: archie.id, in: &profiles))
        let change = SpeakerRegistry.change(from: before, to: profiles)

        // The merge changed the two voices and the redirect, and nobody else.
        XCTAssertEqual(Set(change.before.map(\.id)), [archie.id, stranger.id, older.id])
        XCTAssertTrue(change.created.isEmpty)
        XCTAssertEqual(profiles[stranger.id]?.mergedInto, archie.id)
        XCTAssertEqual(profiles[stranger.id]?.centroid, [])
        XCTAssertEqual(profiles[older.id]?.mergedInto, archie.id)
        XCTAssertNotEqual(profiles[archie.id]?.centroid, archie.centroid)

        SpeakerRegistry.apply(change, redo: false, in: &profiles)
        XCTAssertEqual(profiles, before)
    }

    func testRedoingPutsTheMergeBack() {
        let archie = profile("Archie Shou", number: 47, voice: [0.6, 0.8], seconds: 2040)
        let stranger = profile(nil, number: 46, voice: [0.8, 0.6], seconds: 747)
        var profiles = [archie.id: archie, stranger.id: stranger]
        let before = profiles
        SpeakerRegistry.merge(stranger.id, into: archie.id, in: &profiles)
        let merged = profiles
        let change = SpeakerRegistry.change(from: before, to: profiles)

        SpeakerRegistry.apply(change, redo: false, in: &profiles)
        SpeakerRegistry.apply(change, redo: true, in: &profiles)
        XCTAssertEqual(profiles, merged)
    }

    func testUndoKeepsWhatOtherVoicesLearnedSince() {
        let archie = profile("Archie Shou", number: 47, voice: [0.6, 0.8], seconds: 2040)
        let stranger = profile(nil, number: 46, voice: [0.8, 0.6], seconds: 747)
        var bystander = profile("Jeffrey Zang", number: 1, voice: [0, 1], seconds: 29_000)
        var profiles = [archie.id: archie, stranger.id: stranger, bystander.id: bystander]
        let before = profiles
        SpeakerRegistry.merge(stranger.id, into: archie.id, in: &profiles)
        let change = SpeakerRegistry.change(from: before, to: profiles)

        // Jeffrey is heard again between the merge and the undo.
        bystander.speechSeconds += 60
        profiles[bystander.id] = bystander
        SpeakerRegistry.apply(change, redo: false, in: &profiles)
        XCTAssertEqual(profiles[bystander.id]?.speechSeconds, 29_060)
        XCTAssertEqual(profiles[archie.id], archie)
        XCTAssertEqual(profiles[stranger.id], stranger)
    }

    func testUndoingARenameKeepsAnAccountLinkedSince() {
        var voice = profile(nil, number: 46, voice: [0.8, 0.6], seconds: 747)
        var profiles = [voice.id: voice]
        let before = profiles
        profiles[voice.id]?.name = "Archie Shou"
        profiles[voice.id]?.contactId = "contact-1"
        let change = SpeakerRegistry.change(from: before, to: profiles)

        // After the rename, the account is linked and they are heard again.
        profiles[voice.id]?.memberId = "member-9"
        profiles[voice.id]?.speechSeconds += 30
        SpeakerRegistry.apply(change, redo: false, in: &profiles)

        voice.memberId = "member-9"
        voice.speechSeconds += 30
        XCTAssertEqual(profiles[voice.id], voice, "Only the name and its contact go back")

        SpeakerRegistry.apply(change, redo: true, in: &profiles)
        XCTAssertEqual(profiles[voice.id]?.name, "Archie Shou")
        XCTAssertEqual(profiles[voice.id]?.contactId, "contact-1")
        XCTAssertEqual(profiles[voice.id]?.memberId, "member-9")
    }

    func testAnEditThatChangesNothingIsEmpty() {
        let archie = profile("Archie Shou", number: 47, voice: [0.6, 0.8], seconds: 2040)
        var profiles = [archie.id: archie]
        let before = profiles
        XCTAssertFalse(SpeakerRegistry.merge(archie.id, into: archie.id, in: &profiles))
        XCTAssertTrue(SpeakerRegistry.change(from: before, to: profiles).isEmpty)
    }
}

final class ChangeHoldOffTests: XCTestCase {
    func testBlocksASyncInsideTenSeconds() {
        let changed = Date(timeIntervalSince1970: 1_800_000_000)
        var holdOff = ChangeHoldOff()
        XCTAssertFalse(holdOff.isHolding(at: changed), "Nothing has been changed yet")

        holdOff.touch(at: changed)
        XCTAssertTrue(holdOff.isHolding(at: changed))
        XCTAssertTrue(holdOff.isHolding(at: changed.addingTimeInterval(9.9)))
        XCTAssertEqual(holdOff.remaining(at: changed.addingTimeInterval(4)), 6, accuracy: 0.001)
        XCTAssertFalse(holdOff.isHolding(at: changed.addingTimeInterval(10)))
        XCTAssertEqual(holdOff.remaining(at: changed.addingTimeInterval(60)), 0)
    }

    func testAnUndoStartsTheWaitAgain() {
        let changed = Date(timeIntervalSince1970: 1_800_000_000)
        var holdOff = ChangeHoldOff()
        holdOff.touch(at: changed)
        holdOff.touch(at: changed.addingTimeInterval(8))
        XCTAssertTrue(holdOff.isHolding(at: changed.addingTimeInterval(12)))
        XCTAssertFalse(holdOff.isHolding(at: changed.addingTimeInterval(18)))
    }
}

final class VoiceRankingTests: XCTestCase {
    private func voice(_ name: String?, _ degrees: Double?) -> SpeakerProfile {
        let centroid: [Float] = degrees.map { [Float(cos($0 * .pi / 180)), Float(sin($0 * .pi / 180))] } ?? []
        return SpeakerProfile(
            id: UUID(), number: 1, name: name, isMe: false, centroid: centroid, speechSeconds: 100,
            firstSeen: Date(timeIntervalSince1970: 0), lastSeen: Date(timeIntervalSince1970: 0), mergedInto: nil)
    }

    func testDistanceIsZeroForTheSameVoiceAndOneForUnrelated() {
        XCTAssertEqual(VoiceRanking.distance([1, 0], [1, 0])!, 0, accuracy: 0.0001)
        XCTAssertEqual(VoiceRanking.distance([1, 0], [0, 1])!, 1, accuracy: 0.0001)
        XCTAssertEqual(VoiceRanking.distance([2, 0], [5, 0])!, 0, accuracy: 0.0001, "Length doesn't matter")
        XCTAssertNil(VoiceRanking.distance([], [1, 0]))
        XCTAssertNil(VoiceRanking.distance([1, 0, 0], [1, 0]))
    }

    func testClosestComesFirstAndVoicelessLast() {
        let stranger = voice(nil, 0)
        let archie = voice("Archie", 30)
        let jeffrey = voice("Jeffrey", 60)
        let liam = voice("Liam", 120)
        let unheard = voice("Dylan", nil)
        let ranked = VoiceRanking.nearest(to: stranger, among: [liam, unheard, jeffrey, stranger, archie])
        XCTAssertEqual(ranked.map(\.person.name), ["Archie", "Jeffrey", "Liam", "Dylan"])
        XCTAssertEqual(ranked[0].distance!, Float(1 - cos(30 * Double.pi / 180)), accuracy: 0.0001)
        XCTAssertNil(ranked[3].distance)
    }

    func testOnlyNearVoicesSoundAlike() {
        // 0.51 and 0.61 are the real distances from a stranger to the two closest people.
        XCTAssertLessThan(Float(0.51), VoiceRanking.alike)
        XCTAssertGreaterThan(Float(0.61), VoiceRanking.alike)
        XCTAssertEqual(VoiceRanking.closeness(0), 1)
        XCTAssertEqual(VoiceRanking.closeness(0.3), 0.5, accuracy: 0.0001)
        XCTAssertEqual(VoiceRanking.closeness(0.9), 0)
    }
}

@MainActor
final class RowFocusTests: XCTestCase {
    func testArrowsMoveThroughCardsTwoAcrossThenRows() {
        let cards = (0..<5).map { _ in UUID() }
        let rows = (0..<3).map { _ in UUID() }
        let focus = RowFocus()
        focus.grid = cards
        focus.list = rows

        focus.move(dx: 0, dy: 1)
        XCTAssertEqual(focus.row, cards[0], "The first key lands on the first card")
        focus.move(dx: 1, dy: 0)
        XCTAssertEqual(focus.row, cards[1])
        focus.move(dx: 0, dy: 1)
        XCTAssertEqual(focus.row, cards[3], "Down stays in the same column")
        focus.move(dx: 0, dy: 1)
        XCTAssertEqual(focus.row, rows[0], "Past the last card row comes the table")
        focus.move(dx: 0, dy: 1)
        XCTAssertEqual(focus.row, rows[1])
        focus.move(dx: 0, dy: -1)
        focus.move(dx: 0, dy: -1)
        XCTAssertEqual(focus.row, cards[4], "Up from the table goes back to the cards")
        focus.move(dx: 0, dy: -1)
        XCTAssertEqual(focus.row, cards[2])
    }
}

final class ChangeHoldOffRestartTests: XCTestCase {
    /// A wait that began after one change has to start again when a second
    /// change arrives during it: what's left is measured from the latest.
    func testAChangeDuringTheWaitExtendsIt() {
        let first = Date(timeIntervalSince1970: 1_800_000_000)
        var holdOff = ChangeHoldOff()
        holdOff.touch(at: first)
        let wokeAt = first.addingTimeInterval(10)
        XCTAssertEqual(holdOff.remaining(at: wokeAt), 0)

        holdOff.touch(at: first.addingTimeInterval(8))
        XCTAssertEqual(holdOff.remaining(at: wokeAt), 8, accuracy: 0.001, "Waking at the first deadline, eight seconds are still owed")
    }
}
