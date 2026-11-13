import XCTest

@testable import Hobola

@MainActor
final class NavigationTests: XCTestCase {
    func testBackAndForwardWalkTheSamePages() {
        let navigation = Navigation()
        XCTAssertFalse(navigation.canGoBack)
        XCTAssertFalse(navigation.canGoForward)
        navigation.push(.note(1))
        navigation.push(.note(2))
        XCTAssertTrue(navigation.canGoBack)

        navigation.goBack()
        XCTAssertEqual(navigation.current, .note(1))
        navigation.goBack()
        XCTAssertEqual(navigation.current, .home)
        XCTAssertFalse(navigation.canGoBack)
        XCTAssertTrue(navigation.canGoForward)

        navigation.forward()
        XCTAssertEqual(navigation.current, .note(1))
        navigation.forward()
        XCTAssertEqual(navigation.current, .note(2))
        XCTAssertFalse(navigation.canGoForward)
        navigation.forward()
        XCTAssertEqual(navigation.current, .note(2))
        XCTAssertEqual(navigation.path, [.home, .note(1), .note(2)])
    }

    func testOpeningAPageDropsWhatWasAhead() {
        let navigation = Navigation()
        navigation.push(.note(1))
        navigation.back()
        XCTAssertEqual(navigation.ahead, [.note(1)])
        navigation.push(.note(2))
        XCTAssertFalse(navigation.canGoForward)

        navigation.back()
        navigation.select(.people)
        XCTAssertFalse(navigation.canGoForward)
    }

    func testBackAtHomeDoesNothing() {
        let navigation = Navigation()
        navigation.goBack()
        XCTAssertEqual(navigation.path, [.home])
        XCTAssertFalse(navigation.canGoForward)
    }

    func testBackFromAPersonOpenedAloneGoesToPeopleAndForwardReturns() {
        let navigation = Navigation()
        let id = UUID()
        navigation.select(.person(id))
        XCTAssertTrue(navigation.canGoBack)
        navigation.goBack()
        XCTAssertEqual(navigation.current, .people)
        navigation.forward()
        XCTAssertEqual(navigation.path, [.people, .person(id)])
    }

    func testBackFromASearchResultReturnsToTheSearchThenLeavesIt() {
        let navigation = Navigation()
        navigation.query = "deck"
        navigation.push(.note(4))
        XCTAssertEqual(navigation.query, "")
        XCTAssertEqual(navigation.current, .note(4))

        navigation.goBack()
        XCTAssertEqual(navigation.query, "deck")
        XCTAssertEqual(navigation.current, .home)
        XCTAssertTrue(navigation.canGoBack)
        XCTAssertEqual(navigation.ahead, [.note(4)])

        // Forward from the results opens the note over the search again.
        navigation.forward()
        XCTAssertEqual(navigation.current, .note(4))
        XCTAssertEqual(navigation.query, "")
        navigation.goBack()
        XCTAssertEqual(navigation.query, "deck")

        // Back again leaves the search, and the note is still ahead.
        navigation.goBack()
        XCTAssertEqual(navigation.query, "")
        XCTAssertEqual(navigation.current, .home)
        navigation.forward()
        XCTAssertEqual(navigation.path, [.home, .note(4)])
    }

    func testASearchResultOnThePageItWasSearchedFromIsStillAhead() {
        let navigation = Navigation()
        navigation.push(.note(4))
        navigation.query = "deck"
        navigation.push(.note(4))
        navigation.goBack()
        XCTAssertEqual(navigation.query, "deck")
        XCTAssertEqual(navigation.ahead, [.note(4)])
    }

    func testForwardReturnsToSettings() {
        let navigation = Navigation()
        navigation.push(.note(1))
        navigation.openSettings(.advanced)
        navigation.goBack()
        XCTAssertEqual(navigation.current, .note(1))
        navigation.forward()
        XCTAssertEqual(navigation.current, .settings(.advanced))
        XCTAssertEqual(navigation.path, [.home, .note(1), .settings(.advanced)])
    }

    func testLeavingADeletedNoteTakesItOutOfForward() {
        let navigation = Navigation()
        navigation.push(.note(1))
        navigation.push(.note(2))
        navigation.leave(.note(2))
        XCTAssertEqual(navigation.current, .note(1))
        XCTAssertFalse(navigation.canGoForward)

        // Deleted from a list, while it was only ahead.
        navigation.push(.note(3))
        navigation.goBack()
        navigation.leave(.note(3))
        XCTAssertEqual(navigation.current, .note(1))
        XCTAssertFalse(navigation.canGoForward)
    }

    func testSearchFromSettingsLeavesSettingsFirst() {
        let navigation = Navigation()
        navigation.openSettings()
        navigation.focusSearch()
        XCTAssertEqual(navigation.current, .home)
        XCTAssertEqual(navigation.searchRequests, 1)
    }
}
