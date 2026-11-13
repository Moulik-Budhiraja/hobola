import XCTest

@testable import Hobola

final class CallSkipTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)
    private let zoom = CallApp.catalog.first { $0.id == "zoom" }!
    private let teams = CallApp.catalog.first { $0.id == "teams" }!
    private let whatsapp = CallApp.catalog.first { $0.id == "whatsapp" }!

    /// Runs detection over which apps hold the microphone at each second, and
    /// the skip over the events that come out. Returns whether the call going
    /// on after each step is left unrecorded.
    private func follow(
        _ steps: [(TimeInterval, [CallApp])], detection: inout CallDetection, skip: inout CallSkip,
        neverRecord: Set<String> = [], stopAt: TimeInterval? = nil
    ) -> [Bool] {
        steps.map { seconds, apps in
            for event in detection.update(apps: apps, now: t0.addingTimeInterval(seconds)) {
                _ = skip.handle(event, neverRecord: neverRecord)
            }
            if seconds == stopAt, let call = detection.call { skip.stop(call) }
            return skip.isSkipping(detection.call)
        }
    }

    func testCallsAreRecordedUntilStopped() {
        var detection = CallDetection()
        var skip = CallSkip()
        XCTAssertEqual(
            follow([(0, [zoom]), (1, [zoom]), (60, [zoom])], detection: &detection, skip: &skip), [false, false, false])
        XCTAssertNotNil(detection.call)
    }

    func testStoppedCallStaysStoppedAsItMovesBetweenApps() {
        var detection = CallDetection()
        var skip = CallSkip()
        let skipped = follow(
            [
                (0, [zoom]), (1, [zoom]),
                // Stopped here.
                (60, [zoom]),
                // Zoom lets go, and Teams picks the call up inside the 12 seconds.
                (120, []), (128, [teams]), (300, [teams]),
            ], detection: &detection, skip: &skip, stopAt: 60)
        XCTAssertEqual(skipped, [false, false, true, true, true, true])
        XCTAssertEqual(detection.call?.apps, [zoom, teams])
    }

    func testRecordingComesBackWhenTheCallEnds() {
        var detection = CallDetection()
        var skip = CallSkip()
        _ = follow([(0, [zoom]), (1, [zoom])], detection: &detection, skip: &skip, stopAt: 1)
        XCTAssertTrue(skip.isSkipping(detection.call))
        // Nobody holds the microphone for 12 seconds: the call is over.
        _ = follow([(100, []), (113, [])], detection: &detection, skip: &skip)
        XCTAssertNil(detection.call)
        XCTAssertNil(skip.skippedCall)
        // The next call is recorded.
        XCTAssertEqual(follow([(200, [zoom]), (201, [zoom])], detection: &detection, skip: &skip), [false, false])
        XCTAssertNotNil(detection.call)
    }

    func testNeverRecordedAppIsSkippedFromTheStart() {
        var detection = CallDetection()
        var skip = CallSkip()
        let skipped = follow(
            [(0, [whatsapp]), (1, [whatsapp]), (30, [whatsapp])], detection: &detection, skip: &skip,
            neverRecord: ["whatsapp"])
        XCTAssertEqual(skipped, [false, true, true])
    }

    func testOtherAppsAreStillRecorded() {
        var detection = CallDetection()
        var skip = CallSkip()
        let skipped = follow([(0, [zoom]), (1, [zoom])], detection: &detection, skip: &skip, neverRecord: ["whatsapp"])
        XCTAssertEqual(skipped, [false, false])
    }

    func testNeverRecordedAppJoiningStopsTheCall() {
        var detection = CallDetection()
        var skip = CallSkip()
        let skipped = follow(
            [
                (0, [zoom]), (1, [zoom]),
                // The call moves to WhatsApp, then back to Zoom. It stays unrecorded.
                (60, []), (65, [whatsapp]), (120, []), (125, [zoom]),
            ], detection: &detection, skip: &skip, neverRecord: ["whatsapp"])
        XCTAssertEqual(skipped, [false, false, false, true, true, true])
    }

    func testExcludesLooksAtAppsOnTheCallNow() {
        let call = CallDetection.Call(startedAt: t0, apps: [whatsapp, zoom], activeApps: [zoom])
        XCTAssertFalse(CallSkip.excludes(call, neverRecord: ["whatsapp"]))
        XCTAssertTrue(CallSkip.excludes(call, neverRecord: ["zoom"]))
        XCTAssertFalse(CallSkip.excludes(call, neverRecord: []))
    }

    func testChoicesPutRecordedAppsFirst() {
        let known = [zoom, teams, whatsapp] + CallApp.catalog.filter { $0.id == "facetime" || $0.id == "chrome" }
        let choices = CallSkip.choices(
            known: known,
            // Newest first. Helpers count as their app, and each app is listed once.
            recorded: ["net.whatsapp.WhatsApp", "us.zoom.xos", "net.whatsapp.WhatsApp", "com.example.unknown"],
            excluded: ["zoom"],
            // Chrome is installed, Teams isn't.
            isInstalled: { $0.id == "chrome" })
        XCTAssertEqual(choices.recent.map(\.id), ["whatsapp"])
        // FaceTime is part of macOS, so it's always offered.
        XCTAssertEqual(choices.others.map(\.id), ["chrome", "facetime"])
    }
}
