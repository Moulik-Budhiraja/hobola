import Accelerate
import Foundation

/// Lightweight, pure-DSP acoustic activity gate that runs in the main process
/// with zero CoreML/Espresso overhead.
///
/// While the room is quiet, chunks stay in a tiny (~192 KB) 3-second preroll
/// ring buffer and the out-of-process ML worker does not need to run at all.
/// As soon as energy rises above the adaptive room noise floor (or a low
/// absolute whisper threshold), the gate opens and emits the full 3-second
/// preroll followed by live chunks so Silero VAD never misses speech onset.
struct AcousticGate: Sendable {
    enum Action: Sendable {
        /// Room is quiet and gate is closed; chunk was buffered in preroll.
        case silent
        /// Gate just opened; feed `preroll` chunks in order, then `current`.
        case opened(preroll: [[Float]], current: [Float])
        /// Gate is already open; feed `current`.
        case active([Float])
        /// Silence hangover finished after being open; stream is quiet again.
        case closed
    }

    /// Chunks buffered ahead of opening (~3 s at 256 ms/chunk = 192 KB).
    let prerollChunks: Int
    /// Quiet chunks kept open before closing (~6 s, well past VAD's 0.8 s silence end).
    let hangoverChunks: Int
    /// Minimum RMS to open even in a dead-quiet room (~ -53 dBFS, softer than a whisper).
    let minThreshold: Float
    /// Multiplier over the adaptive room noise floor required to open.
    let floorMultiplier: Float
    /// Ceiling on the adaptive noise floor so steady speech never masks speech.
    let maxNoiseFloor: Float

    private var preroll: [[Float]] = []
    private var noiseFloor: Float = 0.001
    private var isOpen = false
    private var quietChunks = 0

    init(
        prerollChunks: Int = 12,
        hangoverChunks: Int = 24,
        minThreshold: Float = 0.0022,
        floorMultiplier: Float = 2.8,
        maxNoiseFloor: Float = 0.010
    ) {
        self.prerollChunks = prerollChunks
        self.hangoverChunks = hangoverChunks
        self.minThreshold = minThreshold
        self.floorMultiplier = floorMultiplier
        self.maxNoiseFloor = maxNoiseFloor
        preroll.reserveCapacity(prerollChunks + 1)
    }

    var opened: Bool { isOpen }

    mutating func reset() {
        preroll.removeAll(keepingCapacity: false)
        noiseFloor = 0.001
        isOpen = false
        quietChunks = 0
    }

    /// Evaluates one 16 kHz mono chunk. Pass `forceOpen: true` while VAD
    /// reports an utterance is still in progress so quiet tails are never cut.
    mutating func process(_ chunk: [Float], forceOpen: Bool = false) -> Action {
        let rms = Self.rms(chunk)
        let threshold = max(noiseFloor * floorMultiplier, minThreshold)

        if rms >= threshold {
            quietChunks = 0
            if !isOpen {
                isOpen = true
                let taken = preroll
                preroll.removeAll(keepingCapacity: true)
                return .opened(preroll: taken, current: chunk)
            }
            return .active(chunk)
        }

        // Track room noise floor slowly on quiet chunks only.
        noiseFloor = min(max(noiseFloor * 0.96 + rms * 0.04, 1e-5), maxNoiseFloor)

        if isOpen {
            if forceOpen {
                quietChunks = 0
                return .active(chunk)
            }
            quietChunks += 1
            if quietChunks <= hangoverChunks {
                return .active(chunk)
            }
            isOpen = false
            quietChunks = 0
            pushPreroll(chunk)
            return .closed
        }

        pushPreroll(chunk)
        return .silent
    }

    private mutating func pushPreroll(_ chunk: [Float]) {
        if preroll.count >= prerollChunks {
            preroll.removeFirst(preroll.count - prerollChunks + 1)
        }
        preroll.append(chunk)
    }

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var value: Float = 0
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            vDSP_rmsqv(base, 1, &value, vDSP_Length(buf.count))
        }
        return value
    }
}
