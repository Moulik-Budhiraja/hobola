import CoreAudio
import XCTest

@testable import Hobola

final class EchoFilterTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func heard(_ start: TimeInterval, _ end: TimeInterval, _ text: String) -> EchoFilter.Heard {
        EchoFilter.Heard(start: t0.addingTimeInterval(start), end: t0.addingTimeInterval(end), text: text)
    }

    func testSpeakerEchoIsDropped() {
        let remote = [heard(10, 16, "Let's ship the new onboarding flow on Thursday.")]
        // The microphone hears it a little late and cuts it a little differently.
        XCTAssertTrue(EchoFilter.isEcho(heard(10.3, 16.4, "let's ship the onboarding flow on thursday"), remote: remote))
    }

    func testOwnSpeechIsKept() {
        let remote = [heard(10, 16, "Let's ship the new onboarding flow on Thursday.")]
        XCTAssertFalse(EchoFilter.isEcho(heard(17, 20, "Thursday works, I'll tell design today."), remote: remote))
    }

    func testSameWordsAtAnotherTimeAreKept() {
        let remote = [heard(10, 16, "Let's ship the new onboarding flow on Thursday.")]
        XCTAssertFalse(EchoFilter.isEcho(heard(60, 66, "let's ship the new onboarding flow on thursday"), remote: remote))
    }

    func testShortReplyOverLongerSpeechIsKept() {
        let remote = [heard(10, 16, "yeah so I think we should move the launch")]
        XCTAssertFalse(EchoFilter.isEcho(heard(12, 12.5, "Yeah."), remote: remote))
    }

    func testRepeatedBackIsKept() {
        // Someone on the call reads back what the owner just said.
        let mine = heard(10, 13, "the code is four five six seven")
        XCTAssertFalse(EchoFilter.isEcho(mine, remote: [heard(13.5, 16.5, "the code is four five six seven")]))
    }

    func testReplayAfterAPauseIsKept() {
        // A call app's sound check plays the owner back just after they stop.
        let mine = heard(0, 5.5, "Sure, I think we should ship the billing page next Tuesday")
        XCTAssertFalse(EchoFilter.isEcho(mine, remote: [heard(6, 11.5, "Sure, I think we should ship the billing page next Tuesday")]))
    }

    func testWordTimingsAreUsed() {
        let t = Date(timeIntervalSince1970: 1_000_000)
        let timed = [TimedWord(text: "ship", start: 0.2, end: 0.5), TimedWord(text: "it", start: 0.5, end: 0.7),
                     TimedWord(text: "Tuesday.", start: 2.6, end: 3.0)]
        let mic = EchoFilter.Heard(start: t, end: t.addingTimeInterval(3), text: "ship it Tuesday", timed: timed)
        XCTAssertEqual(mic.words.map(\.text), ["ship", "it", "tuesday"])
        XCTAssertEqual(mic.words[2].time, t.addingTimeInterval(2.8))
        let remote = EchoFilter.Heard(start: t.addingTimeInterval(-0.1), end: t.addingTimeInterval(3), text: "", timed: timed)
        XCTAssertTrue(EchoFilter.isEcho(mic, remote: [remote]))
    }

    func testShortEchoIsDropped() {
        let remote = [heard(10, 10.6, "Okay, sure.")]
        XCTAssertTrue(EchoFilter.isEcho(heard(10.1, 10.8, "okay sure"), remote: remote))
    }

    func testNothingOnTheCallMeansNoEcho() {
        XCTAssertFalse(EchoFilter.isEcho(heard(0, 3, "hello there everyone"), remote: []))
    }

    func testOutputRoutes() {
        XCTAssertEqual(OutputRoute.classify(transport: kAudioDeviceTransportTypeBluetooth, dataSource: nil), .headphones)
        XCTAssertEqual(
            OutputRoute.classify(transport: kAudioDeviceTransportTypeBuiltIn, dataSource: OutputRoute.fourCC("hdpn")),
            .headphones)
        XCTAssertEqual(
            OutputRoute.classify(transport: kAudioDeviceTransportTypeBuiltIn, dataSource: OutputRoute.fourCC("ispk")),
            .speakers)
        XCTAssertEqual(OutputRoute.classify(transport: kAudioDeviceTransportTypeHDMI, dataSource: nil), .speakers)
        XCTAssertEqual(OutputRoute.classify(transport: kAudioDeviceTransportTypeUSB, dataSource: nil), .unknown)
        XCTAssertFalse(OutputRoute.headphones.canEcho)
        XCTAssertTrue(OutputRoute.unknown.canEcho)
    }
}

final class CallTrackTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testTrackIsPaddedOverAGap() {
        // Two seconds in, with one second written: one second of silence.
        XCTAssertEqual(
            CallTrackWriter.padding(written: 16_000, chunkStart: t0.addingTimeInterval(2), trackStart: t0), 16_000)
    }

    func testDriftIsNotAGap() {
        XCTAssertEqual(
            CallTrackWriter.padding(written: 16_000, chunkStart: t0.addingTimeInterval(1.2), trackStart: t0), 0)
        XCTAssertEqual(
            CallTrackWriter.padding(written: 32_000, chunkStart: t0.addingTimeInterval(1.5), trackStart: t0), 0)
    }
}

final class CallNotesTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func segment(_ start: TimeInterval, call: String? = nil, track: CallTrack? = nil) -> TranscriptSegment {
        TranscriptSegment(
            id: UUID(), start: t0.addingTimeInterval(start), end: t0.addingTimeInterval(start + 4), text: "hello",
            confidence: 1, audioFile: "a.m4a", turns: nil, callId: call, track: track)
    }

    private func call(_ id: String, ended: Bool = true, settled: Bool = true) -> CallRecord {
        CallRecord(
            id: id, title: "Zoom", appIDs: ["us.zoom.xos"], startedAt: t0, endedAt: ended ? t0.addingTimeInterval(600) : nil,
            output: .speakers, folder: "Calls/x", speakersSettled: settled)
    }

    func testNoteWaitsForSettledSpeakers() {
        let lines = [segment(10, call: "a", track: .mic)]
        let ended = t0.addingTimeInterval(600)
        let unsettled = [call("a", settled: false)]
        XCTAssertTrue(
            TopicStore.callTopics(unsettled, segments: lines, existing: .init(), now: ended.addingTimeInterval(60)).isEmpty)
        // Not forever: without a speaker pass it goes ahead after a while.
        XCTAssertEqual(
            TopicStore.callTopics(
                unsettled, segments: lines, existing: .init(), now: ended.addingTimeInterval(TopicStore.unsettledCallWait + 1)
            ).count, 1)
    }

    func testShortSilentCallsAreBlips() {
        XCTAssertTrue(CallRecord.isBlip(duration: 3, lines: 0))
        XCTAssertFalse(CallRecord.isBlip(duration: 3, lines: 1))
        XCTAssertFalse(CallRecord.isBlip(duration: 30, lines: 0))
    }

    func testResumedCallWritesNewFiles() {
        var record = call("a")
        XCTAssertEqual(record.micURL.lastPathComponent, "mic.m4a")
        record.parts = 2
        XCTAssertEqual(record.micURL.lastPathComponent, "mic-2.m4a")
        XCTAssertEqual(record.remoteURL.lastPathComponent, "remote-2.m4a")
    }

    func testFinishedCallsGetATopicWithBothTracks() {
        let lines = [
            segment(30, call: "a", track: .remote), segment(10, call: "a", track: .mic), segment(5),
            segment(40, call: "b", track: .mic),
        ]
        let plan = TopicStore.callTopics(
            [call("a"), call("b", ended: false)], segments: lines, existing: .init(), now: t0.addingTimeInterval(700))
        XCTAssertEqual(plan.map(\.call.id), ["a"])
        XCTAssertEqual(plan.first?.lines.map(\.track), [.mic, .remote])
    }

    func testCallsWithATopicOrNoLinesAreSkipped() {
        var existing = TopicStore.Stored()
        existing.topics = [
            Topic(
                id: 1, title: "Zoom call", description: "", continues: nil, isClosed: true, firstLineAt: t0,
                lastLineAt: t0, createdAt: t0, updatedAt: t0, callId: "a")
        ]
        let lines = [segment(10, call: "a", track: .mic)]
        XCTAssertTrue(
            TopicStore.callTopics(
                [call("a"), call("silent")], segments: lines, existing: existing, now: t0.addingTimeInterval(700)
            ).isEmpty)
    }

    func testACallMovedIntoAnotherNoteGetsNoNewTopic() {
        // The call's own topic went when its conversation was moved to T2.
        let lines = [segment(10, call: "a", track: .mic), segment(30, call: "a", track: .remote)]
        var existing = TopicStore.Stored()
        existing.topics = [
            Topic(
                id: 2, title: "Planning", description: "", continues: nil, isClosed: true, firstLineAt: t0,
                lastLineAt: t0, createdAt: t0, updatedAt: t0)
        ]
        for line in lines {
            existing.assignments[line.id.uuidString] = TopicAssignment(kind: .topic, topic: 2, note: nil, isManual: true)
        }
        XCTAssertTrue(
            TopicStore.callTopics([call("a")], segments: lines, existing: existing, now: t0.addingTimeInterval(700)).isEmpty)
    }

    func testACallIsItsOwnConversationForSpeakers() {
        let lines = [segment(0), segment(10, call: "a", track: .remote), segment(20, call: "a", track: .remote), segment(30)]
        XCTAssertEqual(SpeakerPass.chunks(lines).map(\.count), [1, 2, 1])
    }

    func testOldSegmentsStillDecode() throws {
        let json = #"{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","start":0,"end":1,"text":"hi","confidence":1,"audioFile":"a.m4a"}"#
        let segment = try JSONDecoder().decode(TranscriptSegment.self, from: Data(json.utf8))
        XCTAssertNil(segment.callId)
        XCTAssertNil(segment.track)
    }
}

final class VoiceClusterTests: XCTestCase {
    /// Unit vectors at an angle, so the cosine distance between two is 1 - cos(difference).
    private func voice(_ degrees: Double) -> [Float] {
        [Float(cos(degrees * .pi / 180)), Float(sin(degrees * .pi / 180))]
    }

    func testSimilarVoicesHeardBrieflyJoin() {
        // 50° apart is a distance of 0.36: under the usual 0.5.
        let groups = SpeakerRegistry.cluster(
            [voice(0), voice(50)], seconds: [10, 10], threshold: 0.5, sureThreshold: 0.3, sureSeconds: 60)
        XCTAssertEqual(groups.count, 1)
    }

    func testSimilarVoicesHeardAtLengthStayApart() {
        let groups = SpeakerRegistry.cluster(
            [voice(0), voice(50)], seconds: [900, 2000], threshold: 0.5, sureThreshold: 0.3, sureSeconds: 60)
        XCTAssertEqual(groups.count, 2)
    }

    func testTheSameVoiceHeardAtLengthJoins() {
        // 30° apart is a distance of 0.13.
        let groups = SpeakerRegistry.cluster(
            [voice(0), voice(30), voice(120)], seconds: [900, 2000, 500], threshold: 0.5, sureThreshold: 0.3, sureSeconds: 60)
        XCTAssertEqual(groups.map(\.count).sorted(), [1, 2])
    }

    func testShortVoicesAddUpToALongOne() {
        // Two short clips of one voice join, and together they are long
        // enough that the similar long voice stays apart.
        let groups = SpeakerRegistry.cluster(
            [voice(0), voice(5), voice(55)], seconds: [40, 40, 600], threshold: 0.5, sureThreshold: 0.3, sureSeconds: 60)
        XCTAssertEqual(groups.map(\.count).sorted(), [1, 2])
    }
}
