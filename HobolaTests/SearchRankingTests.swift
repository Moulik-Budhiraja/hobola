import SwiftUI
import XCTest

@testable import Hobola

/// The order ⌘K's slow tier puts notes and lines in.
final class SearchRankingTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func daysAgo(_ days: Double) -> Date { now.addingTimeInterval(-days * 86_400) }

    private func note(_ title: String, description: String = "", body: String = "", days: Double) -> SearchSource.Note {
        SearchSource.Note(
            target: .note(title.hashValue), title: title, body: body, description: description, people: [], names: [],
            faces: [], date: daysAgo(days))
    }

    private func line(_ note: Int, _ text: String, days: Double) -> SearchSource.Line {
        SearchSource.Line(
            note: note, text: text, speakerName: "", speaker: nil, color: .secondary, time: daysAgo(days), focus: nil)
    }

    private func titles(_ query: String, _ source: SearchSource) async -> [String] {
        let engine = SearchEngine()
        await engine.index(source)
        return await engine.search(query, now: now).notes.map { String($0.title.characters) }
    }

    func testANoteNamedForTheWordsThenOneAboutThemThenOneThatMentionsThem() async {
        var source = SearchSource()
        source.notes = [
            note("Staging branches", body: "Ship the update after lunch, then tag it.", days: 0),
            note("Weak keys", description: "Rotating keys and the update that broke them", days: 30),
            note("Windows update", body: "Mostly done.", days: 60),
        ]
        let found = await titles("update", source)
        XCTAssertEqual(found, ["Windows update", "Weak keys", "Staging branches"])
    }

    func testAmongPassingMentionsTheRecentOneComesFirst() async {
        var source = SearchSource()
        // bm25 alone puts the short note first, whenever it was.
        source.notes = [
            note("Short and old", body: "An update.", days: 30),
            note(
                "Long and new",
                body: "We went through the onboarding flow, the pricing page, the release notes and one update to the installer.",
                days: 1),
        ]
        let found = await titles("update", source)
        XCTAssertEqual(found, ["Long and new", "Short and old"])
    }

    func testAMuchBetterMatchStillBeatsOneAFewDaysNewer() async {
        var source = SearchSource()
        source.notes = [
            note("Monday", body: "One update to the installer, among other things we covered that morning.", days: 0),
            note("Last week", body: "The update, the update's notes, when the update ships, and who signs the update.", days: 3),
        ]
        let found = await titles("update", source)
        XCTAssertEqual(found, ["Last week", "Monday"])
    }

    func testEveryWordInTheTitleBeatsSomeOfThem() async {
        var source = SearchSource()
        source.notes = [
            note("Windows rollout", body: "The update goes out Friday.", days: 0),
            note("Scout check and Windows update", days: 10),
        ]
        let found = await titles("windows update", source)
        XCTAssertEqual(found, ["Scout check and Windows update", "Windows rollout"])
    }

    func testRecentLinesComeFirst() async {
        var source = SearchSource()
        source.notes = [note("Old call", days: 40), note("Today", days: 0)]
        source.lines = [
            line(0, "The update.", days: 40),
            line(1, "I think the update should wait until the installer and the release notes are both ready", days: 0),
        ]
        let engine = SearchEngine()
        await engine.index(source)
        let said = await engine.search("update", now: now).said
        XCTAssertEqual(said.map(\.title), ["Today", "Old call"])
        XCTAssertEqual(said.first?.lines.first?.full.characters.contains("installer"), true)
    }

    func testALinesRowIDKeepsItsIndexAndPutsNewerLinesFirst() {
        let row = SearchEngine.lineRow(70_000, now)
        XCTAssertEqual(SearchEngine.lineIndex(row), 70_000)
        XCTAssertLessThan(row, SearchEngine.lineRow(0, daysAgo(1)))
        XCTAssertEqual(SearchEngine.lineIndex(SearchEngine.lineRow(0, .distantPast)), 0)
    }

    func testFreshnessHalvesEveryTwoWeeksAtFirst() {
        XCTAssertEqual(SearchEngine.freshness(now, now: now), 1)
        XCTAssertEqual(SearchEngine.freshness(daysAgo(14), now: now), 0.5, accuracy: 0.001)
        XCTAssertEqual(SearchEngine.freshness(daysAgo(42), now: now), 0.25, accuracy: 0.001)
        // A date ahead of the clock counts as today.
        XCTAssertEqual(SearchEngine.freshness(now.addingTimeInterval(3_600), now: now), 1)
    }
}
