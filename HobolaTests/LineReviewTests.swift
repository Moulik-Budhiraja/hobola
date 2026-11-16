import XCTest

@testable import Hobola

/// Which lines `LineReview` reads together, and which of the model's changes it keeps.
final class LineReviewTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var later = start.addingTimeInterval(24 * 3600)

    private func line(at minutes: Double, words: Int = 3, reviewed: Bool? = nil) -> TranscriptSegment {
        var segment = TranscriptSegment(
            id: UUID(), start: start.addingTimeInterval(minutes * 60), end: start.addingTimeInterval(minutes * 60 + 5),
            text: Array(repeating: "word", count: words).joined(separator: " "), confidence: 1, audioFile: "")
        segment.reviewed = reviewed
        return segment
    }

    // MARK: Picking lines

    func testLinesSplitIntoPassagesAtTheBudget() {
        let lines = (0..<5).map { line(at: Double($0), words: 900) }
        let chunks = LineReview.chunks(lines, pending: [], now: later)
        XCTAssertEqual(chunks.map { $0.lines.map(\.id) }, [[lines[0].id, lines[1].id], [lines[2].id, lines[3].id], [lines[4].id]])
        XCTAssertEqual(chunks.map(\.isReady), [true, true, true])
        // The talk around each passage comes along to read.
        XCTAssertEqual(chunks[1].before.map(\.id), [lines[0].id, lines[1].id])
        XCTAssertEqual(chunks[1].after.map(\.id), [lines[4].id])
    }

    func testReadLinesArePassedOverButKeptAsContext() {
        let lines = [line(at: 0, reviewed: true), line(at: 1), line(at: 2, reviewed: true), line(at: 3)]
        let chunks = LineReview.chunks(lines, pending: [], now: later)
        XCTAssertEqual(chunks.map { $0.lines.map(\.id) }, [[lines[1].id], [lines[3].id]])
        XCTAssertEqual(chunks[0].before.map(\.id), [lines[0].id])
        XCTAssertEqual(chunks[0].after.map(\.id), [lines[2].id, lines[3].id])
    }

    /// A line waits for talk after it, and for another pass that will rewrite it.
    func testRecentAndPendingLinesWait() {
        let lines = [line(at: 0), line(at: 1), line(at: 30)]
        let now = start.addingTimeInterval(35 * 60)
        let chunks = LineReview.chunks(lines, pending: [lines[1].id], now: now)
        XCTAssertEqual(chunks.map { $0.lines.map(\.id) }, [[lines[0].id]])
        XCTAssertEqual(chunks[0].after.map(\.id), [lines[1].id, lines[2].id])
    }

    /// A short passage waits for more talk, but not forever.
    func testShortPassagesWaitForMore() {
        let lines = [line(at: 0), line(at: 1)]
        XCTAssertEqual(LineReview.chunks(lines, pending: [], now: start.addingTimeInterval(15 * 60)).map(\.isReady), [false])
        XCTAssertEqual(LineReview.chunks(lines, pending: [], now: start.addingTimeInterval(31 * 60)).map(\.isReady), [true])
    }

    // MARK: The answer

    func testSwappedWordsAreKept() {
        XCTAssertNil(LineReview.problem(old: "Shengru.", new: "Shēngrù."))
        XCTAssertNil(LineReview.problem(old: "Would you go work at Sokar? Hm?", new: "Would you go work at Silco? Hm?"))
        XCTAssertNil(LineReview.problem(old: "Xiao Li Bai or next", new: "Xià lǐbài or next"))
        XCTAssertNil(LineReview.problem(old: "Neo Dosha Chian.", new: "Nǐ yǒu duōshao qián."))
    }

    func testAddedOrDroppedWordsAreTurnedAway() {
        XCTAssertEqual(LineReview.problem(old: "that's why I didn't bracketbot.", new: "that's why I didn't [work at] BracketBot."), "adds words")
        XCTAssertEqual(
            LineReview.problem(
                old: "But like you you can say like how much money do you have? Neo Dosha Chian.", new: "Nǐ yǒu duōshǎo qián."),
            "drops words")
        XCTAssertEqual(LineReview.problem(old: "And then d is down.", new: "And d is down."), "drops words")
    }

    func testPunctuationAndCapitalsAloneAreNoChange() {
        XCTAssertEqual(LineReview.problem(old: "shéi", new: "Shéi."), "no words changed")
        XCTAssertEqual(LineReview.problem(old: "okay", new: "  "), "empty")
    }

    func testLabelTimeAndSpeakerAreTakenOffTheText() {
        XCTAssertEqual(LineReview.stripPrefix("11:22:20 Moulik (me): Míngtiān.", speaker: "Moulik (me)"), "Míngtiān.")
        XCTAssertEqual(LineReview.stripPrefix("L0012 Shuǐ.", speaker: "Jeffrey"), "Shuǐ.")
        XCTAssertEqual(LineReview.stripPrefix("Shuǐ.", speaker: "Jeffrey"), "Shuǐ.")
    }

    func testEditsComeOnlyFromLinesItMayChange() throws {
        let id = UUID()
        let lines = [
            "L0002": LineReview.Line(segmentId: id, turn: 1, speaker: "Jeffrey", text: "Rho. Rho."),
            "L0003": LineReview.Line(segmentId: id, turn: 2, speaker: "Jeffrey", text: "Uh what?"),
        ]
        let report = """
            {"changes":[
              {"id":"L0002","text":"Ròu. Ròu.","why":"meat"},
              {"id":"L0001","text":"Hello","why":"context only"},
              {"id":"L0003","text":"What?","why":"tidy"}
            ]}
            """
        let result = try XCTUnwrap(LineReview.edits(from: report, lines: lines))
        XCTAssertEqual(result.edits, [LineReview.Edit(segmentId: id, turn: 1, old: "Rho. Rho.", new: "Ròu. Ròu.")])
        XCTAssertEqual(result.rejected.count, 2)
        XCTAssertNil(LineReview.edits(from: "", lines: lines))
    }

    /// Each speaker's turn is a line, and only lines in the passage being fixed can change.
    func testPassageLabelsEveryTurn() {
        var segment = line(at: 0)
        segment.turns = [
            SpeakerTurn(speakerId: nil, start: 0, end: 1, text: "Shay."),
            SpeakerTurn(speakerId: nil, start: 1, end: 2, text: "Shui."),
        ]
        let before = line(at: -1)
        let chunk = LineReview.Chunk(before: [before], lines: [segment], after: [], isReady: true)
        let (text, lines) = LineReview.passage(chunk, speakers: SpeakerDirectory(profiles: [:]))
        XCTAssertEqual(Set(lines.keys), ["L0002", "L0003"])
        XCTAssertEqual(lines["L0003"]?.turn, 1)
        XCTAssertTrue(text.contains("=== PRE ===\n"))
        XCTAssertTrue(text.contains("L0003 "))
        XCTAssertTrue(text.contains(" ?: Shui."))
    }

    /// An edit is made only while the line says what the model read, and the speaker stays.
    func testEditsFitTheLineAsItIsNow() {
        let speaker = UUID()
        var segment = line(at: 0)
        segment.turns = [
            SpeakerTurn(speakerId: speaker, start: 0, end: 1, text: "Rho."),
            SpeakerTurn(speakerId: nil, start: 1, end: 2, text: "Uh huh."),
        ]
        let edits = [
            LineReview.Edit(segmentId: segment.id, turn: 0, old: "Rho.", new: "Ròu."),
            LineReview.Edit(segmentId: segment.id, turn: 1, old: "Uh what?", new: "Shéi?"),
        ]
        let (updated, edited) = LineReview.applying(edits, to: segment)
        XCTAssertTrue(edited)
        XCTAssertEqual(updated.reviewed, true)
        XCTAssertEqual(updated.turns?.map(\.text), ["Ròu.", "Uh huh."])
        XCTAssertEqual(updated.turns?.first?.speakerId, speaker)
        XCTAssertEqual(updated.heardAs, segment.text)

        let (unchanged, none) = LineReview.applying([], to: segment)
        XCTAssertFalse(none)
        XCTAssertEqual(unchanged.reviewed, true)
        XCTAssertEqual(unchanged.turns, segment.turns)
    }

    // MARK: Notes

    func testNotesWaitForTheirLinesToBeRead() {
        let read = line(at: 0, reviewed: true)
        let unread = line(at: 10)
        var stored = TopicStore.Stored()
        stored.assignments[read.id.uuidString] = TopicAssignment(kind: .topic, topic: 1)
        stored.assignments[unread.id.uuidString] = TopicAssignment(kind: .topic, topic: 2)
        let topics = [1, 2, 3].map {
            Topic(
                id: $0, title: "", description: "", isClosed: true, firstLineAt: start, lastLineAt: start, createdAt: start,
                updatedAt: start)
        }
        let soon = start.addingTimeInterval(3600)
        // Topic 2 waits, and topic 3 after it, so notes stay oldest first.
        XCTAssertEqual(NoteWriter.awaitingReview(topics, topics: stored, segments: [read, unread], now: soon), [2, 3])
        // Not forever.
        XCTAssertEqual(
            NoteWriter.awaitingReview(topics, topics: stored, segments: [read, unread], now: start.addingTimeInterval(4 * 3600)), [])
    }
}
