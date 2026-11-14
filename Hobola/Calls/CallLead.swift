import CoreAudio
import Foundation

/// Listens to the apps that may be about to be on a call, before the call is
/// known to have started, and keeps only the last few seconds in memory.
/// A call is noticed a moment after it connects, and the other person has
/// often said hello by then. When the call starts its session takes the tap
/// over with what was kept; when it doesn't, nothing was saved.
@MainActor
final class CallLead {
    /// How much is kept.
    nonisolated static let seconds: TimeInterval = 3

    let tap = ProcessTapCapture(chunkSize: Transcriber.chunkSize)
    private var kept: [[Float]] = []
    private var forward: AsyncStream<[Float]>.Continuation?
    private var pump: Task<Void, Never>?

    init(processes: [AudioObjectID]) {
        let stream = tap.start(processes: processes, clockStart: Date())
        // Holds on to the lead until its tap is stopped, which ends the stream.
        pump = Task {
            for await chunk in stream {
                if let forward = self.forward {
                    forward.yield(chunk)
                } else {
                    self.kept.append(chunk)
                    Self.trim(&self.kept)
                }
            }
            self.forward?.finish()
        }
    }

    /// Drops the oldest chunks past what is kept.
    nonisolated static func trim(_ chunks: inout [[Float]], rate: Double = AudioCapture.sampleRate) {
        var total = chunks.reduce(0) { $0 + $1.count }
        let limit = Int(seconds * rate)
        while total > limit, let first = chunks.first {
            total -= first.count
            chunks.removeFirst()
        }
    }

    /// How much has been kept so far.
    var keptSeconds: TimeInterval {
        Double(kept.reduce(0) { $0 + $1.count }) / AudioCapture.sampleRate
    }

    func retarget(_ processes: [AudioObjectID]) {
        tap.retarget(processes)
    }

    /// The tap's audio from here on, starting with what was kept, and when
    /// that began. The tap is the caller's to stop.
    func handOver() -> (AsyncStream<[Float]>, start: Date) {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        let start = Date().addingTimeInterval(-keptSeconds)
        for chunk in kept { continuation.yield(chunk) }
        kept = []
        forward = continuation
        return (stream, start)
    }

    func stop() {
        tap.stop()
    }
}
