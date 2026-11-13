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
