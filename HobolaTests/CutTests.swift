import XCTest

@testable import Hobola

/// Cutting a conversation by hand: where the open note ends, which lines
/// go back to be sorted, and which notes are written straight away.
final class CutTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func line(at minutes: Double) -> TranscriptSegment {
        TranscriptSegment(
            id: UUID(), start: start.addingTimeInterval(minutes * 60), end: start.addingTimeInterval(minutes * 60 + 5),
            text: "word word word", confidence: 1, audioFile: "")
    }

    private func topic(_ id: Int, from: Double, to: Double, closed: Bool) -> Topic {
        Topic(
            id: id, title: "T", description: "D", isClosed: closed, firstLineAt: start.addingTimeInterval(from * 60),
            lastLineAt: start.addingTimeInterval(to * 60), createdAt: start, updatedAt: start)
    }

    private func at(_ minutes: Double) -> Date { start.addingTimeInterval(minutes * 60) }

    func testCuttingInsideTheOpenNoteSendsItsLaterLinesBackToBeSorted() {
        let lines = [line(at: 0), line(at: 10), line(at: 20), line(at: 30)]
        var stored = TopicStore.Stored()
        stored.topics = [topic(1, from: 0, to: 30, closed: false)]
        for segment in lines { stored.assignments[segment.id.uuidString] = TopicAssignment(kind: .topic, topic: 1) }
        // Filed there by hand, so it stays.
        stored.assignments[lines[3].id.uuidString]?.isManual = true
        let times = Dictionary(uniqueKeysWithValues: lines.map { ($0.id, $0.start) })

        XCTAssertTrue(stored.addCut(at(15), segmentTimes: times))
        XCTAssertFalse(stored.addCut(at(15), segmentTimes: times))
        XCTAssertEqual(stored.cuts, [at(15)])
        XCTAssertEqual(stored.lastCut, at(15))
        XCTAssertNotNil(stored.assignments[lines[1].id.uuidString])
        XCTAssertNil(stored.assignments[lines[2].id.uuidString])
        XCTAssertNotNil(stored.assignments[lines[3].id.uuidString])
        XCTAssertFalse(stored.topics[0].isClosed)
    }

    func testTheOpenNoteEndsOnceEverythingBeforeTheCutIsSorted() {
        var stored = TopicStore.Stored()
        stored.topics = [topic(1, from: 0, to: 10, closed: false)]
        stored.cuts = [at(15)]

        // A line before the cut still waits for the agent.
        XCTAssertFalse(stored.finishCuts(firstUnsorted: at(12)))
        XCTAssertFalse(stored.topics[0].isClosed)
        XCTAssertEqual(stored.cuts, [at(15)])

        // Only lines after it are left.
        XCTAssertTrue(stored.finishCuts(firstUnsorted: at(16)))
        XCTAssertTrue(stored.topics[0].isClosed)
        XCTAssertNil(stored.cuts)
    }

    func testACutBeforeTheOpenNoteLeavesItOpen() {
        var stored = TopicStore.Stored()
        stored.topics = [topic(1, from: 0, to: 10, closed: true), topic(2, from: 20, to: 30, closed: false)]
        stored.cuts = [at(15)]
        XCTAssertTrue(stored.finishCuts(firstUnsorted: nil))
        XCTAssertFalse(stored.topics[1].isClosed)
        XCTAssertNil(stored.cuts)
    }

    func testNotesBeforeTheLastCutDontWaitForTheirLinesToBeRead() {
        let first = line(at: 0)
        let second = line(at: 30)
        var stored = TopicStore.Stored()
        stored.assignments[first.id.uuidString] = TopicAssignment(kind: .topic, topic: 1)
        stored.assignments[second.id.uuidString] = TopicAssignment(kind: .topic, topic: 2)
        stored.lastCut = at(20)
        let topics = [topic(1, from: 0, to: 0, closed: true), topic(2, from: 30, to: 30, closed: true)]
        let soon = at(60)
        XCTAssertEqual(NoteWriter.awaitingReview(topics, topics: stored, segments: [first, second], now: soon), [2])
    }

    func testSpeechAfterACutDoesntShowInTheNoteOpenBeforeIt() throws {
        let sorted = line(at: 0)
        let before = line(at: 5)
        let after = line(at: 12)
        let open = topic(1, from: 0, to: 0, closed: false)
        let assignments = [sorted.id: TopicAssignment(kind: .topic, topic: 1)]

        let uncut = Library(
            segments: [sorted, before, after], topics: [open], notes: [:], assignments: assignments,
            isListening: false, now: at(13), speaker: { _ in nil })
        XCTAssertEqual(uncut.thread(1)?.lines.count, 3)
        XCTAssertNil(uncut.thread(Library.unsortedId))

        let cut = Library(
            segments: [sorted, before, after], topics: [open], notes: [:], assignments: assignments, cuts: [at(10)],
            isListening: false, now: at(13), speaker: { _ in nil })
        XCTAssertEqual(cut.thread(1)?.lines.map(\.segmentId), [sorted.id, before.id])
        XCTAssertEqual(try XCTUnwrap(cut.thread(Library.unsortedId)).lines.map(\.segmentId), [after.id])
    }

    func testARunStopsAtACutMadeBeforeItsOwn() {
        let run = RunState(
            lines: [], topics: [], openTopicId: nil, editableTopicIds: [], nextTopicId: 1, openTopicHasEarlierLines: false,
            initialOpenTopicId: nil, initialOpenTopicHasEarlierLines: false, createdAt: start, cut: at(10))
        var stored = TopicStore.Stored()
        stored.cuts = [at(10)]
        XCTAssertNil(stored.cutBefore(run))
        // Cut earlier while the run for 10 minutes was going.
        stored.cuts = [at(5), at(10)]
        XCTAssertEqual(stored.cutBefore(run), at(5))
        var usual = run
        usual.cut = nil
        XCTAssertEqual(stored.cutBefore(usual), at(5))
    }

    func testALineFiledByHandPastTheCutDoesntHideIt() {
        let sorted = line(at: 0)
        let manual = line(at: 15)
        let after = line(at: 16)
        // Filed in the open note by hand, past the cut at 10 minutes.
        let open = topic(1, from: 0, to: 15, closed: false)
        let library = Library(
            segments: [sorted, manual, after], topics: [open], notes: [:],
            assignments: [sorted.id: TopicAssignment(kind: .topic, topic: 1), manual.id: TopicAssignment(kind: .topic, topic: 1)],
            cuts: [at(10)], isListening: false, now: at(17), speaker: { _ in nil })
        XCTAssertEqual(library.thread(1)?.lines.map(\.segmentId), [sorted.id, manual.id])
        XCTAssertEqual(library.thread(Library.unsortedId)?.lines.map(\.segmentId), [after.id])
    }
}
