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

    func testLeavingADeletedNoteTakesItOutOfBackEverywhere() {
        let navigation = Navigation()
        navigation.push(.note(1))
        navigation.push(.note(2))
        navigation.push(.note(1))
        navigation.leave(.note(1))
        XCTAssertEqual(navigation.path, [.home, .note(2)])
        navigation.goBack()
        XCTAssertEqual(navigation.current, .home)

        // Opened alone from the sidebar.
        navigation.select(.note(3))
        navigation.leave(.note(3))
        XCTAssertEqual(navigation.path, [.home])
    }
}
