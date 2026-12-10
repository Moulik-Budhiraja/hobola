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

    /// Audio kept before a speech start so the VAD's look-back padding and
    /// acoustic gate's 3 s preroll are always covered.
    private static let prerollSamples = sampleRate
    private static let gatePrerollSamples = 13 * chunkSize
    /// Utterances shorter than this are VAD blips and get dropped.
    private static let minUtteranceSamples = sampleRate / 2
    /// Past this length, cut the utterance at the next quiet chunk.
    private static let softMaxSamples = 12 * sampleRate
    /// Past this length, cut the utterance no matter what.
    private static let hardMaxSamples = 20 * sampleRate
    private static let partialIntervalSamples = sampleRate * 3 / 2

    private let streamId: String
    private let backend: MLInferenceBackend
    private let speakers: SpeakerRegistry
    /// Live capture shows what's being said as it's said. Recordings
    /// transcribed after the fact skip that.
    private let emitsPartials: Bool
    private let speakerMode: Speakers
    /// Live in-person capture gates silent rooms in pure DSP so the ML worker
    /// process isn't even spawned while nobody is speaking.
    private let usesAcousticGate: Bool
    private var gate = AcousticGate()
    private let minSpeechDuration: Double = 0.25
    private let minSilenceDuration: Double = 0.8
    private let speechPadding: Double = 0.2

    private var streamStartDate = Date()
    private var buffer: [Float] = []
    private var bufferStart = 0
    private var processed = 0
    /// Absolute stream sample position corresponding to sample 0 of the
    /// worker's current `VadStreamState`.
    private var vadBaseSample = 0
    private var speechStart: Int?
    private var lastPartialAt = 0
    /// Where the last finished utterance ended.
    private var lastFinished = 0

    init(
        streamId: String,
        backend: MLInferenceBackend,
        speakers: SpeakerRegistry,
        emitsPartials: Bool = true,
        speakerMode: Speakers = .anyone,
        usesAcousticGate: Bool = false
    ) {
        self.streamId = streamId
        self.backend = backend
        self.speakers = speakers
        self.emitsPartials = emitsPartials
        self.speakerMode = speakerMode
        self.usesAcousticGate = usesAcousticGate
    }

    /// Call at the start of every capture stream.
    func reset(streamStartDate: Date) async {
        await backend.vadReset(streamId: streamId)
        gate.reset()
        self.streamStartDate = streamStartDate
        buffer.removeAll(keepingCapacity: false)
        bufferStart = 0
        processed = 0
        vadBaseSample = 0
        speechStart = nil
        lastPartialAt = 0
        lastFinished = 0
    }

    func process(_ chunk: [Float]) async -> [TranscriberEvent] {
        buffer.append(contentsOf: chunk)
        processed += chunk.count

        if usesAcousticGate {
            switch gate.process(chunk, forceOpen: speechStart != nil) {
            case .silent:
                trimBuffer()
                return []
            case .closed:
                await backend.markStreamQuiet(streamId: streamId)
                trimBuffer()
                return []
            case .opened(let preroll, let current):
                // Reset VAD state for the newly opened burst and anchor
                // `vadBaseSample` to the start of the preroll we're about to replay.
                let burstChunks = preroll + [current]
                let burstSamples = burstChunks.reduce(0) { $0 + $1.count }
                vadBaseSample = processed - burstSamples
                await backend.vadReset(streamId: streamId)
                var events: [TranscriberEvent] = []
                var cursor = vadBaseSample
                for piece in burstChunks {
                    cursor += piece.count
                    events += await processThroughVad(piece, streamPosition: cursor)
                }
                trimBuffer()
                return events
            case .active(let current):
                let events = await processThroughVad(current, streamPosition: processed)
                trimBuffer()
                return events
            }
        }

        let events = await processThroughVad(chunk, streamPosition: processed)
        trimBuffer()
        return events
    }

    private func processThroughVad(_ chunk: [Float], streamPosition: Int) async -> [TranscriberEvent] {
        guard let result = await backend.vadProcess(
            streamId: streamId, chunk: chunk,
            minSpeech: minSpeechDuration, minSilence: minSilenceDuration, padding: speechPadding)
        else { return [] }

        if result.wasReset {
            vadBaseSample = streamPosition - chunk.count
        }

        var events: [TranscriberEvent] = []

        if let event = result.event {
            let absoluteIndex = vadBaseSample + event.sampleIndex
            switch event.kind {
            case .speechStart:
                speechStart = max(absoluteIndex, bufferStart)
                lastPartialAt = streamPosition
                events.append(.speechStarted)
            case .speechEnd:
                if let start = speechStart {
                    events += await finish(from: start, to: min(absoluteIndex, streamPosition))
                }
                speechStart = nil
                events.append(.speechEnded)
            }
        } else if let start = speechStart {
            let length = streamPosition - start
            if length >= Self.hardMaxSamples || (length >= Self.softMaxSamples && result.probability < 0.5) {
                events += await finish(from: start, to: streamPosition)
                speechStart = streamPosition
                lastPartialAt = streamPosition
            } else if emitsPartials, streamPosition - lastPartialAt >= Self.partialIntervalSamples {
                lastPartialAt = streamPosition
                if let text = await transcribe(slice(start, streamPosition))?.text, !text.isEmpty {
                    events.append(.partial(text))
                }
            }
        }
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
        let samples = slice(start, end)
        guard let result = await transcribe(samples) else { return [] }
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }

        let startDate = date(at: start)
        return [
            .utterance(
                Utterance(
                    start: startDate, end: date(at: end), samples: samples,
                    text: text, confidence: result.confidence,
                    turns: await speakerTurns(for: samples, result: result, at: startDate),
                    words: result.words))
        ]
    }

    /// Transcribes audio again only for its word timings, for segments saved
    /// before words were kept.
    func words(for samples: [Float]) async -> [TimedWord]? {
        guard let result = await transcribe(samples) else { return nil }
        return result.words
    }

    /// Transcribes and labels speakers in audio that was recorded earlier.
    func speakerTurns(for samples: [Float], at date: Date) async -> [SpeakerTurn]? {
        guard let result = await transcribe(samples) else { return nil }
        return await speakerTurns(for: samples, result: result, at: date)
    }

    private func speakerTurns(for samples: [Float], result: MLTranscription, at date: Date) async -> [SpeakerTurn] {
        let duration = Double(samples.count) / Double(Self.sampleRate)
        let spans: [SpeakerSpan]
        switch speakerMode {
        case .anyone: spans = await speakers.identify(samples, at: date)
        case .othersThanOwner: spans = await speakers.identify(samples, at: date, excludingOwner: true)
        case .owner:
            let owner = await speakers.ensureOwner(at: date)
            spans = [SpeakerSpan(speakerId: owner, start: 0, end: duration, activity: 1)]
        }
        let words = result.words.map { WordTiming(word: $0.text, startTime: $0.start, endTime: $0.end) }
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

    private func transcribe(_ samples: [Float]) async -> MLTranscription? {
        await backend.transcribe(samples)
    }

    private func slice(_ start: Int, _ end: Int) -> [Float] {
        let lower = max(start - bufferStart, 0)
        let upper = min(end - bufferStart, buffer.count)
        guard lower < upper else { return [] }
        return Array(buffer[lower..<upper])
    }

    private func trimBuffer() {
        let keepMargin = usesAcousticGate ? Self.gatePrerollSamples : Self.prerollSamples
        let keepFrom = (speechStart ?? processed) - keepMargin
        let drop = keepFrom - bufferStart
        guard drop > 0 else { return }
        buffer.removeFirst(min(drop, buffer.count))
        bufferStart += drop
    }

    private func date(at sample: Int) -> Date {
        streamStartDate.addingTimeInterval(Double(sample) / Double(Self.sampleRate))
    }
}
