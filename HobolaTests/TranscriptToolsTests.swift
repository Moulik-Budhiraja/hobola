import SwiftUI
import XCTest

@testable import Hobola

final class LineCorrectionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private let jeffrey = UUID()
    private let me = UUID()

    /// "let's meet jeffery on thursday" by one voice, then "sounds good" by another.
    private func segment(words: Bool = true, turns: Bool = true) -> TranscriptSegment {
        let said = ["let's", "meet", "jeffery", "on", "thursday", "sounds", "good"]
        let timed = said.enumerated().map { index, word in
            TimedWord(text: word, start: Double(index), end: Double(index) + 0.8)
        }
        return TranscriptSegment(
            id: UUID(), start: t0, end: t0.addingTimeInterval(7), text: said.joined(separator: " "), confidence: 0.9,
            audioFile: "audio/a.m4a",
            turns: turns
                ? [
                    SpeakerTurn(speakerId: me, start: 0, end: 4.8, text: said[..<5].joined(separator: " ")),
                    SpeakerTurn(speakerId: jeffrey, start: 5, end: 6.8, text: "sounds good"),
                ] : nil,
            words: words ? timed : nil)
    }

    func testCorrectingOneTurnChangesItsTextAndWords() throws {
        let original = segment()
        let corrected = try XCTUnwrap(original.correcting(turn: 0, to: "  Let's meet Jeffrey on\nThursday at noon "))
        XCTAssertEqual(corrected.turns?[0].text, "Let's meet Jeffrey on Thursday at noon")
        XCTAssertEqual(corrected.turns?[0].speakerId, me)
        XCTAssertEqual(corrected.turns?[1], original.turns?[1])
        XCTAssertEqual(corrected.text, "Let's meet Jeffrey on Thursday at noon sounds good")
        XCTAssertEqual(corrected.heardAs, original.text)
        XCTAssertEqual(corrected.language, "en")
        XCTAssertEqual(corrected.id, original.id)
        XCTAssertEqual(corrected.audioFile, original.audioFile)

        // The new words take the time the old ones did, and the other turn's are untouched.
        let words = try XCTUnwrap(corrected.words)
        XCTAssertEqual(words.map(\.text), ["Let's", "meet", "Jeffrey", "on", "Thursday", "at", "noon", "sounds", "good"])
        XCTAssertEqual(words[0].start, 0, accuracy: 0.001)
        XCTAssertEqual(words[6].end, 4.8, accuracy: 0.001)
        XCTAssertEqual(Array(words[7...]), Array(original.words![5...]))
        XCTAssertEqual(words, words.sorted { $0.start < $1.start })
    }

    func testASpeakerPassBuildsTheCorrectedLineFromTheWords() throws {
        let corrected = try XCTUnwrap(segment().correcting(turn: 0, to: "Let's meet Jeffrey on Thursday"))
        // The pass gives each word to the voice talking then, and joins them.
        var heard = SpeakerPass.Heard()
        heard.words[corrected.id] = try XCTUnwrap(corrected.words).map { ($0, $0.start < 4.9 ? 0 : 1) }
        let turns = try XCTUnwrap(SpeakerPass.turns(heard, speakers: [me, jeffrey])[corrected.id])
        XCTAssertEqual(turns.map(\.text), ["Let's meet Jeffrey on Thursday", "sounds good"])
        XCTAssertEqual(turns.map(\.speakerId), [me, jeffrey])
    }

    func testCorrectingTheSecondTurnLeavesTheFirst() throws {
        let original = segment()
        let corrected = try XCTUnwrap(original.correcting(turn: 1, to: "Sounds great"))
        XCTAssertEqual(corrected.turns?[0], original.turns?[0])
        XCTAssertEqual(corrected.turns?[1].text, "Sounds great")
        XCTAssertEqual(corrected.words?.suffix(2).map(\.text), ["Sounds", "great"])
        XCTAssertEqual(corrected.words?.last?.end ?? 0, 6.8, accuracy: 0.001)
        XCTAssertEqual(corrected.words?.count, 7)
    }

    func testALineWithNoSpeakersIsCorrectedWhole() throws {
        let corrected = try XCTUnwrap(segment(turns: false).correcting(turn: 0, to: "Meet Jeffrey Thursday"))
        XCTAssertEqual(corrected.text, "Meet Jeffrey Thursday")
        XCTAssertNil(corrected.turns)
        XCTAssertEqual(corrected.words?.map(\.text), ["Meet", "Jeffrey", "Thursday"])
        XCTAssertEqual(corrected.words?.last?.end ?? 0, 6.8, accuracy: 0.001)
        XCTAssertNil(segment(turns: false).correcting(turn: 1, to: "No such line"))
    }

    func testALineSavedWithoutWordsKeepsNone() throws {
        let corrected = try XCTUnwrap(segment(words: false).correcting(turn: 0, to: "Let's meet Jeffrey"))
        XCTAssertNil(corrected.words)
        // Speaker passes line the saved text up with the audio, so it's the text that counts.
        XCTAssertEqual(corrected.text, "Let's meet Jeffrey sounds good")
    }

    func testNothingChangesWithoutNewWords() {
        let original = segment()
        XCTAssertNil(original.correcting(turn: 0, to: "let's meet jeffery on thursday"))
        XCTAssertNil(original.correcting(turn: 0, to: "   "))
        XCTAssertNil(original.correcting(turn: 2, to: "No such line"))
    }

    func testASecondCorrectionKeepsWhatWasFirstHeard() throws {
        let original = segment()
        let once = try XCTUnwrap(original.correcting(turn: 0, to: "Let's meet Jeffrey"))
        let twice = try XCTUnwrap(once.correcting(turn: 1, to: "Sounds great"))
        XCTAssertEqual(twice.heardAs, original.text)
        XCTAssertEqual(twice.text, "Let's meet Jeffrey Sounds great")
        XCTAssertEqual(twice.lineText(0), "Let's meet Jeffrey")
    }

    func testACorrectedLineSurvivesSavingAndLoading() throws {
        let corrected = try XCTUnwrap(segment().correcting(turn: 0, to: "Let's meet Jeffrey"))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        XCTAssertEqual(try decoder.decode(TranscriptSegment.self, from: encoder.encode(corrected)), corrected)
    }
}

@MainActor
final class TranscriptFindTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func conversation(_ texts: [String], at offset: TimeInterval = 0) -> Library.Conversation {
        Library.Conversation(
            lines: texts.enumerated().map { index, text in
                let start = t0.addingTimeInterval(offset + Double(index) * 10)
                return Library.Line(
                    segmentId: UUID(), turnIndex: 0, start: start, end: start.addingTimeInterval(5), speaker: nil,
                    text: text, isAside: false)
            })
    }

    func testRangesIgnoreCaseAndAccents() {
        let text = "The Deck is done. Send the deck to José, then decking."
        XCTAssertEqual(TranscriptFind.ranges(of: "deck", in: text).map { String(text[$0]) }, ["Deck", "deck", "deck"])
        XCTAssertEqual(TranscriptFind.ranges(of: "jose", in: text).count, 1)
        XCTAssertTrue(TranscriptFind.ranges(of: "", in: text).isEmpty)
        XCTAssertTrue(TranscriptFind.ranges(of: "budget", in: text).isEmpty)
    }

    func testEveryMatchIsCountedInOrderAndSteppingGoesRound() {
        let first = conversation(["Is the deck ready?", "Not yet."])
        let second = conversation(["The deck, the whole deck.", "Deck's done."], at: 4000)
        let find = TranscriptFind()
        find.open()
        find.query = "deck"
        find.search([first, second])
        XCTAssertEqual(find.matches.count, 4)
        XCTAssertEqual(find.count, "1 of 4")
        XCTAssertEqual(find.current?.lineId, first.lines[0].id)
        XCTAssertEqual(find.matchedConversations, [first.id, second.id])

        find.step(1)
        find.step(1)
        XCTAssertEqual(find.current?.lineId, second.lines[0].id)
        XCTAssertEqual(find.current?.occurrence, 1)
        XCTAssertEqual(find.count, "3 of 4")
        find.step(1)
        find.step(1)
        XCTAssertEqual(find.count, "1 of 4")
        find.step(-1)
        XCTAssertEqual(find.count, "4 of 4")
        XCTAssertEqual(find.current?.lineId, second.lines[1].id)
    }

    func testTheCurrentMatchStaysWhileItStillMatches() {
        let lines = conversation(["The deck is here.", "Decide on the deck.", "Decline it."])
        let find = TranscriptFind()
        find.open()
        find.query = "de"
        find.search([lines])
        XCTAssertEqual(find.count, "1 of 5")
        find.step(1)
        find.step(1)
        XCTAssertEqual(find.current?.lineId, lines.lines[1].id)
        XCTAssertEqual(find.current?.occurrence, 1)
        // Typing on narrows the matches. The second line no longer has two, so it starts over.
        find.query = "deci"
        find.search([lines])
        XCTAssertEqual(find.count, "1 of 1")
        XCTAssertEqual(find.current?.lineId, lines.lines[1].id)
    }

    func testNoMatchesAndClosing() {
        let lines = conversation(["Nothing about it."])
        let find = TranscriptFind()
        XCTAssertNil(find.count)
        find.open()
        XCTAssertNil(find.count)
        find.query = "budget"
        find.search([lines])
        XCTAssertEqual(find.count, "No matches")
        find.step(1)
        XCTAssertNil(find.current)
        find.close()
        XCTAssertFalse(find.isActive)
        XCTAssertEqual(find.query, "")
    }

    func testMatchesAreMarkedAndTheCurrentOneStandsOut() {
        let lines = conversation(["The deck, the whole deck."])
        let find = TranscriptFind()
        find.open()
        find.query = "deck"
        find.search([lines])
        find.step(1)
        let marked = find.marked(lines.lines[0])
        XCTAssertEqual(String(marked.characters), "The deck, the whole deck.")
        let colours = marked.runs.compactMap { run in run.backgroundColor.map { (String(marked[run.range].characters), $0) } }
        XCTAssertEqual(colours.map(\.0), ["deck", "deck"])
        XCTAssertEqual(colours.map(\.1), [Theme.highlight, TranscriptFind.currentColor])
    }

    func testAMatchKnowsTheRowItsLineIsDrawnIn() {
        // Fourteen lines by one voice are drawn as a row of twelve and a row of two.
        let lines = conversation((1...14).map { "Line \($0) about the deck." })
        let find = TranscriptFind()
        find.open()
        find.query = "line 13"
        find.search([lines])
        XCTAssertEqual(find.current?.lineId, lines.lines[12].id)
        XCTAssertEqual(find.current?.rowId, lines.lines[12].id)
        find.query = "line 5"
        find.search([lines])
        XCTAssertEqual(find.current?.rowId, lines.lines[0].id)
    }
}
