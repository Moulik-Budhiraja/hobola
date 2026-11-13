import XCTest

@testable import Hobola

final class PauseScheduleTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Toronto")!
        return calendar
    }()

    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
    }

    func testTimedPauses() {
        let now = date(13, 15, 10)
        XCTAssertEqual(PauseSchedule.resumeDate(for: .halfHour, now: now, calendar: calendar), date(13, 15, 40))
        XCTAssertEqual(PauseSchedule.resumeDate(for: .hour, now: now, calendar: calendar), date(13, 16, 10))
        XCTAssertNil(PauseSchedule.resumeDate(for: .untilResumed, now: now, calendar: calendar))
    }

    func testTomorrowIsTheNextMorning() {
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(13, 15), calendar: calendar), date(14, 6))
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(13, 23, 59), calendar: calendar), date(14, 6))
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(13, 9), calendar: calendar), date(14, 6))
    }

    func testTomorrowAfterMidnightIsTheComingMorning() {
        // Still up from the night before.
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(14, 1, 30), calendar: calendar), date(14, 6))
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(14, 3, 59), calendar: calendar), date(14, 6))
    }

    func testTomorrowEarlyInTheMorningIsTheDayAfter() {
        // Up early: ten minutes from now isn't "tomorrow".
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(14, 4), calendar: calendar), date(15, 6))
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(14, 5, 50), calendar: calendar), date(15, 6))
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: date(14, 6), calendar: calendar), date(15, 6))
    }

    func testTomorrowAcrossTheClocksChanging() {
        // The clocks go back on 1 November 2026 in Toronto. It's still 6 AM.
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 31, hour: 22))!
        let morning = calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 6))!
        XCTAssertEqual(PauseSchedule.resumeDate(for: .untilTomorrow, now: now, calendar: calendar), morning)
        XCTAssertEqual(morning.timeIntervalSince(now), 9 * 3600)
    }

    func testLabel() {
        let now = date(13, 15, 10)
        XCTAssertEqual(
            PauseSchedule.label(until: date(13, 15, 40), now: now, calendar: calendar), "Until \(Format.time(date(13, 15, 40)))")
        XCTAssertEqual(PauseSchedule.label(until: date(14, 6), now: now, calendar: calendar), "Until tomorrow")
        // Once it's the same day, it says when.
        XCTAssertEqual(
            PauseSchedule.label(until: date(14, 6), now: date(14, 0, 30), calendar: calendar), "Until \(Format.time(date(14, 6)))")
        // Half an hour that runs past midnight isn't "tomorrow".
        XCTAssertEqual(
            PauseSchedule.label(until: date(14, 0, 20), now: date(13, 23, 50), calendar: calendar),
            "Until \(Format.time(date(14, 0, 20)))")
    }

    func testRestoringAtLaunch() {
        let now = date(13, 15)
        // Not paused.
        XCTAssertFalse(PauseSchedule.restored(paused: false, until: nil, now: now).paused)
        XCTAssertNil(PauseSchedule.restored(paused: false, until: date(13, 16), now: now).until)
        // Paused until resumed stays paused.
        XCTAssertTrue(PauseSchedule.restored(paused: true, until: nil, now: now).paused)
        // A pause still running carries on to the same time.
        let running = PauseSchedule.restored(paused: true, until: date(13, 15, 30), now: now)
        XCTAssertTrue(running.paused)
        XCTAssertEqual(running.until, date(13, 15, 30))
        // One that ran out while the app was closed is over.
        let over = PauseSchedule.restored(paused: true, until: date(13, 14, 59), now: now)
        XCTAssertFalse(over.paused)
        XCTAssertNil(over.until)
        XCTAssertFalse(PauseSchedule.restored(paused: true, until: now, now: now).paused)
    }
}
