import XCTest

@testable import Hobola

final class CallAppTests: XCTestCase {
    func testNativeCallApps() {
        XCTAssertEqual(CallApp.matching(bundleID: "us.zoom.xos", extra: [])?.id, "zoom")
        XCTAssertEqual(CallApp.matching(bundleID: "com.microsoft.teams2", extra: [])?.id, "teams")
        XCTAssertEqual(CallApp.matching(bundleID: "com.tinyspeck.slackmacgap", extra: [])?.id, "slack")
        XCTAssertEqual(CallApp.matching(bundleID: "com.hnc.Discord", extra: [])?.id, "discord")
        XCTAssertEqual(CallApp.matching(bundleID: "net.whatsapp.WhatsApp", extra: [])?.id, "whatsapp")
    }

    func testSystemCallsRunInDaemons() {
        // FaceTime's audio runs in avconferenced, phone calls in callservicesd.
        XCTAssertEqual(CallApp.matching(bundleID: "com.apple.avconferenced", extra: [])?.id, "facetime")
        XCTAssertEqual(CallApp.matching(bundleID: "com.apple.TelephonyUtilities", extra: [])?.id, "phone")
    }

    func testHelpersBelongToTheirApp() {
        // A helper's own bundle ID extends its app's.
        XCTAssertEqual(CallApp.matching(bundleID: "com.google.Chrome.helper", extra: [])?.id, "chrome")
        XCTAssertEqual(CallApp.matching(bundleID: "com.tinyspeck.slackmacgap.helper", extra: [])?.id, "slack")
        // Safari's audio runs in WebKit's shared process; the responsible app decides.
        XCTAssertEqual(
            CallApp.matching(bundleID: "com.apple.WebKit.GPU", appBundleID: "com.apple.Safari", extra: [])?.id, "safari")
        XCTAssertNil(CallApp.matching(bundleID: "com.apple.WebKit.GPU", appBundleID: "com.apple.mail", extra: []))
    }

    func testPrefixNeedsADot() {
        XCTAssertNil(CallApp.matching(bundleID: "com.google.Chromecast", extra: []))
        XCTAssertNil(CallApp.matching(bundleID: "us.zoom.xosx", extra: []))
    }

    func testOtherMicrophoneUsersAreNotCalls() {
        for bundleID in ["com.apple.VoiceMemos", "com.apple.CoreSpeech", "com.apple.QuickTimePlayerX", "com.obsproject.obs-studio"] {
            XCTAssertNil(CallApp.matching(bundleID: bundleID, extra: []), bundleID)
        }
    }

    func testExtraBundleIDs() {
        XCTAssertEqual(CallApp.matching(bundleID: "com.example.caller", extra: ["com.example.caller"])?.kind, .app)
    }

    func testWebServiceFromWindowTitles() {
        XCTAssertEqual(CallApp.webService(in: ["Meet - abc-defg-hij"]), "Google Meet")
        XCTAssertEqual(CallApp.webService(in: ["Inbox", "Weekly sync | Microsoft Teams"]), "Microsoft Teams")
        XCTAssertNil(CallApp.webService(in: ["YouTube"]))
        let chrome = CallApp.catalog.first { $0.id == "chrome" }!
        XCTAssertEqual(chrome.label(windowTitles: ["Meet - abc-defg-hij"]), "Google Meet")
        XCTAssertEqual(chrome.label(windowTitles: []), "Chrome")
        let zoom = CallApp.catalog.first { $0.id == "zoom" }!
        XCTAssertEqual(zoom.label(windowTitles: ["Meet - abc"]), "Zoom")
    }
}

final class CallDetectionTests: XCTestCase {
    private let ownPID: Int32 = 100
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func process(
        _ id: UInt32, pid: Int32, _ bundleID: String, app: String? = nil, input: Bool = false, output: Bool = false
    ) -> AudioProcess {
        AudioProcess(
            objectID: id, pid: pid, bundleID: bundleID, appBundleID: app, isRunningInput: input, isRunningOutput: output)
    }

    private var zoom: CallApp { CallApp.catalog.first { $0.id == "zoom" }! }
    private var chrome: CallApp { CallApp.catalog.first { $0.id == "chrome" }! }

    func testAppsOnCallSkipsOwnProcessAndOutputOnly() {
        let processes = [
            process(1, pid: ownPID, "dev.moulik.hobola", input: true),
            process(2, pid: 200, "us.zoom.xos", output: true),
            process(3, pid: 300, "com.google.Chrome.helper", app: "com.google.Chrome", input: true),
            process(4, pid: 400, "com.apple.VoiceMemos", input: true),
        ]
        XCTAssertEqual(CallDetection.appsOnCall(processes, excludingPID: ownPID), [chrome])
    }

    func testStartsOnlyAfterTheDelay() {
        var detection = CallDetection()
        XCTAssertEqual(detection.update(apps: [zoom], now: t0), [])
        XCTAssertEqual(detection.nextDeadline, t0.addingTimeInterval(CallDetection.startDelay))
        let events = detection.update(apps: [zoom], now: t0.addingTimeInterval(CallDetection.startDelay))
        guard case .started(let call) = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(call.apps, [zoom])
    }

    func testAMomentOnTheMicrophoneIsNotACall() {
        var detection = CallDetection()
        _ = detection.update(apps: [zoom], now: t0)
        XCTAssertEqual(detection.update(apps: [], now: t0.addingTimeInterval(0.5)), [])
        XCTAssertEqual(detection.update(apps: [zoom], now: t0.addingTimeInterval(1)), [])
        XCTAssertEqual(detection.update(apps: [zoom], now: t0.addingTimeInterval(2)), [])
        XCTAssertNil(detection.call)
    }

    func testEndsAfterTheGrace() {
        var detection = started(with: [zoom])
        let stop = t0.addingTimeInterval(60)
        XCTAssertEqual(detection.update(apps: [zoom], now: stop), [])
        XCTAssertEqual(detection.update(apps: [], now: stop.addingTimeInterval(1)), [])
        XCTAssertEqual(detection.nextDeadline, stop.addingTimeInterval(CallDetection.endGrace))
        let events = detection.update(apps: [], now: stop.addingTimeInterval(CallDetection.endGrace))
        guard case .ended(_, let lastActive) = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(lastActive, stop)
        XCTAssertNil(detection.call)
    }

    func testBriefDropKeepsTheCall() {
        var detection = started(with: [zoom])
        XCTAssertEqual(detection.update(apps: [], now: t0.addingTimeInterval(10)), [])
        XCTAssertEqual(detection.update(apps: [zoom], now: t0.addingTimeInterval(15)), [])
        XCTAssertNotNil(detection.call)
    }

    func testMovingToAnotherAppIsTheSameCall() {
        var detection = started(with: [zoom])
        let startedAt = detection.call?.startedAt
        _ = detection.update(apps: [zoom], now: t0.addingTimeInterval(20))
        // Zoom lets go and Chrome takes the microphone within the grace.
        _ = detection.update(apps: [], now: t0.addingTimeInterval(22))
        let events = detection.update(apps: [chrome], now: t0.addingTimeInterval(28))
        guard case .changed(let call) = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(call.startedAt, startedAt)
        XCTAssertEqual(call.activeApps, [chrome])
        XCTAssertEqual(call.apps, [zoom, chrome])
    }

    func testTapTargetsAreEveryProcessOfTheCallApps() {
        let processes = [
            process(1, pid: 300, "com.google.Chrome.helper", app: "com.google.Chrome", input: true),
            process(2, pid: 301, "com.google.Chrome.helper", app: "com.google.Chrome", output: true),
            process(3, pid: 400, "com.spotify.client", output: true),
            process(4, pid: ownPID, "dev.moulik.hobola", input: true),
        ]
        let targets = CallDetection.tapTargets(processes, apps: [chrome], excludingPID: ownPID)
        XCTAssertEqual(targets.map(\.objectID), [1, 2])
    }

    private func started(with apps: [CallApp]) -> CallDetection {
        var detection = CallDetection()
        _ = detection.update(apps: apps, now: t0.addingTimeInterval(-CallDetection.startDelay))
        _ = detection.update(apps: apps, now: t0)
        XCTAssertNotNil(detection.call)
        return detection
    }
}
