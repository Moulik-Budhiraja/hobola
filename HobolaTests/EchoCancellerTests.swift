import XCTest

@testable import Hobola

/// Taking the Mac's own sound out of the microphone, with made-up sound: a
/// video is noise that swells and fades like speech, and the room is a
/// short echo that dies away.
final class EchoCancellerTests: XCTestCase {
    private struct Random {
        var state: UInt64
        mutating func next() -> Float {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            // Either side of zero: a shared offset would make any two sounds look alike.
            return Float(Int32(truncatingIfNeeded: state >> 32)) / Float(Int32.max)
        }
    }

    /// Speech-like sound: noise whose loudness rises and falls a few times a second.
    private func speech(_ count: Int, seed: UInt64, level: Float = 0.1) -> [Float] {
        var random = Random(state: seed)
        var loudness: Float = 0
        return (0..<count).map { index in
            if index % 1600 == 0 { loudness = abs(random.next()) }
            return random.next() * loudness * level
        }
    }

    /// What the microphone hears of `played`, `delay` samples later, through a room.
    private func heard(_ played: [Float], delay: Int, seed: UInt64 = 7) -> [Float] {
        var random = Random(state: seed)
        let room = (0..<200).map { tap in random.next() * Float(exp(-Double(tap) / 40)) * (tap == 0 ? 3 : 1) * 0.2 }
        return played.indices.map { index in
            var sum: Float = 0
            for (tap, gain) in room.enumerated() where index - delay - tap >= 0 { sum += played[index - delay - tap] * gain }
            return sum
        }
    }

    private func energy(_ samples: [Float]) -> Float { samples.reduce(0) { $0 + $1 * $1 } }

    private let length = 16000 * 4
    private var slack: Int { EchoCanceller.slack }

    func testAVideoAloneIsTakenOut() {
        let played = speech(length + 2 * slack, seed: 1)
        let mic = Array(heard(played, delay: 120)[slack..<slack + length])
        let result = EchoCanceller.cancel(mic: mic, reference: played)
        XCTAssertGreaterThan(result.removed, 0.9)
        XCTAssertGreaterThanOrEqual(result.removed, EchoCanceller.onlyTheMac)
    }

    func testSomeoneTalkingWhileAVideoPlaysIsKept() {
        let played = speech(length + 2 * slack, seed: 1)
        let person = speech(length, seed: 99, level: 0.05)
        let echo = Array(heard(played, delay: 120)[slack..<slack + length])
        let mic = zip(person, echo).map { $0 + $1 }
        let result = EchoCanceller.cancel(mic: mic, reference: played)
        XCTAssertLessThan(result.removed, EchoCanceller.onlyTheMac)
        // What is left is nearer to the person than the microphone was.
        let before = energy(zip(mic, person).map { $0 - $1 })
        let after = energy(zip(result.residual, person).map { $0 - $1 })
        XCTAssertLessThan(after, before * 0.5)
    }

    func testABriefWordOverALouderVideoIsKept() {
        let played = speech(length + 2 * slack, seed: 1)
        let echo = Array(heard(played, delay: 120)[slack..<slack + length])
        // Half a second of someone, quieter than the video, in four seconds of it.
        var mic = echo
        let word = speech(8000, seed: 42, level: 0.04)
        for index in 0..<8000 { mic[24000 + index] += word[index] }
        let result = EchoCanceller.cancel(mic: mic, reference: played)
        XCTAssertGreaterThanOrEqual(result.removed, EchoCanceller.onlyTheMac)
        XCTAssertGreaterThanOrEqual(result.other, EchoCanceller.someoneSpoke)
        XCTAssertFalse(result.isOnlyTheMac)
        // A word in a pause of the video, quieter than the video is on average.
        var paused = echo
        for index in 20000..<36000 { paused[index] = 0 }
        for index in 0..<8000 { paused[24000 + index] += word[index] * 0.5 }
        XCTAssertFalse(EchoCanceller.cancel(mic: paused, reference: played).isOnlyTheMac)
        // The video alone has no such moments.
        XCTAssertTrue(EchoCanceller.cancel(mic: echo, reference: played).isOnlyTheMac)
    }

    func testSomeoneTalkingOverUnrelatedSoundIsLeftAlone() {
        // The Mac plays into headphones the detection got wrong, say: none of it reaches the microphone.
        let played = speech(length + 2 * slack, seed: 1)
        let person = speech(length, seed: 99)
        let result = EchoCanceller.cancel(mic: person, reference: played)
        XCTAssertLessThan(result.removed, EchoCanceller.worthUsing)
    }

    func testFindsTheDelayEitherWay() {
        let played = speech(length + 2 * slack, seed: 3)
        for delay in [-1600, 0, 2400] {
            let mic = Array(played[(slack - delay)..<(slack - delay + length)])
            XCTAssertEqual(Double(EchoCanceller.lag(mic: mic, reference: played)), Double(delay), accuracy: 80)
        }
    }

    func testSilenceFromTheMacChangesNothing() {
        let person = speech(length, seed: 5)
        let result = EchoCanceller.cancel(mic: person, reference: [Float](repeating: 0, count: length + 2 * slack))
        XCTAssertEqual(result.residual, person)
        XCTAssertEqual(result.removed, 0)
    }

    func testKeepsWhatPlayedByTime() {
        let sound = MacSound()
        let start = Date(timeIntervalSinceReferenceDate: 5000)
        sound.append([Float](repeating: 1, count: 16000), at: start)
        // Nothing for a second, then more.
        sound.append([Float](repeating: 2, count: 16000), at: start.addingTimeInterval(2))
        let reference = sound.reference(at: start.addingTimeInterval(0.5), count: 32000, slack: 0)
        XCTAssertEqual(reference?.count, 32000)
        XCTAssertEqual(reference?[0], 1)
        XCTAssertEqual(reference?[12000], 0)
        XCTAssertEqual(reference?[31999], 2)
        XCTAssertNil(sound.reference(at: start.addingTimeInterval(60), count: 16000, slack: 0))
        XCTAssertNil(sound.cancel([Float](repeating: 0, count: 16000), at: start.addingTimeInterval(-60)))
    }
}
