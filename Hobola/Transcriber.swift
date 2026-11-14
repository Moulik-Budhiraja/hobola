import FluidAudio
import Foundation

/// A finished stretch of speech with its transcript.
struct Utterance: Sendable {
    let start: Date
    let end: Date
    let samples: [Float]
    let text: String
    let confidence: Float
    let turns: [SpeakerTurn]
    let words: [TimedWord]
}

/// Part of an utterance spoken by one speaker. Times are seconds from the utterance start.
struct SpeakerTurn: Codable, Hashable {
    let speakerId: UUID?
    let start: TimeInterval
    let end: TimeInterval
    let text: String
    /// Set when the user assigned this line's speaker, so re-running speaker
    /// detection keeps it.
    var isManual: Bool? = nil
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
    /// Who the voices in this stream can be.
    enum Speakers: Sendable {
        /// Anyone, decided by voice. In-person speech.
        case anyone
        /// Always the owner: the microphone side of a call.
        case owner
        /// Anyone but the owner: the other side of a call.
        case othersThanOwner
    }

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
    private let speakers: SpeakerRegistry
    /// Live capture shows what's being said as it's said. Recordings
    /// transcribed after the fact skip that.
    private let emitsPartials: Bool
    private let speakerMode: Speakers
    private let segmentation = VadSegmentationConfig(
        minSpeechDuration: 0.25, minSilenceDuration: 0.8, speechPadding: 0.2)

    private var vadState: VadStreamState
    private var streamStartDate = Date()
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var processed = 0
    private var speechStart: Int?
    private var lastPartialAt = 0
    /// Takes the Mac's own sound out of a stretch heard from a date, when
    /// the Mac was playing then. Set for the microphone that listens in person.
    private var cleaner: (@Sendable ([Float], Date) -> EchoCanceller.Result?)?

    func setCleaner(_ cleaner: (@Sendable ([Float], Date) -> EchoCanceller.Result?)?) {
        self.cleaner = cleaner
    }

    /// The stretch to transcribe: as heard, or with the Mac's sound taken
    /// out. Nil when the Mac's sound was all there was.
    private func cleaned(_ samples: [Float], at date: Date) -> [Float]? {
        guard let result = cleaner?(samples, date) else { return samples }
        if result.isOnlyTheMac {
            print(String(format: "Left out %.1f s that was the Mac's own sound (%.0f%% of it)", Double(samples.count) / Double(Self.sampleRate), result.removed * 100))
            return nil
        }
        return result.removed >= EchoCanceller.worthUsing ? result.residual : samples
    }
    /// Where the last finished utterance ended.
    private var lastFinished = 0

    init(
        vad: VadManager, asr: AsrManager, speakers: SpeakerRegistry, emitsPartials: Bool = true,
        speakerMode: Speakers = .anyone
    ) async {
        self.vad = vad
        self.asr = asr
        self.speakers = speakers
        self.emitsPartials = emitsPartials
        self.speakerMode = speakerMode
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
        lastFinished = 0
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
            } else if emitsPartials, processed - lastPartialAt >= Self.partialIntervalSamples {
                lastPartialAt = processed
                if let heard = cleaned(slice(start, processed), at: date(at: start)),
                    let text = await transcribe(heard)?.text, !text.isEmpty
                {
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

    /// Gives up what a stopping stream hasn't finished, for the stream that
    /// takes over to start with: the utterance being said, or the last
    /// second when nobody is speaking. Nothing in it has been transcribed.
    func takeUnfinished() -> (samples: [Float], start: Date)? {
        let wanted = speechStart.map { $0 - Self.sampleRate / 2 } ?? processed - Self.sampleRate
        let from = max(wanted, lastFinished, bufferStart)
        speechStart = nil
        let samples = slice(from, processed)
        guard !samples.isEmpty else { return nil }
        return (samples, date(at: from))
    }

    private func finish(from start: Int, to end: Int) async -> [TranscriberEvent] {
        lastFinished = max(lastFinished, end)
        guard end - start >= Self.minUtteranceSamples else { return [] }
        let startDate = date(at: start)
        // A line that was only the Mac playing something is dropped here,
        // before it is transcribed or given a speaker.
        guard let samples = cleaned(slice(start, end), at: startDate) else { return [] }
        guard let result = await transcribe(samples) else { return [] }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        return [
            .utterance(
                Utterance(
                    start: startDate, end: date(at: end), samples: samples,
                    text: text, confidence: result.confidence,
                    turns: await speakerTurns(for: samples, result: result, at: startDate),
                    words: Self.timedWords(result)))
        ]
    }

    /// Transcribes audio again only for its word timings, for segments saved
    /// before words were kept.
    func words(for samples: [Float]) async -> [TimedWord]? {
        guard let result = await transcribe(samples) else { return nil }
        return Self.timedWords(result)
    }

    private static func timedWords(_ result: ASRResult) -> [TimedWord] {
        buildWordTimings(from: result.tokenTimings ?? []).map {
            TimedWord(text: $0.word, start: $0.startTime, end: $0.endTime)
        }
    }

    /// Transcribes and labels speakers in audio that was recorded earlier.
    func speakerTurns(for samples: [Float], at date: Date) async -> [SpeakerTurn]? {
        guard let result = await transcribe(samples) else { return nil }
        return await speakerTurns(for: samples, result: result, at: date)
    }

    private func speakerTurns(for samples: [Float], result: ASRResult, at date: Date) async -> [SpeakerTurn] {
        let duration = Double(samples.count) / Double(Self.sampleRate)
        let spans: [SpeakerSpan]
        switch speakerMode {
        case .anyone: spans = await speakers.identify(samples, at: date)
        case .othersThanOwner: spans = await speakers.identify(samples, at: date, excludingOwner: true)
        case .owner:
            let owner = await speakers.ensureOwner(at: date)
            spans = [SpeakerSpan(speakerId: owner, start: 0, end: duration, activity: 1)]
        }
        let words = buildWordTimings(from: result.tokenTimings ?? [])
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return Self.turns(words: words, spans: spans, text: text, duration: duration)
    }

    /// Gives each word the speaker whose span contains its midpoint (or the
    /// nearest span), then joins runs of words by the same speaker.
    static func turns(
        words: [WordTiming], spans: [SpeakerSpan], text: String, duration: TimeInterval
    ) -> [SpeakerTurn] {
        guard !words.isEmpty else {
            let longest = spans.max { ($0.end - $0.start) < ($1.end - $1.start) }
            return [SpeakerTurn(speakerId: longest?.speakerId, start: 0, end: duration, text: text)]
        }

        func speaker(at time: TimeInterval) -> UUID? {
            // When people talk over each other, the more active voice gets the word.
            if let span = spans.filter({ $0.start <= time && time <= $0.end }).max(by: { $0.activity < $1.activity }) {
                return span.speakerId
            }
            return spans.min {
                min(abs($0.start - time), abs($0.end - time)) < min(abs($1.start - time), abs($1.end - time))
            }?.speakerId
        }

        // No smoothing of lone words: a one-word turn between two runs of the
        // same speaker is usually a real "yeah" or "okay" from someone else.
        let ids = words.map { speaker(at: ($0.startTime + $0.endTime) / 2) }

        var turns: [SpeakerTurn] = []
        var current: (speakerId: UUID?, start: TimeInterval, end: TimeInterval, words: [String])?
        for (word, id) in zip(words, ids) {
            if let run = current, run.speakerId == id {
                current = (id, run.start, word.endTime, run.words + [word.word])
            } else {
                if let run = current {
                    turns.append(SpeakerTurn(
                        speakerId: run.speakerId, start: run.start, end: run.end,
                        text: run.words.joined(separator: " ")))
                }
                current = (id, word.startTime, word.endTime, [word.word])
            }
        }
        if let run = current {
            turns.append(SpeakerTurn(
                speakerId: run.speakerId, start: run.start, end: run.end,
                text: run.words.joined(separator: " ")))
        }
        return turns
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
