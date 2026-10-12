import FluidAudio
import Foundation

/// A finished stretch of speech with its transcript.
struct Utterance {
    let start: Date
    let end: Date
    let samples: [Float]
    let text: String
    let confidence: Float
}

enum TranscriberEvent {
    case speechStarted
    case partial(String)
    case utterance(Utterance)
    case speechEnded
}

/// Runs the VAD on every chunk and only runs ASR while someone is speaking.
/// Sample indexes are absolute positions in the current capture stream, which
/// matches how the VAD reports its speech start and end events.
actor Transcriber {
    static let chunkSize = VadManager.chunkSize
    private static let sampleRate = VadManager.sampleRate

    /// Audio kept before a speech start so the VAD's look-back padding is covered.
    private static let prerollSamples = sampleRate
    /// Utterances shorter than this are VAD blips and get dropped.
    private static let minUtteranceSamples = sampleRate / 2
    /// Past this length, cut the utterance at the next quiet chunk.
    private static let softMaxSamples = 12 * sampleRate
    /// Past this length, cut the utterance no matter what.
    private static let hardMaxSamples = 20 * sampleRate
    private static let partialIntervalSamples = sampleRate * 3 / 2

    private let vad: VadManager
    private let asr: AsrManager
    private let segmentation = VadSegmentationConfig(
        minSpeechDuration: 0.25, minSilenceDuration: 0.8, speechPadding: 0.2)

    private var vadState: VadStreamState
    private var streamStartDate = Date()
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var processed = 0
    private var speechStart: Int?
    private var lastPartialAt = 0

    init(vad: VadManager, asr: AsrManager) async {
        self.vad = vad
        self.asr = asr
        self.vadState = await vad.makeStreamState()
    }

    /// Call at the start of every capture stream.
    func reset(streamStartDate: Date) async {
        vadState = await vad.makeStreamState()
        self.streamStartDate = streamStartDate
        buffer.removeAll(keepingCapacity: true)
        bufferStart = 0
        processed = 0
        speechStart = nil
        lastPartialAt = 0
    }

    func process(_ chunk: [Float]) async -> [TranscriberEvent] {
        buffer.append(contentsOf: chunk)
        processed += chunk.count

        let result: VadStreamResult
        do {
            result = try await vad.processStreamingChunk(chunk, state: vadState, config: segmentation)
        } catch {
            return []
        }
        vadState = result.state

        var events: [TranscriberEvent] = []

        if let event = result.event {
            switch event.kind {
            case .speechStart:
                speechStart = max(event.sampleIndex, bufferStart)
                lastPartialAt = processed
                events.append(.speechStarted)
            case .speechEnd:
                if let start = speechStart {
                    events += await finish(from: start, to: min(event.sampleIndex, processed))
                }
                speechStart = nil
                events.append(.speechEnded)
            }
        } else if let start = speechStart {
            let length = processed - start
            if length >= Self.hardMaxSamples || (length >= Self.softMaxSamples && result.probability < 0.5) {
                events += await finish(from: start, to: processed)
                speechStart = processed
                lastPartialAt = processed
            } else if processed - lastPartialAt >= Self.partialIntervalSamples {
                lastPartialAt = processed
                if let text = await transcribe(slice(start, processed))?.text, !text.isEmpty {
                    events.append(.partial(text))
                }
            }
        }

        trimBuffer()
        return events
    }

    /// Closes any in-progress utterance, e.g. when capture stops.
    func flush() async -> [TranscriberEvent] {
        guard let start = speechStart else { return [] }
        speechStart = nil
        return await finish(from: start, to: processed) + [.speechEnded]
    }

    private func finish(from start: Int, to end: Int) async -> [TranscriberEvent] {
        guard end - start >= Self.minUtteranceSamples else { return [] }
        let samples = slice(start, end)
        guard let result = await transcribe(samples) else { return [] }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        return [
            .utterance(
                Utterance(
                    start: date(at: start), end: date(at: end), samples: samples,
                    text: text, confidence: result.confidence))
        ]
    }

    private func transcribe(_ samples: [Float]) async -> ASRResult? {
        do {
            var state = TdtDecoderState.make(decoderLayers: await asr.decoderLayerCount)
            return try await asr.transcribe(samples, decoderState: &state)
        } catch {
            return nil
        }
    }

    private func slice(_ start: Int, _ end: Int) -> [Float] {
        let lower = max(start - bufferStart, 0)
        let upper = min(end - bufferStart, buffer.count)
        guard lower < upper else { return [] }
        return Array(buffer[lower..<upper])
    }

    private func trimBuffer() {
        let keepFrom = (speechStart ?? processed) - Self.prerollSamples
        let drop = keepFrom - bufferStart
        guard drop > 0 else { return }
        buffer.removeFirst(min(drop, buffer.count))
        bufferStart += drop
    }

    private func date(at sample: Int) -> Date {
        streamStartDate.addingTimeInterval(Double(sample) / Double(Self.sampleRate))
    }
}
