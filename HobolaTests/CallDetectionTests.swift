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
        // Helium (net.imput.helium) runs its audio service in a helper too.
        XCTAssertEqual(CallApp.matching(bundleID: "net.imput.helium.helper", extra: [])?.id, "helium")
        XCTAssertEqual(CallApp.matching(bundleID: "net.imput.helium.helper", extra: [])?.check, .meetingPage)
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

    func testWhatConfirmsACall() {
        XCTAssertEqual(CallApp.catalog.first { $0.id == "zoom" }?.check, .micAlone)
        XCTAssertEqual(CallApp.catalog.first { $0.id == "facetime" }?.check, .micAlone)
        XCTAssertEqual(CallApp.catalog.first { $0.id == "whatsapp" }?.check, .twoWayAudio)
        XCTAssertEqual(CallApp.catalog.first { $0.id == "slack" }?.check, .twoWayAudio)
        XCTAssertEqual(CallApp.catalog.first { $0.id == "chrome" }?.check, .meetingPage)
    }
}

final class MeetingPagesTests: XCTestCase {
    private typealias Tab = MeetingPages.Tab

    func testMeetingAddresses() {
        XCTAssertEqual(MeetingPages.service(url: "https://meet.google.com/abc-defg-hij", title: ""), "Google Meet")
        XCTAssertEqual(MeetingPages.service(url: "meet.google.com/abc-defg-hij?authuser=0", title: ""), "Google Meet")
        XCTAssertEqual(MeetingPages.service(url: "https://teams.microsoft.com/v2/", title: ""), "Microsoft Teams")
        XCTAssertEqual(MeetingPages.service(url: "https://app.zoom.us/wc/123456789/join", title: ""), "Zoom")
        XCTAssertEqual(MeetingPages.service(url: "https://app.slack.com/huddle/T1/C2", title: ""), "Slack huddle")
        XCTAssertEqual(MeetingPages.service(url: "https://discord.com/channels/1/2", title: ""), "Discord")
        XCTAssertEqual(MeetingPages.service(url: "https://acme.webex.com/meet/jo", title: ""), "Webex")
        XCTAssertEqual(MeetingPages.service(url: "https://meet.jit.si/Standup", title: ""), "Jitsi Meet")
    }

    func testOtherPagesAreNotMeetings() {
        // Dictation, voice search and voice notes use the microphone too.
        XCTAssertNil(MeetingPages.service(url: "https://www.google.com/search?q=weather", title: "weather - Google Search"))
        XCTAssertNil(MeetingPages.service(url: "https://docs.google.com/document/d/1/edit", title: "Notes - Google Docs"))
        XCTAssertNil(MeetingPages.service(url: "https://web.whatsapp.com", title: "WhatsApp"))
        XCTAssertNil(MeetingPages.service(url: "https://zoom.us/pricing", title: "Plans & Pricing | Zoom"))
        XCTAssertNil(MeetingPages.service(url: "https://app.slack.com/client/T1/C2", title: "general - Acme - Slack"))
        XCTAssertNil(MeetingPages.service(url: "https://meet.google.com.evil.example/abc", title: "x"))
    }

    func testMeetingTitles() {
        XCTAssertEqual(MeetingPages.service(url: nil, title: "Meet - abc-defg-hij"), "Google Meet")
        XCTAssertEqual(MeetingPages.service(url: nil, title: "Meet – Weekly sync"), "Google Meet")
        XCTAssertEqual(MeetingPages.service(url: nil, title: "Weekly sync | Microsoft Teams"), "Microsoft Teams")
        XCTAssertNil(MeetingPages.service(url: nil, title: "YouTube"))
    }

    func testTheRecordingTabDecides() {
        // A Meet open in another tab doesn't make dictation a call.
        let dictating = [Tab(title: "Meet - abc-defg-hij"), Tab(title: "Voice typing - Google Docs", isUsingMicrophone: true)]
        XCTAssertNil(MeetingPages.meeting(in: dictating))
        let meeting = [Tab(title: "Inbox"), Tab(title: "Meet - abc-defg-hij", isUsingMicrophone: true)]
        XCTAssertEqual(MeetingPages.meeting(in: meeting), "Google Meet")
    }

    func testWithoutARecordingMarkTheFrontTabCounts() {
        // Safari doesn't mark the tab, so the tab in front of each window decides.
        let joining = [Tab(title: "Inbox"), Tab(title: "Daily", url: "meet.google.com/abc", isSelected: true)]
        XCTAssertEqual(MeetingPages.meeting(in: joining), "Google Meet")
        let dictating = [Tab(title: "Meet - abc-defg-hij"), Tab(title: "Notes - Google Docs", isSelected: true)]
        XCTAssertNil(MeetingPages.meeting(in: dictating))
        // A second window in front of a Meet still counts.
        let twoWindows = [Tab(title: "Meet - abc-defg-hij", isSelected: true), Tab(title: "Inbox", isSelected: true)]
        XCTAssertEqual(MeetingPages.meeting(in: twoWindows), "Google Meet")
        XCTAssertNil(MeetingPages.meeting(in: [Tab(title: "Inbox", url: "mail.google.com", isSelected: true)]))
        XCTAssertNil(MeetingPages.meeting(in: []))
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
        let step = CallDetection.startDelay / 3
        _ = detection.update(apps: [zoom], now: t0)
        XCTAssertEqual(detection.update(apps: [], now: t0.addingTimeInterval(step)), [])
        // Taking it again starts the wait over.
        XCTAssertEqual(detection.update(apps: [zoom], now: t0.addingTimeInterval(2 * step)), [])
        XCTAssertEqual(detection.update(apps: [zoom], now: t0.addingTimeInterval(4 * step)), [])
        XCTAssertNil(detection.call)
    }

    func testACallStartsWithinASecond() {
        // The second signal rules out non-calls, so the wait is short.
        XCTAssertLessThanOrEqual(CallDetection.startDelay, 0.5)
        var detection = CallDetection()
        _ = detection.update(apps: [zoom], now: t0)
        guard case .started = detection.update(apps: [zoom], now: t0.addingTimeInterval(CallDetection.startDelay)).first
        else { return XCTFail("no call") }
    }

    func testEndsAfterTheGrace() {
        var detection = started(with: [zoom])
        let stop = t0.addingTimeInterval(60)
        // Seen without the microphone at `stop`: that's when it was let go.
        XCTAssertEqual(detection.update(apps: [zoom], now: stop.addingTimeInterval(-1)), [])
        XCTAssertEqual(detection.update(apps: [], now: stop), [])
        XCTAssertEqual(detection.update(apps: [], now: stop.addingTimeInterval(1)), [])
        XCTAssertEqual(detection.nextDeadline, stop.addingTimeInterval(CallDetection.endGrace))
        let events = detection.update(apps: [], now: stop.addingTimeInterval(CallDetection.endGrace))
        guard case .ended(_, let lastActive) = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(lastActive, stop)
        XCTAssertNil(detection.call)
    }

    func testLastActiveIsWhenTheMicrophoneWasLetGo() {
        // Nothing changes while the call goes on, so update isn't called.
        var detection = started(with: [zoom])
        let letGo = t0.addingTimeInterval(40)
        XCTAssertEqual(detection.update(apps: [], now: letGo), [])
        let events = detection.update(apps: [], now: letGo.addingTimeInterval(CallDetection.endGrace))
        guard case .ended(_, let lastActive) = events.first else { return XCTFail("\(events)") }
        XCTAssertEqual(lastActive, letGo)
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

    func testBrowserNeedsAMeetingPage() {
        let processes = [process(1, pid: 300, "com.google.Chrome.helper", app: "com.google.Chrome", input: true)]
        let onMeet = CallDetection.confirm(chrome, processes: processes, excludingPID: ownPID) {
            [MeetingPages.Tab(title: "Meet - abc-defg-hij", isUsingMicrophone: true)]
        }
        XCTAssertEqual(onMeet, "Google Meet")
        let dictating = CallDetection.confirm(chrome, processes: processes, excludingPID: ownPID) {
            [MeetingPages.Tab(title: "Untitled - Google Docs", isUsingMicrophone: true)]
        }
        XCTAssertNil(dictating)
        // Without Accessibility there are no tabs, so it isn't a call.
        XCTAssertNil(CallDetection.confirm(chrome, processes: processes, excludingPID: ownPID) { [] })
    }

    func testMessengerNeedsToPlayAudio() {
        let whatsapp = CallApp.catalog.first { $0.id == "whatsapp" }!
        let voiceMessage = [process(1, pid: 500, "net.whatsapp.WhatsApp", input: true)]
        XCTAssertNil(CallDetection.confirm(whatsapp, processes: voiceMessage, excludingPID: ownPID) { [] })
        let call = [process(1, pid: 500, "net.whatsapp.WhatsApp", input: true, output: true)]
        XCTAssertEqual(CallDetection.confirm(whatsapp, processes: call, excludingPID: ownPID) { [] }, "WhatsApp")
    }

    func testMeetingAppsNeedOnlyTheMicrophone() {
        let processes = [process(1, pid: 600, "us.zoom.xos", input: true)]
        XCTAssertEqual(CallDetection.confirm(zoom, processes: processes, excludingPID: ownPID) { [] }, "Zoom")
    }

    private func started(with apps: [CallApp]) -> CallDetection {
        var detection = CallDetection()
        _ = detection.update(apps: apps, now: t0.addingTimeInterval(-CallDetection.startDelay))
        _ = detection.update(apps: apps, now: t0)
        XCTAssertNotNil(detection.call)
        return detection
    }
}
