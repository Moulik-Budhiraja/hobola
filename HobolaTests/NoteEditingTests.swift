import XCTest

@testable import Hobola

final class NoteRenameTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func topic(_ id: Int, _ title: String, closed: Bool = true) -> Topic {
        Topic(
            id: id, title: title, description: "About \(title).", continues: nil, isClosed: closed,
            firstLineAt: t0, lastLineAt: t0, createdAt: t0, updatedAt: t0)
    }

    func testRenameSetsTheTitleAndRemembersItWasByHand() {
        var stored = TopicStore.Stored(nextTopicId: 3, topics: [topic(1, "Deck"), topic(2, "Lunch")])
        XCTAssertTrue(stored.rename(2, to: "Lunch with Priya"))
        XCTAssertEqual(stored.topics[1].title, "Lunch with Priya")
        XCTAssertEqual(stored.topics[1].manualTitle, "Lunch with Priya")
        XCTAssertNil(stored.topics[0].manualTitle)
        XCTAssertFalse(stored.rename(9, to: "Nothing"))
    }

    func testARunsTitleDoesNotReplaceOneGivenByHand() {
        var saved = topic(4, "Hiring plan", closed: false)
        saved.manualTitle = "Hiring plan"
        // The segmenter retitled the open topic, from a state written before the rename.
        var fromRun = topic(4, "Recruiting and budget", closed: false)
        fromRun.description = "New description."
        fromRun.keepManualTitle(of: saved)
        XCTAssertEqual(fromRun.title, "Hiring plan")
        XCTAssertEqual(fromRun.manualTitle, "Hiring plan")
        XCTAssertEqual(fromRun.description, "New description.")
    }

    func testARunsTitleIsKeptWhenNoneWasGivenByHand() {
        var fromRun = topic(4, "Recruiting and budget", closed: false)
        fromRun.keepManualTitle(of: topic(4, "Hiring plan", closed: false))
        XCTAssertEqual(fromRun.title, "Recruiting and budget")
        XCTAssertNil(fromRun.manualTitle)
    }

    func testAManualTitleSurvivesSavingAndLoading() throws {
        var stored = TopicStore.Stored(nextTopicId: 2, topics: [topic(1, "Deck")])
        _ = stored.rename(1, to: "Pitch deck")
        let loaded = try TopicStore.decoder.decode(TopicStore.Stored.self, from: TopicStore.encoder.encode(stored))
        XCTAssertEqual(loaded.topics[0].manualTitle, "Pitch deck")
        // Topics saved before titles could be given by hand still load.
        let old = #"{"nextTopicId":2,"assignments":{},"topics":[{"id":1,"title":"Deck","description":"d","isClosed":true,"firstLineAt":"2026-10-12T10:00:00Z","lastLineAt":"2026-10-12T10:00:00Z","createdAt":"2026-10-12T10:00:00Z","updatedAt":"2026-10-12T10:00:00Z"}]}"#
        let decoded = try TopicStore.decoder.decode(TopicStore.Stored.self, from: Data(old.utf8))
        XCTAssertNil(decoded.topics[0].manualTitle)
    }
}

final class NoteDeleteTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func topic(_ id: Int, continues: Int? = nil) -> Topic {
        Topic(
            id: id, title: "T\(id)", description: "d", continues: continues, isClosed: true,
            firstLineAt: t0, lastLineAt: t0, createdAt: t0, updatedAt: t0)
    }

    func testRemovingATopicTakesItsLinesAndLinksToIt() {
        let (a, b, c, noise) = (UUID(), UUID(), UUID(), UUID())
        var stored = TopicStore.Stored(
            nextTopicId: 4, topics: [topic(1), topic(2, continues: 1), topic(3, continues: 2)],
            assignments: [
                a.uuidString: TopicAssignment(kind: .topic, topic: 1),
                b.uuidString: TopicAssignment(kind: .aside, topic: 2, note: "lunch"),
                c.uuidString: TopicAssignment(kind: .topic, topic: 3),
                noise.uuidString: TopicAssignment(kind: .noise, topic: nil, note: "tv"),
            ])
        XCTAssertTrue(stored.removeTopic(2))
        XCTAssertEqual(stored.topics.map(\.id), [1, 3])
        XCTAssertNil(stored.assignments[b.uuidString])
        XCTAssertEqual(stored.assignments.count, 3)
        // T3 continued the deleted topic; T2's own link to T1 went with it.
        XCTAssertNil(stored.topics[1].continues)
        // Topic numbers are never used again, or a published copy could be mistaken for a new note.
        XCTAssertEqual(stored.nextTopicId, 4)
        XCTAssertFalse(stored.removeTopic(2))
    }
}

final class MoveConversationTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func topic(_ id: Int, at offset: TimeInterval, continues: Int? = nil, closed: Bool = true) -> Topic {
        Topic(
            id: id, title: "Topic \(id)", description: "d", continues: continues, isClosed: closed,
            firstLineAt: t0.addingTimeInterval(offset), lastLineAt: t0.addingTimeInterval(offset + 60),
            createdAt: t0, updatedAt: t0)
    }

    /// Two topics: T1 with a morning and an evening conversation, T2 in between.
    private func library() -> (stored: TopicStore.Stored, ids: [UUID], times: [UUID: Date]) {
        let ids = (0..<6).map { _ in UUID() }
        let offsets: [TimeInterval] = [0, 60, 3600, 3660, 7200, 7260]
        let times = Dictionary(uniqueKeysWithValues: zip(ids, offsets.map { t0.addingTimeInterval($0) }))
        let stored = TopicStore.Stored(
            nextTopicId: 3, topics: [topic(1, at: 0), topic(2, at: 3600)],
            assignments: [
                ids[0].uuidString: TopicAssignment(kind: .topic, topic: 1),
                ids[1].uuidString: TopicAssignment(kind: .topic, topic: 1),
                ids[2].uuidString: TopicAssignment(kind: .topic, topic: 2),
                ids[3].uuidString: TopicAssignment(kind: .aside, topic: 2, note: "coffee order"),
                ids[4].uuidString: TopicAssignment(kind: .topic, topic: 1),
                ids[5].uuidString: TopicAssignment(kind: .topic, topic: 1),
            ])
        return (stored, ids, times)
    }

    func testMovingAConversationRefilesItsLinesAndBothTopicsTimes() throws {
        var (stored, ids, times) = library()
        let move = try XCTUnwrap(stored.move([ids[4], ids[5]], to: 2, segmentTimes: times, now: t0.addingTimeInterval(9000)))
        XCTAssertEqual(move, TopicStore.Stored.Move(destination: 2, sources: [1], emptied: []))
        XCTAssertEqual(stored.assignments[ids[4].uuidString]?.topic, 2)
        XCTAssertEqual(stored.assignments[ids[5].uuidString]?.isManual, true)
        XCTAssertEqual(stored.assignments[ids[0].uuidString]?.topic, 1)
        XCTAssertNil(stored.assignments[ids[0].uuidString]?.isManual)
        // T1 now ends at its morning lines, and T2 runs on into the evening.
        XCTAssertEqual(stored.topics[0].lastLineAt, t0.addingTimeInterval(60))
        XCTAssertEqual(stored.topics[1].firstLineAt, t0.addingTimeInterval(3600))
        XCTAssertEqual(stored.topics[1].lastLineAt, t0.addingTimeInterval(7260))
        XCTAssertEqual(stored.topics.map(\.updatedAt), [t0.addingTimeInterval(9000), t0.addingTimeInterval(9000)])
    }

    func testMovingToANewNoteMakesAClosedTopicForTheNoteWriter() throws {
        var (stored, ids, times) = library()
        let move = try XCTUnwrap(stored.move([ids[4], ids[5]], to: nil, segmentTimes: times))
        XCTAssertEqual(move.destination, 3)
        XCTAssertEqual(stored.nextTopicId, 4)
        let new = try XCTUnwrap(stored.topics.last)
        XCTAssertEqual(new.id, 3)
        XCTAssertTrue(new.isClosed)
        XCTAssertEqual(new.firstLineAt, t0.addingTimeInterval(7200))
        XCTAssertEqual(new.lastLineAt, t0.addingTimeInterval(7260))
        XCTAssertTrue(new.description.contains("T1"))
        XCTAssertEqual(stored.assignments[ids[4].uuidString]?.topic, 3)
    }

    func testATopicLeftWithNoLinesIsRemoved() throws {
        var (stored, ids, times) = library()
        stored.topics.append(topic(3, at: 9000, continues: 2))
        let move = try XCTUnwrap(stored.move([ids[2], ids[3]], to: 1, segmentTimes: times))
        XCTAssertEqual(move.emptied, [2])
        XCTAssertEqual(stored.topics.map(\.id), [1, 3])
        XCTAssertNil(stored.topics[1].continues)
        // What was an aside there is still one here.
        XCTAssertEqual(stored.assignments[ids[3].uuidString], TopicAssignment(kind: .aside, topic: 1, note: "coffee order", isManual: true))
    }

    /// A run that began with T3 as the next number, opened T3 continuing T1
    /// and then T4 continuing T3, with a line in each.
    private func run(base: Int?) -> RunState {
        func line(_ label: String, _ topic: Int?) -> RunLine {
            RunLine(
                label: label, segmentId: UUID(), start: t0, end: t0, region: .decide, text: "hello",
                assignment: topic.map { TopicAssignment(kind: .topic, topic: $0) })
        }
        return RunState(
            lines: [line("L1", 2), line("L2", 3), line("L3", 4), line("L4", nil)],
            topics: [topic(1, at: 0), topic(2, at: 3600), topic(3, at: 7200, continues: 1), topic(4, at: 7300, continues: 3, closed: false)],
            openTopicId: 4, editableTopicIds: [2, 3, 4], nextTopicId: 5, baseTopicId: base,
            openTopicHasEarlierLines: false, initialOpenTopicId: 2, initialOpenTopicHasEarlierLines: false, createdAt: t0)
    }

    func testARunsNewTopicsMovePastOneMadeByHandMeanwhile() {
        // "New Note" took T3 while the run was going, so the store's next is 4.
        let moved = run(base: 3).renumbered(storeNext: 4)
        XCTAssertEqual(moved.topics.map(\.id), [1, 2, 4, 5])
        XCTAssertEqual(moved.topics.map(\.continues), [nil, nil, 1, 4])
        XCTAssertEqual(moved.lines.map { $0.assignment?.topic }, [2, 4, 5, nil])
        XCTAssertEqual(moved.openTopicId, 5)
        XCTAssertEqual(moved.editableTopicIds, [2, 4, 5])
        XCTAssertEqual(moved.nextTopicId, 6)
        XCTAssertEqual(moved.topics[2].title, "Topic 3")
    }

    func testARunKeepsItsNumbersWhenNoneWereTaken() {
        let same = run(base: 3).renumbered(storeNext: 3)
        XCTAssertEqual(same.topics.map(\.id), [1, 2, 3, 4])
        XCTAssertEqual(same.nextTopicId, 5)
        // A run saved before the base was kept is left as it is.
        XCTAssertEqual(run(base: nil).renumbered(storeNext: 9).topics.map(\.id), [1, 2, 3, 4])
    }

    func testNothingMovesToTheSameTopicOrOneThatIsGone() {
        var (stored, ids, times) = library()
        let before = stored.assignments
        XCTAssertNil(stored.move([ids[0], ids[1]], to: 1, segmentTimes: times))
        XCTAssertNil(stored.move([ids[0]], to: 9, segmentTimes: times))
        // A line that was deleted meanwhile has no time and stays out of it.
        XCTAssertNil(stored.move([UUID()], to: 2, segmentTimes: times))
        XCTAssertEqual(stored.assignments, before)
        XCTAssertEqual(stored.topics.count, 2)
    }

    func testAssignmentsSavedBeforeMovesStillLoad() throws {
        let old = #"{"kind":"aside","topic":4,"note":"lunch"}"#
        let decoded = try TopicStore.decoder.decode(TopicAssignment.self, from: Data(old.utf8))
        XCTAssertEqual(decoded, TopicAssignment(kind: .aside, topic: 4, note: "lunch"))
    }
}
