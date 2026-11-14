import XCTest

@testable import Hobola

/// Keeping the first seconds of a call, which is noticed a moment after it connects.
final class CallStartTests: XCTestCase {
    private func process(_ id: UInt32, _ bundleID: String, input: Bool = false, output: Bool = false) -> AudioProcess {
        AudioProcess(
            objectID: id, pid: Int32(id), bundleID: bundleID, appBundleID: nil, isRunningInput: input, isRunningOutput: output)
    }

    func testListensAheadToAnAppHoldingTheMicrophone() {
        // Chrome isn't confirmed to be on a meeting yet, and is listened to anyway.
        let processes = [
            process(1, "com.google.Chrome.helper", input: true), process(2, "com.google.Chrome", output: true),
            process(3, "com.spotify.client", output: true),
        ]
        XCTAssertEqual(CallDetection.leadTargets(processes, excludingPID: 99).map(\.objectID), [1, 2])
    }

    func testListensAheadToFaceTimeRinging() {
        // FaceTime plays its ringtone before anything holds the microphone.
        let ringing = [process(1, "com.apple.FaceTime", output: true), process(2, "com.apple.avconferenced")]
        XCTAssertEqual(CallDetection.leadTargets(ringing, excludingPID: 99).map(\.objectID), [1, 2])
    }

    func testDoesNotListenAheadToAppsOnlyPlaying() {
        // A browser or Zoom playing sound without the microphone is left alone.
        let processes = [process(1, "com.google.Chrome", output: true), process(2, "us.zoom.xos", output: true)]
        XCTAssertTrue(CallDetection.leadTargets(processes, excludingPID: 99).isEmpty)
        XCTAssertTrue(CallDetection.leadTargets([process(1, "com.apple.FaceTime", output: true)], excludingPID: 1).isEmpty)
    }

    func testKeepsOnlyTheLastSeconds() {
        var chunks = [CallLead.Kept](
            repeating: CallLead.Kept(samples: [Float](repeating: 0, count: 4000), targets: [1]), count: 20)
        CallLead.trim(&chunks, rate: 16000)
        XCTAssertEqual(chunks.count, 12)  // 3 s at 16 kHz
    }

    func testACallDoesNotStartWithAnotherAppsSound() {
        // Chrome (2) held the microphone for something else, then FaceTime (1) rang.
        let chunks = [
            CallLead.Kept(samples: [1], targets: [2]), CallLead.Kept(samples: [2], targets: [1, 2]),
            CallLead.Kept(samples: [3], targets: [1]), CallLead.Kept(samples: [4], targets: [1]),
        ]
        XCTAssertEqual(CallLead.only(chunks, from: [1, 5]).map(\.samples), [[3], [4]])
        XCTAssertEqual(CallLead.only(chunks, from: [1, 2]).count, 4)
    }

    func testMicrophoneLeadIsFollowedBySilenceUpToCapture() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let lead = CallSession.MicLead(samples: [Float](repeating: 1, count: 1000), start: start)
        // Capture began 0.25 s after the lead started: 1000 samples of it, then 1000 of silence.
        let head = CallSession.head(lead, captureStart: start.addingTimeInterval(0.25), chunkSize: 512, rate: 8000)
        XCTAssertEqual(head.count, 2048)
        XCTAssertEqual(head[999], 1)
        XCTAssertEqual(head[1000], 0)
    }

    func testOldMicrophoneLeadDoesNotAddMinutesOfSilence() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        let lead = CallSession.MicLead(samples: [1, 1], start: start)
        let head = CallSession.head(lead, captureStart: start.addingTimeInterval(600), chunkSize: 100, rate: 100)
        XCTAssertEqual(head.count, 600)  // 2 samples, 5 s of silence, rounded up to whole chunks
    }

    func testAudioFromBeforeTheTrackStartsIsLeftOut() {
        let start = Date(timeIntervalSinceReferenceDate: 1000)
        XCTAssertEqual(CallTrackWriter.early(chunkStart: start.addingTimeInterval(-0.5), trackStart: start, rate: 16000), 8000)
        XCTAssertEqual(CallTrackWriter.early(chunkStart: start.addingTimeInterval(2), trackStart: start, rate: 16000), 0)
    }
}
