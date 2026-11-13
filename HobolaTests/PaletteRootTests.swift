import XCTest

@testable import Hobola

final class PaletteMatchTests: XCTestCase {
    private func score(_ typed: String, _ name: String) -> Int? {
        PaletteMatch.score(PaletteMatch.words(typed), in: PaletteMatch.Name(name))
    }

    func testAWholeNameBeatsItsStartWhichBeatsWordStartsAndInitials() {
        XCTAssertEqual(score("jeffrey zang", "Jeffrey Zang"), PaletteMatch.exact)
        XCTAssertEqual(score("jeff", "Jeffrey Zang"), PaletteMatch.namePrefix)
        XCTAssertEqual(score("zang", "Jeffrey Zang"), PaletteMatch.wordPrefix)
        XCTAssertEqual(score("z j", "Jeffrey Zang"), PaletteMatch.wordPrefix)
        XCTAssertEqual(score("jz", "Jeffrey Zang"), PaletteMatch.initials)
    }

    func testWhatDoesNotFit() {
        XCTAssertNil(score("effrey", "Jeffrey Zang"))
        XCTAssertNil(score("jeff x", "Jeffrey Zang"))
        XCTAssertNil(score("", "Jeffrey Zang"))
        // One letter is never initials, and one word has none.
        XCTAssertNil(score("z", "Archie Shou"))
        XCTAssertNil(score("ar", "Jeffrey"))
    }

    func testAVoiceIsFoundByItsNumberAndAccentsAreIgnored() {
        XCTAssertEqual(score("44", "Speaker 44"), PaletteMatch.wordPrefix)
        XCTAssertEqual(score("jose", "José Álvarez"), PaletteMatch.namePrefix)
    }
}

final class PaletteRankingTests: XCTestCase {
    private func setting(_ toggle: PaletteSetting.Switch) -> PaletteItem {
        PaletteItem(kind: .setting(PaletteSetting(toggle: toggle, section: toggle.section)), section: "Settings")
    }

    private func command(_ command: PaletteCommand) -> PaletteItem {
        PaletteItem(kind: .command(command), section: "Commands")
    }

    private func space(_ name: String) -> PaletteItem {
        PaletteItem(kind: .space(.space, name: name, symbol: "lock"), section: "Spaces")
    }

    func testTheBestMatchIsTheTopHitWhateverItsKind() {
        var index = PaletteIndex()
        index.add(command(.currentConversation), name: "Go to Current Conversation")
        index.add(setting(.launchAtLogin), name: "Launch at login")
        index.add(space("Product launch"), name: "Product launch")
        let found = index.match("launch")
        // The setting starts with the word; the space only has it.
        XCTAssertEqual(found.top?.id, setting(.launchAtLogin).id)
        XCTAssertEqual(Set(found.rows.map(\.id)), [setting(.launchAtLogin).id, space("Product launch").id])
    }

    func testBetweenEqualMatchesTheEarlierSectionIsTheTopHit() {
        var index = PaletteIndex()
        index.add(space("Record shop"), name: "Record shop")
        index.add(setting(.recordCalls), name: "Record calls")
        XCTAssertEqual(index.match("record").top?.id, setting(.recordCalls).id)
    }

    func testEachSectionShowsOnlyItsBest() {
        var index = PaletteIndex()
        for number in 1...9 { index.add(space("Team \(number)"), name: "Team \(number)") }
        XCTAssertEqual(index.match("team").rows.count, PaletteIndex.limits["Spaces"])
    }

    func testOnlyTheInstantTierIsTheTopHitAndSectionsKeepTheirOrder() {
        var list = PaletteList()
        let person = PaletteList.Entry(id: "person", section: "People")
        let setting = PaletteList.Entry(id: "setting", section: "Settings")
        let title = PaletteList.Entry(id: "title", section: "Notes")
        list.type("pri", instant: [setting, title, person], topHit: setting)
        // Sections in their fixed order under the top hit, not in the order given.
        XCTAssertEqual(list.entries.map(\.id), ["setting", "person", "title"])

        let body = PaletteList.Entry(id: "body", section: "Notes")
        let said = PaletteList.Entry(id: "said", section: "Said")
        list.land([said, body, title], for: "pri")
        // Slow rows land below the instant rows of their section, and never first.
        XCTAssertEqual(list.entries.map(\.id), ["setting", "person", "title", "body", "said"])
        XCTAssertEqual(list.selected?.id, "setting")
        XCTAssertEqual(list.entries.filter(\.isSlow).map(\.id), ["body", "said"])
    }

    func testWithNothingTypedTheRowsStayAsGiven() {
        var list = PaletteList()
        let now = PaletteList.Entry(id: "now", section: "Now")
        let voice = PaletteList.Entry(id: "voice", section: "Not named yet")
        let recent = PaletteList.Entry(id: "recent", section: "Recent")
        list.type("", instant: [now, voice, recent], topHit: nil)
        XCTAssertEqual(list.entries.map(\.id), ["now", "voice", "recent"])
        XCTAssertEqual(list.selected?.id, "now")
        XCTAssertEqual(list.pressReturn()?.id, "now")
    }
}

final class PaletteReturnTests: XCTestCase {
    private let person = PaletteList.Entry(id: "person", section: "People")
    private let oldLine = PaletteList.Entry(id: "old", section: "Said")
    private let newLine = PaletteList.Entry(id: "new", section: "Said")

    func testReturnOnAnInstantRowActsAtOnce() {
        var list = PaletteList()
        list.type("arc", instant: [person], topHit: person)
        // The slow tier hasn't answered yet, and it doesn't matter.
        XCTAssertEqual(list.pressReturn()?.id, "person")
        XCTAssertFalse(list.isWaitingForReturn)
    }

    func testReturnOnARowFromAnOlderQueryWaitsForTheCurrentOne() {
        var list = PaletteList()
        list.type("pri", instant: [], topHit: nil)
        list.land([oldLine], for: "pri")
        // Another letter: the old line is still listed until the new answer lands.
        list.type("pric", instant: [], topHit: nil)
        XCTAssertEqual(list.entries.map(\.id), ["old"])
        XCTAssertNil(list.pressReturn())
        XCTAssertTrue(list.isWaitingForReturn)
        // The answer for the text as typed is what Return acts on.
        XCTAssertEqual(list.land([newLine], for: "pric")?.id, "new")
        XCTAssertFalse(list.isWaitingForReturn)
    }

    func testReturnBeforeAnyResultsWaitsAndAnAnswerToOlderTextIsDropped() {
        var list = PaletteList()
        list.type("pricing", instant: [], topHit: nil)
        XCTAssertNil(list.pressReturn())
        XCTAssertNil(list.land([oldLine], for: "pricin"))
        XCTAssertTrue(list.entries.isEmpty)
        XCTAssertEqual(list.land([newLine], for: "pricing")?.id, "new")
    }

    func testTypingAgainDropsAWaitingReturn() {
        var list = PaletteList()
        list.type("pri", instant: [], topHit: nil)
        XCTAssertNil(list.pressReturn())
        list.type("pric", instant: [], topHit: nil)
        XCTAssertNil(list.land([newLine], for: "pric"))
    }

    func testReturnOnACurrentSlowRowActsAtOnce() {
        var list = PaletteList()
        list.type("pri", instant: [person], topHit: person)
        list.land([newLine], for: "pri")
        list.move(1)
        XCTAssertEqual(list.pressReturn()?.id, "new")
    }

    func testTheSelectionIsPinnedAfterArrowing() {
        var list = PaletteList()
        let other = PaletteList.Entry(id: "other", section: "People")
        list.type("a", instant: [person, other], topHit: person)
        list.move(1)
        XCTAssertEqual(list.selected?.id, "other")
        // Rows landing, and the data changing under the same text, leave it on that row.
        list.land([newLine], for: "a")
        XCTAssertEqual(list.selected?.id, "other")
        let earlier = PaletteList.Entry(id: "earlier", section: "People")
        list.refresh(instant: [earlier, person, other], topHit: earlier)
        XCTAssertEqual(list.selected?.id, "other")
        // A keystroke puts it back on the top hit.
        list.type("ar", instant: [person, other], topHit: person)
        XCTAssertEqual(list.selected?.id, "person")
    }

    func testWhenThePinnedRowGoesTheNextOneIsSelected() {
        var list = PaletteList()
        let a = PaletteList.Entry(id: "a", section: "People")
        let b = PaletteList.Entry(id: "b", section: "People")
        let c = PaletteList.Entry(id: "c", section: "People")
        list.type("s", instant: [a, b, c], topHit: a)
        list.move(1)
        // b was merged or discarded: the row that took its place is selected.
        list.refresh(instant: [a, c], topHit: a)
        XCTAssertEqual(list.selected?.id, "c")
    }

    func testJumpingBetweenSections() {
        var list = PaletteList()
        let other = PaletteList.Entry(id: "other", section: "People")
        let setting = PaletteList.Entry(id: "setting", section: "Settings")
        list.type("a", instant: [person, other, setting], topHit: nil)
        list.land([newLine], for: "a")
        list.jumpSection(1)
        XCTAssertEqual(list.selected?.id, "new")
        list.jumpSection(1)
        XCTAssertEqual(list.selected?.id, "setting")
        list.jumpSection(-1)
        XCTAssertEqual(list.selected?.id, "new")
    }

    func testTheSectionUnderTheTopHitIsNotJumpedOver() {
        var list = PaletteList()
        let other = PaletteList.Entry(id: "other", section: "People")
        let setting = PaletteList.Entry(id: "setting", section: "Settings")
        list.type("a", instant: [person, other, setting], topHit: person)
        list.jumpSection(1)
        XCTAssertEqual(list.selected?.id, "other")
        list.jumpSection(1)
        XCTAssertEqual(list.selected?.id, "setting")
        list.jumpSection(-1)
        XCTAssertEqual(list.selected?.id, "other")
        list.jumpSection(-1)
        XCTAssertEqual(list.selected?.id, "person")
    }
}

final class PanelUndoTests: XCTestCase {
    private func undoesChange(canUndo: Bool = true, isEmpty: Bool = false, isOpen: Bool = true, hasChange: Bool = true, newest: Bool) -> Bool {
        PanelUndo.undoesChange(
            fieldCanUndo: canUndo, fieldIsEmpty: isEmpty, isPanelOpen: isOpen, hasChange: hasChange, changeIsNewest: newest)
    }

    func testAChangeMadeFromASearchIsUndoneBeforeTheTyping() {
        XCTAssertTrue(undoesChange(newest: true))
        XCTAssertTrue(undoesChange(isEmpty: true, newest: false))
    }

    func testTypingAfterAChangeIsUndoneFirst() {
        XCTAssertFalse(undoesChange(newest: false))
    }

    func testAFieldOutsideThePanelKeepsItsOwnUndo() {
        XCTAssertFalse(undoesChange(isOpen: false, newest: true))
        XCTAssertFalse(undoesChange(hasChange: false, newest: false))
        XCTAssertTrue(undoesChange(canUndo: false, isOpen: false, hasChange: false, newest: false))
    }
}

final class SnippetTests: XCTestCase {
    private let line = "so the thing I keep coming back to is that the pricing page never says what a seat costs at all"

    /// Where the match is in the cut line, in characters.
    private func matchEnd(_ word: String, in text: String) -> Int {
        let start = text.distance(from: text.startIndex, to: text.range(of: word)!.lowerBound)
        let cut = Snippet.window(text, matchStart: start, matchEnd: start + word.count)
        return cut.distance(from: cut.startIndex, to: cut.range(of: word)!.upperBound)
    }

    func testAnEarlyMatchLeavesTheLineAsItIs() {
        let start = line.distance(from: line.startIndex, to: line.range(of: "thing")!.lowerBound)
        XCTAssertEqual(Snippet.window(line, matchStart: start, matchEnd: start + 5), line)
    }

    func testAMatchInTheMiddleAndAtTheEndIsInsideTheRow() {
        for word in ["pricing", "seat", "all"] {
            let start = line.distance(from: line.startIndex, to: line.range(of: word)!.lowerBound)
            let cut = Snippet.window(line, matchStart: start, matchEnd: start + word.count)
            XCTAssertTrue(cut.hasPrefix("…"), word)
            XCTAssertLessThanOrEqual(matchEnd(word, in: line), Snippet.width, word)
        }
    }

    func testTheCutLandsOnTheStartOfAWord() {
        let start = line.distance(from: line.startIndex, to: line.range(of: "pricing")!.lowerBound)
        let cut = Snippet.window(line, matchStart: start, matchEnd: start + 7)
        XCTAssertEqual(cut, "…that the pricing page never says what a seat costs at all")
    }

    func testAMarkedLineIsCutTheSameWay() {
        let marked = line.replacingOccurrences(of: "pricing", with: "\(SearchEngine.start)pricing\(SearchEngine.end)")
        let cut = SearchEngine.windowed(marked)
        XCTAssertTrue(cut.hasPrefix("…that the \(SearchEngine.start)pricing\(SearchEngine.end) page"))
        let early = "pricing is the thing".replacingOccurrences(of: "pricing", with: "\(SearchEngine.start)pricing\(SearchEngine.end)")
        XCTAssertEqual(SearchEngine.windowed(early), early)
    }
}

final class OpensLogTests: XCTestCase {
    func testTheNewestOpenIsFirstAndANoteIsListedOnce() {
        var log = OpensLog(url: nil)
        log.record(.note(1))
        log.record(.shared("abc"))
        log.record(.note(1))
        XCTAssertEqual(log.opens.map(\.key), ["note:1", "shared:abc"])
        XCTAssertEqual(OpensLog.target("shared:abc"), .shared("abc"))
        XCTAssertEqual(OpensLog.target("note:1"), .note(1))
    }

    func testOnlyTheLastFiftyAreKeptAndUnsortedSpeechIsNotANote() {
        var log = OpensLog(url: nil)
        for id in 1...60 { log.record(.note(id)) }
        log.record(.note(Library.unsortedId))
        XCTAssertEqual(log.opens.count, OpensLog.limit)
        XCTAssertEqual(log.opens.first?.key, "note:60")
    }

    func testItIsSavedAndReadBack() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("opens-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var log = OpensLog(url: url)
        log.record(.note(7))
        XCTAssertEqual(OpensLog(url: url).opens.map(\.key), ["note:7"])
    }
}
