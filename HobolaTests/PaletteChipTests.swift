import SwiftUI
import XCTest

@testable import Hobola

/// Narrowing ⌘K to people with chips, and marking what a search found.
final class PaletteCompletionTests: XCTestCase {
    func testATriggerAtTheStartOfAWordPicksAPerson() {
        let at = PaletteCompletion.parse("@arc")
        XCTAssertEqual(at?.before, "")
        XCTAssertEqual(at?.kind, .with)
        XCTAssertEqual(at?.name, "arc")

        let after = PaletteCompletion.parse("pricing @Arc")
        XCTAssertEqual(after?.before, "pricing")
        XCTAssertEqual(after?.name, "Arc")

        XCTAssertEqual(PaletteCompletion.parse("from:jeff")?.kind, .said)
        XCTAssertEqual(PaletteCompletion.parse("With:jeff")?.kind, .with)
        XCTAssertEqual(PaletteCompletion.parse("@")?.name, "")
        // The part after the trigger keeps its spaces, for a full name.
        XCTAssertEqual(PaletteCompletion.parse("@archie sh")?.name, "archie sh")
    }

    func testATriggerInsideAWordIsText() {
        XCTAssertNil(PaletteCompletion.parse("moulik@proletic.co"))
        XCTAssertNil(PaletteCompletion.parse("pricing"))
        XCTAssertNil(PaletteCompletion.parse("forwith:x"))
    }

    func testTheLastTriggerIsTheOneBeingTyped() {
        let pick = PaletteCompletion.parse("@archie said from:je")
        XCTAssertEqual(pick?.before, "@archie said")
        XCTAssertEqual(pick?.kind, .said)
        XCTAssertEqual(pick?.name, "je")
    }

    func testTabTakesTheWordsThatFoundThePersonOffTheEnd() {
        XCTAssertEqual(PaletteCompletion.dropName("pricing arc", matching: "Archie Shou"), "pricing")
        XCTAssertEqual(PaletteCompletion.dropName("jeff z", matching: "Jeffrey Zang"), "")
        XCTAssertEqual(PaletteCompletion.dropName("jz", matching: "Jeffrey Zang"), "")
        XCTAssertEqual(PaletteCompletion.dropName("pricing", matching: "Archie Shou"), "pricing")
    }

    func testTheFiltersComeUpWhileTheirWordIsTyped() {
        XCTAssertEqual(PaletteCompletion.filters("from", canSay: false), [.from])
        XCTAssertEqual(PaletteCompletion.filters("pricing wi", canSay: false), [.with])
        XCTAssertEqual(PaletteCompletion.filters("Fr", canSay: false), [.from])
        // One letter, or a word that only starts the same, brings up nothing.
        XCTAssertEqual(PaletteCompletion.filters("f", canSay: false), [])
        XCTAssertEqual(PaletteCompletion.filters("fromage", canSay: false), [])
        XCTAssertEqual(PaletteCompletion.filters("", canSay: true), [])
    }

    func testSaidComesUpOnlyStraightAfterAWithChip() {
        XCTAssertEqual(PaletteCompletion.filters("sa", canSay: true), [.said])
        XCTAssertEqual(PaletteCompletion.filters("sa", canSay: false), [])
        XCTAssertEqual(PaletteCompletion.filters("pricing sa", canSay: true), [])
    }

    func testChoosingAFilterTurnsTheWordBeingTypedIntoIt() {
        XCTAssertEqual(PaletteCompletion.choose(.from, in: "fr"), "from:")
        XCTAssertEqual(PaletteCompletion.choose(.with, in: "pricing wi"), "pricing with:")
        let picking = PaletteCompletion.parse(PaletteCompletion.choose(.from, in: "pricing fro"))
        XCTAssertEqual(picking?.before, "pricing")
        XCTAssertEqual(picking?.kind, .said)
        XCTAssertEqual(picking?.name, "")
    }

    func testChipTitles() {
        let id = UUID()
        XCTAssertEqual(PaletteChip(person: id, name: "Archie Shou", isMe: false, kind: .with).title, "with Archie")
        XCTAssertEqual(PaletteChip(person: id, name: "Archie Shou", isMe: false, kind: .said).title, "Archie said")
        XCTAssertEqual(PaletteChip(person: id, name: "Speaker 46", isMe: false, kind: .with, isNamed: false).title, "with Speaker 46")
        XCTAssertEqual(PaletteChip(person: id, name: "Moulik Budhiraja", isMe: true, kind: .said).title, "I said")
        XCTAssertEqual(PaletteChip(person: id, name: "Moulik Budhiraja", isMe: true, kind: .with).title, "with me")
    }
}

final class PaletteChipListTests: XCTestCase {
    func testTextTheSlowTierWontAnswerDropsTheRowsItGaveOlderText() {
        var list = PaletteList()
        let line = PaletteList.Entry(id: "line", section: "Said")
        let archie = PaletteList.Entry(id: "archie", section: "People")
        list.type("se", instant: [], topHit: nil)
        list.land([line], for: "se")
        // Picking a person after "@" asks nothing, so nothing would ever replace the old lines.
        list.type("@arc", instant: [archie], topHit: nil, asks: false)
        XCTAssertEqual(list.entries.map(\.id), ["archie"])
        XCTAssertEqual(list.pressReturn()?.id, "archie")
    }
}

final class SearchMarksTests: XCTestCase {
    private func marked(_ text: String, _ marks: SearchMarks) -> [String] {
        marks.ranges(in: text).map { String(text[$0]) }
    }

    func testATypedWordMarksTheStartOfEachWordItBegins() {
        let marks = SearchMarks(prefixes: ["what"])
        XCTAssertEqual(marked("What flavor, whatever it was. Somewhat.", marks), ["What", "what"])
    }

    func testAFoundWordIsMarkedWholeWhateverWasTyped() {
        // "pricing" found "priced" by its stem.
        let marks = SearchMarks(prefixes: ["pricing"], words: ["priced"])
        XCTAssertEqual(marked("It was priced per seat; pricing later.", marks), ["priced", "pricing"])
    }

    func testNamesInChipsAreMarkedButDoNotChooseThePassage() {
        let marks = SearchMarks(prefixes: ["pricing"], names: ["archie"])
        XCTAssertEqual(marked("Archie on pricing", marks), ["Archie", "pricing"])
        XCTAssertFalse(marks.found.contains("Archie opened the meeting"))
        XCTAssertTrue(marks.found.contains("then pricing"))
        XCTAssertTrue(SearchMarks(names: ["archie"]).found.isEmpty)
    }

    func testAccentsAndCaseDoNotMatter() {
        XCTAssertEqual(marked("José said it", SearchMarks(prefixes: ["jose"])), ["José"])
        XCTAssertTrue(SearchMarks(words: ["cafe"]).contains("At the CAFÉ"))
        XCTAssertFalse(SearchMarks(words: ["cafe"]).contains("cafeteria"))
        XCTAssertFalse(SearchMarks().contains("anything"))
    }
}

final class SearchFilterTests: XCTestCase {
    private let archie = UUID()
    private let jeffrey = UUID()
    private let day = Date(timeIntervalSince1970: 1_800_000_000)

    private func note(_ title: String, body: String, people: [UUID]) -> SearchSource.Note {
        SearchSource.Note(
            target: .note(title.hashValue), title: title, body: body, description: "", people: [], names: [], faces: [],
            date: day, who: Set(people.map(SearchSource.token)))
    }

    private func line(_ note: Int, _ text: String, by person: UUID, at minute: Int) -> SearchSource.Line {
        SearchSource.Line(
            note: note, text: text, speakerName: "", speaker: nil, color: .secondary,
            time: day.addingTimeInterval(TimeInterval(minute * 60)), focus: nil, by: SearchSource.token(person))
    }

    private func engine() async -> SearchEngine {
        var source = SearchSource()
        source.notes = [
            note("Pricing page", body: "Show two plans.", people: [archie, jeffrey]),
            note("Pricing for schools", body: "Schools get it free.", people: [jeffrey]),
        ]
        source.lines = [
            line(0, "Nobody reads a pricing page with four tiers, so show two of them", by: jeffrey, at: 1),
            line(0, "Annual pricing goes first and monthly sits under it", by: archie, at: 2),
            line(1, "The pricing for schools should be nothing at all, honestly", by: jeffrey, at: 3),
        ]
        let engine = SearchEngine()
        await engine.index(source)
        return engine
    }

    private func with(_ people: UUID...) -> [[String]] { people.map { [SearchSource.token($0)] } }

    func testAPersonInAChipNarrowsNotesToTheOnesTheyWereIn() async {
        let engine = await engine()
        let everyone = await engine.search("pricing")
        XCTAssertEqual(everyone.notes.count, 2)
        let found = await engine.search("pricing", filter: SearchFilter(with: with(archie)))
        XCTAssertEqual(found.notes.map { String($0.title.characters) }, ["Pricing page"])
        // Lines from the notes they were in, theirs first.
        XCTAssertEqual(found.said.count, 1)
        XCTAssertEqual(found.said.first?.lines.map(\.id), [1, 0])
    }

    func testSaidKeepsOnlyTheirLines() async {
        let engine = await engine()
        let found = await engine.search("pricing", filter: SearchFilter(with: with(jeffrey), said: with(jeffrey)))
        XCTAssertEqual(found.said.flatMap(\.lines).map(\.id).sorted(), [0, 2])
        // Only what was said: no notes.
        XCTAssertTrue(found.notes.isEmpty)
    }

    func testSaidWithNoWordsListsTheirLongerLinesNewestFirst() async {
        let engine = await engine()
        let found = await engine.search("", filter: SearchFilter(with: with(jeffrey), said: with(jeffrey)))
        XCTAssertEqual(found.said.flatMap(\.lines).map(\.id), [2, 0])
        // With nobody in a chip, no words find nothing.
        let nothing = await engine.search("")
        XCTAssertTrue(nothing.isEmpty)
    }

    func testTypedWordsNeverMatchThePeopleTokens() async {
        var source = SearchSource()
        source.notes = [note("Office move", body: "Bring the kombucha.", people: [archie])]
        source.lines = [line(0, "Who brings the kombucha this time around", by: archie, at: 1)]
        let engine = SearchEngine()
        await engine.index(source)
        // Every person token starts with "p", and workspace names with "n".
        for typed in ["p", "n", "zebra p"] {
            let found = await engine.search(typed)
            XCTAssertTrue(found.isEmpty, typed)
        }
        let kombucha = await engine.search("kombucha", filter: SearchFilter(with: with(archie)))
        XCTAssertEqual(kombucha.notes.count, 1)
        XCTAssertEqual(kombucha.said.count, 1)
    }

    func testAPersonTokenIsNotStemmedIntoSomeoneElses() async {
        var source = SearchSource()
        var cooke = note("Hiring", body: "Interview loop.", people: [])
        cooke.who = [SearchSource.token(name: "Alex Cooke")]
        source.notes = [cooke]
        let engine = SearchEngine()
        await engine.index(source)
        let cook = await engine.search("interview", filter: SearchFilter(with: [[SearchSource.token(name: "Alex Cook")]]))
        XCTAssertTrue(cook.notes.isEmpty)
        let found = await engine.search("interview", filter: SearchFilter(with: [[SearchSource.token(name: "Alex Cooke")]]))
        XCTAssertEqual(found.notes.count, 1)
    }

    func testNamesWithTheSameLettersAreDifferentPeople() {
        XCTAssertNotEqual(SearchSource.token(name: "Ann Alee"), SearchSource.token(name: "Anna Lee"))
        // Case, accents and punctuation don't make another person.
        XCTAssertEqual(SearchSource.token(name: "José  Álvarez"), SearchSource.token(name: "jose alvarez"))
    }

    func testTheWordsFoundIncludeOnesMatchedByTheirStem() async {
        var source = SearchSource()
        source.notes = [note("Plans", body: "Everything was priced per seat.", people: [archie])]
        let engine = SearchEngine()
        await engine.index(source)
        let found = await engine.search("pricing ")
        XCTAssertTrue(found.found.contains("priced"), "\(found.found)")
    }
}
