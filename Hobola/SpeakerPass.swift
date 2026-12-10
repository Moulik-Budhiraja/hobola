import FluidAudio
import Foundation

/// Decides who said each word with a whole conversation in view. A
/// conversation's utterances are joined with short silences and run through
/// Nemotron-3, which follows each voice across the conversation, including
/// short replies like "yeah" that per-utterance detection misses. Each voice
/// it finds is then matched to the saved speakers by its WeSpeaker embedding.
///
/// On recordings labelled by hand this was right on 95.5% of words, against
/// 79.4% for per-utterance detection with live matching alone.
actor SpeakerPass {
    /// Utterances further apart than this are different conversations.
    static let conversationGap: TimeInterval = 15 * 60
    /// Longest stretch of speech diarized in one run. Longer conversations are
    /// split, and voice matching links the parts.
    static let maxChunkSeconds: TimeInterval = 40 * 60
    private static let rate = VadManager.sampleRate
    /// Silence put between utterances when they are joined.
    private static let joinSamples = rate / 2
    /// Voices with less audio than this get no embedding.
    private static let minEmbeddingSamples = rate

    private let backend: MLInferenceBackend
    private let registry: SpeakerRegistry

    init(backend: MLInferenceBackend, registry: SpeakerRegistry) {
        self.backend = backend
        self.registry = registry
    }

    /// What one run found in a chunk, before anyone decides who the voices are.
    struct Heard: Sendable {
        var voices: [HeardVoice] = []
        /// Each labelled segment's words, and the index into `voices` of whoever said each one.
        var words: [UUID: [(word: TimedWord, voice: Int?)]] = [:]
        /// Word timings recovered from audio, to save.
        var recovered: [UUID: [TimedWord]] = [:]
    }

    struct Update: Sendable {
        var turns: [UUID: [SpeakerTurn]] = [:]
        var words: [UUID: [TimedWord]] = [:]
    }

    /// Splits segments, oldest first, into conversations at long silences, and
    /// long conversations into chunks. A call is its own conversation, apart
    /// from in-person speech around it. Callers leave out the microphone side
    /// of calls, which is always the owner.
    static func chunks(_ segments: [TranscriptSegment]) -> [[TranscriptSegment]] {
        var chunks: [[TranscriptSegment]] = []
        var seconds: TimeInterval = 0
        for segment in segments {
            let duration = segment.end.timeIntervalSince(segment.start)
            if let last = chunks.last?.last,
                segment.start.timeIntervalSince(last.end) < conversationGap,
                segment.callId == last.callId,
                seconds + duration <= maxChunkSeconds
            {
                chunks[chunks.count - 1].append(segment)
                seconds += duration
            } else {
                chunks.append([segment])
                seconds = duration
            }
        }
        return chunks
    }

    /// New speaker turns for one chunk. `learn` lets the voices refine the
    /// saved speakers, for a conversation that has ended. `keepAudio` holds
    /// on to the chunk's decoded audio for the next run, for a conversation
    /// still going on; otherwise it's let go once this run is done, since a
    /// long conversation's audio is over 100 MB.
    func label(_ chunk: [TranscriptSegment], audio urls: [UUID: URL], learn: Bool, keepAudio: Bool) async -> Update {
        // The other side of a call can't be the owner.
        let excludingOwner = chunk.first?.track == .remote
        guard let heard = await listen(chunk, audio: urls, keepAudio: keepAudio) else { return Update() }
        let speakers = await registry.resolve(heard.voices, learn: learn, excludingOwner: excludingOwner)
        return Update(turns: Self.turns(heard, speakers: speakers), words: heard.recovered)
    }

    /// Diarizes a chunk and embeds each voice in it in the short-lived
    /// `speaker-worker` subprocess so Nemotron-3's GPU/IOSurface buffers and
    /// joined audio never live in the main app process.
    func listen(_ chunk: [TranscriptSegment], audio urls: [UUID: URL], keepAudio: Bool = false) async -> Heard? {
        let inputs: [MLSpeakerSegmentInput] = chunk.compactMap { segment in
            guard let url = urls[segment.id] else { return nil }
            return MLSpeakerSegmentInput(
                id: segment.id, start: segment.start, end: segment.end,
                text: segment.text, audioPath: url.path, words: segment.words)
        }
        guard !inputs.isEmpty, let output = await backend.speakerPassListen(inputs) else { return nil }
        var heard = Heard()
        heard.voices = output.voices.map {
            HeardVoice(embedding: $0.embedding, soloSeconds: $0.soloSeconds, date: $0.date)
        }
        heard.words = output.words.mapValues { list in
            list.map { ($0.word, $0.voice) }
        }
        heard.recovered = output.recovered
        return heard
    }

    /// Turns from labelled words, given who each voice is.
    static func turns(_ heard: Heard, speakers: [UUID?]) -> [UUID: [SpeakerTurn]] {
        heard.words.mapValues { words in
            var turns: [SpeakerTurn] = []
            var run: (speaker: UUID?, start: TimeInterval, end: TimeInterval, words: [String])?
            for (word, voice) in words {
                let speaker = voice.flatMap { speakers[$0] }
                if let current = run, current.speaker == speaker {
                    run = (speaker, current.start, word.end, current.words + [word.text])
                } else {
                    if let current = run {
                        turns.append(SpeakerTurn(
                            speakerId: current.speaker, start: current.start, end: current.end,
                            text: current.words.joined(separator: " ")))
                    }
                    run = (speaker, word.start, word.end, [word.text])
                }
            }
            if let current = run {
                turns.append(SpeakerTurn(
                    speakerId: current.speaker, start: current.start, end: current.end,
                    text: current.words.joined(separator: " ")))
            }
            return turns
        }
    }

    /// Gives the saved text's words the times of the same words transcribed
    /// again. Audio saved as .m4a can come back with a word or two different,
    /// so words are matched by longest common subsequence, and words with no
    /// match share the time between their matched neighbours.
    static func align(_ text: String, to recognized: [TimedWord], duration: TimeInterval) -> [TimedWord] {
        let tokens = text.split(separator: " ").map(String.init)
        guard !tokens.isEmpty else { return [] }
        func key(_ word: String) -> String { word.lowercased().filter { $0.isLetter || $0.isNumber } }
        let a = tokens.map(key)
        let b = recognized.map { key($0.text) }

        var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                table[i][j] = a[i] == b[j] && !a[i].isEmpty ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
            }
        }
        var times = [(start: TimeInterval, end: TimeInterval)?](repeating: nil, count: a.count)
        var i = 0
        var j = 0
        while i < a.count && j < b.count {
            if a[i] == b[j] && !a[i].isEmpty {
                times[i] = (recognized[j].start, recognized[j].end)
                i += 1
                j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }

        // Spread unmatched runs evenly over the gap around them.
        var index = 0
        while index < a.count {
            guard times[index] == nil else {
                index += 1
                continue
            }
            var end = index
            while end < a.count && times[end] == nil { end += 1 }
            let from = index > 0 ? times[index - 1]!.end : 0
            let to = end < a.count ? times[end]!.start : max(recognized.last?.end ?? duration, from)
            let step = (to - from) / Double(end - index)
            for k in index..<end {
                times[k] = (from + step * Double(k - index), from + step * Double(k - index + 1))
            }
            index = end
        }
        return zip(tokens, times).map { TimedWord(text: $0, start: $1!.start, end: $1!.end) }
    }

    private static func slice(_ samples: [Float], _ start: TimeInterval, _ end: TimeInterval) -> ArraySlice<Float> {
        let lower = min(max(Int(start * Double(rate)), 0), samples.count)
        let upper = min(max(Int(end * Double(rate)), lower), samples.count)
        return samples[lower..<upper]
    }
}
