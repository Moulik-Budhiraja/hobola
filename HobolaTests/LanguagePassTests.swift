import XCTest

@testable import Hobola

/// Which lines the language pass transcribes again.
final class LanguagePassDueTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var settled = start.addingTimeInterval(24 * 3600)

    private func line(at minutes: Double, language: String? = nil) -> TranscriptSegment {
        var segment = TranscriptSegment(
            id: UUID(), start: start.addingTimeInterval(minutes * 60), end: start.addingTimeInterval(minutes * 60 + 5),
            text: "okay", confidence: 1, audioFile: "")
        segment.language = language
        return segment
    }

    func testSuspectLinesAreDue() {
        let lines = [line(at: 0), line(at: 1)]
        let due = LanguagePass.due(lines, suspects: [lines[1].id: true], settled: settled)
        XCTAssertEqual(due.map(\.id), [lines[1].id])
    }

    /// Lines that read as English are checked when someone spoke Hindi or
    /// Chinese close by, before or after.
    func testLinesNearHindiOrChineseAreDue() {
        let lines = [
            line(at: 0), line(at: 15), line(at: 20, language: "hi"), line(at: 28), line(at: 31),
            line(at: 50, language: "zh"), line(at: 59), line(at: 75),
        ]
        let due = LanguagePass.due(lines, suspects: [:], settled: settled)
        XCTAssertEqual(due.map(\.id), [lines[1].id, lines[3].id, lines[6].id])
    }

    func testCheckedAndRecentLinesAreNotDue() {
        let lines = [line(at: 0, language: "hi"), line(at: 1, language: "en"), line(at: 2)]
        XCTAssertEqual(LanguagePass.due(lines, suspects: [:], settled: settled).map(\.id), [lines[2].id])
        // Still being saved.
        XCTAssertEqual(LanguagePass.due(lines, suspects: [:], settled: start.addingTimeInterval(60)).map(\.id), [])
    }

    func testNothingIsDueWithoutSuspectsOrFinds() {
        let lines = [line(at: 0), line(at: 1, language: "en")]
        XCTAssertEqual(LanguagePass.due(lines, suspects: [:], settled: settled).count, 0)
    }
}

final class LanguagePassChineseTests: XCTestCase {
    private func pieces(_ texts: [String]) -> [LanguagePass.Piece] {
        texts.enumerated().map { LanguagePass.Piece(text: $1, start: Double($0), end: Double($0) + 1) }
    }

    func testChineseReadsAsChinese() {
        XCTAssertTrue(LanguagePass.readsAsChinese(pieces(["我", "不", "知道"])))
        // Switching language midway still counts, while it's mostly Chinese.
        XCTAssertTrue(LanguagePass.readsAsChinese(pieces(["Yeah", "yeah", "会", "你", "会", "说", "中文", "吗"])))
    }

    /// English the Mandarin transcriber wrote as English isn't a rewrite.
    func testEnglishDoesNotReadAsChinese() {
        XCTAssertFalse(LanguagePass.readsAsChinese(pieces(["I", "lake", "for", "hole", "I"])))
        XCTAssertFalse(LanguagePass.readsAsChinese(pieces(["Tonto", "is", "for"])))
        XCTAssertFalse(LanguagePass.readsAsChinese(pieces(["Who", "is", "return", "吗"])))
        // English joined to Chinese with no space still counts as English.
        XCTAssertFalse(LanguagePass.readsAsChinese(pieces(["Who", "is吗"])))
        XCTAssertTrue(LanguagePass.readsAsChinese(pieces(["it's", "好吗"])))
    }
}
