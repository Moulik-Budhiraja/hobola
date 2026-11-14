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
    /// The last few seconds, each chunk with the processes it was heard from.
    private var kept: [Kept] = []
    private var targets: Set<AudioObjectID>
    /// Processes dropped from the tap a moment ago. Their sound may still be
    /// on its way through, so chunks count as theirs too until then.
    private var leaving: (targets: Set<AudioObjectID>, until: Date)?

    struct Kept {
        let samples: [Float]
        let targets: Set<AudioObjectID>
    }
    private var forward: AsyncStream<[Float]>.Continuation?
    private var pump: Task<Void, Never>?

    init(processes: [AudioObjectID]) {
        targets = Set(processes)
        let stream = tap.start(processes: processes, clockStart: Date())
        // Holds on to the lead until its tap is stopped, which ends the stream.
        pump = Task {
            for await chunk in stream {
                if let forward = self.forward {
                    forward.yield(chunk)
                } else {
                    var heard = self.targets
                    if let leaving = self.leaving {
                        if Date() < leaving.until { heard.formUnion(leaving.targets) } else { self.leaving = nil }
                    }
                    self.kept.append(Kept(samples: chunk, targets: heard))
                    Self.trim(&self.kept)
                }
            }
            self.forward?.finish()
        }
    }

    /// Drops the oldest chunks past what is kept.
    nonisolated static func trim(_ chunks: inout [Kept], rate: Double = AudioCapture.sampleRate) {
        var total = chunks.reduce(0) { $0 + $1.samples.count }
        let limit = Int(seconds * rate)
        while total > limit, let first = chunks.first {
            total -= first.samples.count
            chunks.removeFirst()
        }
    }

    /// How much has been kept so far.
    var keptSeconds: TimeInterval {
        Double(kept.reduce(0) { $0 + $1.samples.count }) / AudioCapture.sampleRate
    }

    /// Drops everything up to the last chunk that heard a process outside
    /// `processes`, so a call never starts with another app's sound: a
    /// browser that held the microphone for something else, say.
    func keep(onlyFrom processes: [AudioObjectID]) {
        kept = Self.only(kept, from: Set(processes))
    }

    nonisolated static func only(_ chunks: [Kept], from processes: Set<AudioObjectID>) -> [Kept] {
        guard let last = chunks.lastIndex(where: { !$0.targets.isSubset(of: processes) }) else { return chunks }
        return Array(chunks[(last + 1)...])
    }

    /// Throws away what has been kept so far.
    func forget() {
        kept = []
    }

    func retarget(_ processes: [AudioObjectID]) {
        let gone = targets.subtracting(processes)
        if !gone.isEmpty {
            let still = leaving.map { Date() < $0.until ? $0.targets : [] } ?? []
            leaving = (gone.union(still), Date().addingTimeInterval(1))
        }
        targets = Set(processes)
        tap.retarget(processes)
    }

    /// The tap's audio from here on, starting with what was kept, and when
    /// that began. The tap is the caller's to stop.
    func handOver() -> (AsyncStream<[Float]>, start: Date) {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        let start = Date().addingTimeInterval(-keptSeconds)
        for chunk in kept { continuation.yield(chunk.samples) }
        kept = []
        forward = continuation
        return (stream, start)
    }

    func stop() {
        tap.stop()
    }
}
