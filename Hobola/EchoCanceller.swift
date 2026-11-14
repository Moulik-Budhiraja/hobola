import Accelerate
import Foundation

/// Takes the Mac's own sound out of what the microphone heard, by waveform.
///
/// The Mac knows exactly what it is playing. What reaches the microphone is
/// that sound a few milliseconds later, shaped by the speakers and the room.
/// An adaptive filter learns that shaping and subtracts its guess from the
/// microphone, which is how a speakerphone keeps a call from echoing. What
/// is left is whatever else was in the room. No speech model is involved.
enum EchoCanceller {
    struct Result {
        /// The microphone with the Mac's sound taken out.
        let residual: [Float]
        /// The share of the microphone's energy that was the Mac's sound,
        /// over the stretches where the Mac was playing. 0 to 1.
        let explained: Float
        /// The share of the stretch during which the Mac was playing anything.
        let playing: Float
        /// The share of all the microphone's energy that was taken out.
        let removed: Float
        /// How long something other than the Mac was heard: the moments,
        /// not silent, where most of the sound was still there afterwards.
        let other: TimeInterval

        /// Whether the Mac's sound was all there was: most of the energy
        /// went, and nobody spoke over it for even a moment.
        var isOnlyTheMac: Bool { removed >= EchoCanceller.onlyTheMac && other < EchoCanceller.someoneSpoke }

        static func untouched(_ mic: [Float]) -> Result {
            Result(residual: mic, explained: 0, playing: 0, removed: 0, other: Double(mic.count) / 16000)
        }
    }

    /// This much sound that wasn't the Mac's keeps a line, however loud the Mac was.
    static let someoneSpoke: TimeInterval = 0.3

    /// A line with this much of it taken out was only the Mac's sound. On
    /// recorded speakerphone calls such lines lost 94 to 96%, and lines the
    /// owner spoke lost under 20% even with the call talking over them.
    static let onlyTheMac: Float = 0.75
    /// Below this the microphone is used as it was, not the filter's output.
    static let worthUsing: Float = 0.2

    /// How far the two clocks may be apart: the reference is searched this
    /// far either side for where it lines up.
    static let slack = 8000
    static let taps = 512
    /// Where in the filter the sound's first arrival is put, leaving room before it.
    private static let lead = 96
    private static let hop = 80

    /// `reference` is what the Mac played, starting `slack` samples before
    /// `mic` does and ending `slack` after, both at 16 kHz.
    static func cancel(mic: [Float], reference: [Float]) -> Result {
        guard mic.count >= taps, reference.count >= mic.count + 2 * slack else {
            return .untouched(mic)
        }
        let silence: Float = 1e-7
        var power: Float = 0
        vDSP_measqv(reference, 1, &power, vDSP_Length(reference.count))
        guard power > silence else { return .untouched(mic) }

        // Padded so the filter can read before and after the stretch.
        let shift = lag(mic: mic, reference: reference) - lead
        let padded = [Float](repeating: 0, count: taps) + reference + [Float](repeating: 0, count: taps)
        /// The reference sample that plays as `mic[index]` is heard, as an index into `padded`.
        func position(_ index: Int) -> Int { taps + slack + index - shift }

        var weights = [Float](repeating: 0, count: taps)
        // Quiet stretches of the reference teach the filter nothing, and
        // without this floor whatever else is in the room would be learned
        // as if the Mac had played it.
        let floor = Float(taps) * power
        // Each time through learns more gently, which settles the filter
        // even while someone in the room is talking over the Mac.
        let rates: [Float] = [0.3, 0.1, 0.03]
        let passes = rates.count
        var residual = [Float](repeating: 0, count: mic.count)
        var micEnergy: Float = 0
        var leftEnergy: Float = 0
        var playingFrames = 0
        var frames = 0
        let length = vDSP_Length(taps)
        padded.withUnsafeBufferPointer { padded in
            // Several times through: first to learn the room, last to take the sound out.
            for pass in 0..<passes {
                var frameMic: Float = 0
                var frameLeft: Float = 0
                var frameRef: Float = 0
                for index in 0..<mic.count {
                    // The filter reads the reference backwards in time from here.
                    let start = position(index) - taps + 1
                    guard start >= 0, start + taps <= padded.count else {
                        residual[index] = mic[index]
                        continue
                    }
                    let window = padded.baseAddress! + start
                    var guess: Float = 0
                    vDSP_dotpr(window, 1, weights, 1, &guess, length)
                    let error = mic[index] - guess
                    var energy: Float = 0
                    vDSP_svesq(window, 1, &energy, length)
                    var step = rates[pass] * error / (energy + floor)
                    if !step.isFinite { step = 0 }
                    vDSP_vsma(window, 1, &step, weights, 1, &weights, 1, length)
                    guard pass == passes - 1 else { continue }
                    residual[index] = error
                    frameMic += mic[index] * mic[index]
                    frameLeft += error * error
                    frameRef = max(frameRef, energy / Float(taps))
                    if index % hop == hop - 1 {
                        frames += 1
                        if frameRef > silence {
                            playingFrames += 1
                            micEnergy += frameMic
                            leftEnergy += frameLeft
                        }
                        frameMic = 0
                        frameLeft = 0
                        frameRef = 0
                    }
                }
            }
        }
        let explained = micEnergy > 0 ? max(0, min(1, 1 - leftEnergy / micEnergy)) : 0
        var before: Float = 0
        var after: Float = 0
        vDSP_svesq(mic, 1, &before, vDSP_Length(mic.count))
        vDSP_svesq(residual, 1, &after, vDSP_Length(residual.count))
        return Result(
            residual: residual, explained: explained, playing: frames > 0 ? Float(playingFrames) / Float(frames) : 0,
            removed: before > 0 ? max(0, min(1, 1 - after / before)) : 0,
            other: other(mic: mic, residual: residual))
    }

    /// How long the microphone heard something the filter couldn't take
    /// out. Counted in tenths of a second that keep at least a quarter of
    /// their energy afterwards, and where what is kept is more than a
    /// twentieth of the stretch's average loudness, so it isn't the room's
    /// hiss. A word said in a pause of a video counts, as does one said
    /// over it. On recorded calls, moments that were only the call's sound
    /// kept 3 to 20%.
    static func other(mic: [Float], residual: [Float]) -> TimeInterval {
        let frame = 1600
        let count = min(mic.count, residual.count) / frame
        guard count > 0 else { return 0 }
        var mean: Float = 0
        vDSP_measqv(mic, 1, &mean, vDSP_Length(count * frame))
        var kept = 0
        mic.withUnsafeBufferPointer { mic in
            residual.withUnsafeBufferPointer { residual in
                for index in 0..<count {
                    var heard: Float = 0
                    var left: Float = 0
                    vDSP_measqv(mic.baseAddress! + index * frame, 1, &heard, vDSP_Length(frame))
                    vDSP_measqv(residual.baseAddress! + index * frame, 1, &left, vDSP_Length(frame))
                    if left >= 0.25 * heard, left >= 0.05 * mean { kept += 1 }
                }
            }
        }
        return Double(kept) * Double(frame) / 16000
    }

    /// How many samples after the reference plays a sound the microphone
    /// hears it, found by sliding one loudness curve over the other.
    static func lag(mic: [Float], reference: [Float]) -> Int {
        func loudness(_ samples: [Float]) -> [Float] {
            let count = samples.count / hop
            var curve = [Float](repeating: 0, count: count)
            samples.withUnsafeBufferPointer { samples in
                for frame in 0..<count {
                    vDSP_rmsqv(samples.baseAddress! + frame * hop, 1, &curve[frame], vDSP_Length(hop))
                }
            }
            var mean: Float = 0
            vDSP_meanv(curve, 1, &mean, vDSP_Length(count))
            var negative = -mean
            vDSP_vsadd(curve, 1, &negative, &curve, 1, vDSP_Length(count))
            return curve
        }
        let micCurve = loudness(mic)
        let referenceCurve = loudness(reference)
        let reach = slack / hop
        guard !micCurve.isEmpty, referenceCurve.count >= micCurve.count + 2 * reach else { return 0 }
        var best = (score: -Float.infinity, offset: 0)
        referenceCurve.withUnsafeBufferPointer { referenceCurve in
            for offset in 0...(2 * reach) {
                var score: Float = 0
                vDSP_dotpr(micCurve, 1, referenceCurve.baseAddress! + offset, 1, &score, vDSP_Length(micCurve.count))
                if score > best.score { best = (score, offset) }
            }
        }
        // `offset == reach` is the two lined up as given.
        return (reach - best.offset) * hop
    }
}

/// What the Mac has played lately, kept so the microphone's lines can have
/// it taken out. Only the last 45 seconds, in memory. Filled from the tap's
/// thread and read from the transcriber's.
final class MacSound: @unchecked Sendable {
    private static let rate = AudioCapture.sampleRate
    private static let kept = Int(45 * rate)
    private let lock = NSLock()
    private var samples: [Float] = []
    /// When `samples[0]` played.
    private var start = Date.distantPast

    /// Adds sound that began playing at `date`.
    func append(_ chunk: [Float], at date: Date) {
        lock.lock()
        defer { lock.unlock() }
        let gap = Int((date.timeIntervalSince(start) * Self.rate).rounded()) - samples.count
        if samples.isEmpty || gap > Self.kept || gap < -Self.kept {
            samples = chunk
            start = date
        } else {
            // Silence where nothing was captured, so times stay true.
            if gap > Int(Self.rate / 5) { samples.append(contentsOf: repeatElement(0, count: gap)) }
            samples.append(contentsOf: chunk)
        }
        if samples.count > Self.kept * 2 {
            let drop = samples.count - Self.kept
            samples.removeFirst(drop)
            start = start.addingTimeInterval(Double(drop) / Self.rate)
        }
    }

    /// What played from `slack` samples before `date` until `slack` after
    /// `count` samples later, with silence where nothing is known. Nil when
    /// nothing played then.
    func reference(at date: Date, count: Int, slack: Int = EchoCanceller.slack) -> [Float]? {
        lock.lock()
        defer { lock.unlock() }
        let first = Int((date.timeIntervalSince(start) * Self.rate).rounded()) - slack
        let length = count + 2 * slack
        let lower = max(first, 0)
        let upper = min(first + length, samples.count)
        guard lower < upper else { return nil }
        var reference = [Float](repeating: 0, count: length)
        reference.replaceSubrange((lower - first)..<(upper - first), with: samples[lower..<upper])
        return reference
    }

    /// The microphone's `mic`, heard from `date`, with the Mac's sound taken
    /// out. Nil when the Mac wasn't playing, which costs nothing.
    func cancel(_ mic: [Float], at date: Date) -> EchoCanceller.Result? {
        guard let reference = reference(at: date, count: mic.count) else { return nil }
        return EchoCanceller.cancel(mic: mic, reference: reference)
    }
}
