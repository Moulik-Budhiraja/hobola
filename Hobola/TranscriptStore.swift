import AVFoundation
import Foundation

struct TranscriptSegment: Codable, Identifiable, Hashable {
    let id: UUID
    let start: Date
    let end: Date
    let text: String
    let confidence: Float
    /// Path of the segment's audio, relative to the day folder.
    let audioFile: String
    /// Who said what. Missing on segments recorded before speaker detection existed.
    var turns: [SpeakerTurn]?
    /// The iPhone recording it was transcribed from. Nil when this Mac heard it.
    var recordingId: String? = nil
    /// Every word with its time, so speakers can be decided again later.
    /// Missing on segments saved before words were kept.
    var words: [TimedWord]? = nil
    /// Set once `LanguagePass` has looked at a line that didn't read as
    /// English: "hi" or "zh" when it was transcribed again in that language,
    /// "en" when it was left as it was.
    var language: String? = nil
    /// What the English transcriber wrote, kept when the text was replaced.
    var heardAs: String? = nil
    /// The call it was said on. Nil for in-person speech.
    var callId: String? = nil
    /// Which side of the call: the owner's microphone or the call's audio.
    var track: CallTrack? = nil
    /// Set once `LineReview` has read the line in context and fixed what it
    /// could, whether or not it changed anything.
    var reviewed: Bool? = nil
}

/// One transcribed word. Times are seconds from the utterance start.
struct TimedWord: Codable, Hashable {
    let text: String
    let start: TimeInterval
    let end: TimeInterval

    enum CodingKeys: String, CodingKey {
        case text = "w"
        case start = "s"
        case end = "e"
    }
}

/// Saves each utterance as an .m4a plus one line in that day's transcript.jsonl:
///
///     Recordings/2026-10-12/transcript.jsonl
///     Recordings/2026-10-12/audio/143205-<id>.m4a
actor TranscriptStore {
    /// Everything Hobola saves. `HOBOLA_DATA_DIR` overrides it, which keeps test runs out of real data.
    static let dataURL: URL = {
        if let override = ProcessInfo.processInfo.environment["HOBOLA_DATA_DIR"] {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Hobola", isDirectory: true)
    }()

    static let rootURL = dataURL.appendingPathComponent("Recordings", isDirectory: true)

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TranscriptStore.isoFormatter.string(from: date))
        }
        return encoder
    }()

    private let decoder = TranscriptStore.segmentDecoder

    private nonisolated(unsafe) static let segmentDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            guard let date = TranscriptStore.isoFormatter.date(from: string) else {
                throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: string))
            }
            return date
        }
        return decoder
    }()

    func save(
        _ utterance: Utterance, recordingId: String? = nil, call: (id: String, track: CallTrack)? = nil
    ) throws -> TranscriptSegment {
        let id = UUID()
        let dayURL = Self.dayURL(for: utterance.start)
        let audioDir = dayURL.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        let audioName = "audio/\(Self.timeFormatter.string(from: utterance.start))-\(id.uuidString.prefix(8)).m4a"
        try writeAudio(utterance.samples, to: dayURL.appendingPathComponent(audioName))

        let segment = TranscriptSegment(
            id: id, start: utterance.start, end: utterance.end, text: utterance.text,
            confidence: utterance.confidence, audioFile: audioName, turns: utterance.turns,
            recordingId: recordingId, words: utterance.words, callId: call?.id, track: call?.track)
        try append(segment, to: dayURL.appendingPathComponent("transcript.jsonl"))
        return segment
    }

    func loadSegments(for day: Date) -> [TranscriptSegment] {
        let url = Self.dayURL(for: day).appendingPathComponent("transcript.jsonl")
        guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else {
            return []
        }
        return text.split(separator: "\n").compactMap { line in
            try? decoder.decode(TranscriptSegment.self, from: Data(line.utf8))
        }
    }

    /// Every saved segment, oldest first, read straight from disk. For readers
    /// outside the app's actors, like the `hobola` command.
    nonisolated static func allSegments() -> [TranscriptSegment] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: rootURL.path)) ?? []
        var segments: [TranscriptSegment] = []
        for name in names where dayFormatter.date(from: name) != nil {
            let url = rootURL.appendingPathComponent(name).appendingPathComponent("transcript.jsonl")
            guard let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) else { continue }
            segments += text.split(separator: "\n").compactMap { line in
                try? segmentDecoder.decode(TranscriptSegment.self, from: Data(line.utf8))
            }
        }
        return segments.sorted { $0.start < $1.start }
    }

    /// Every day that has a transcript, oldest first.
    func days() -> [Date] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.rootURL.path)) ?? []
        return names.compactMap { Self.dayFormatter.date(from: $0) }.sorted()
    }

    nonisolated func audioURL(for segment: TranscriptSegment) -> URL {
        Self.dayURL(for: segment.start).appendingPathComponent(segment.audioFile)
    }

    /// Rewrites one day's transcript with new speaker turns for the given segments.
    func updateTurns(_ turns: [UUID: [SpeakerTurn]], on day: Date) throws {
        try updateSpeakers(turns, words: [:], on: day)
    }

    /// Rewrites one day's transcript with these segments in place of the ones
    /// with the same IDs.
    func replace(_ segments: [TranscriptSegment], on day: Date) throws {
        guard !segments.isEmpty else { return }
        let byId = Dictionary(segments.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let url = Self.dayURL(for: day).appendingPathComponent("transcript.jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        var output = Data()
        for line in text.split(separator: "\n") {
            if let segment = try? decoder.decode(TranscriptSegment.self, from: Data(line.utf8)), let new = byId[segment.id] {
                output.append(try encoder.encode(new))
            } else {
                output.append(Data(line.utf8))
            }
            output.append(0x0A)
        }
        try output.write(to: url, options: .atomic)
    }

    /// Marks these lines read by `LineReview` and makes its edits, on the
    /// lines as saved now rather than copies from before the save.
    func applyReview(_ ids: Set<UUID>, edits: [LineReview.Edit], on day: Date) throws {
        guard !ids.isEmpty else { return }
        let byLine = Dictionary(grouping: edits, by: \.segmentId)
        let url = Self.dayURL(for: day).appendingPathComponent("transcript.jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        var output = Data()
        for line in text.split(separator: "\n") {
            if let segment = try? decoder.decode(TranscriptSegment.self, from: Data(line.utf8)), ids.contains(segment.id) {
                output.append(try encoder.encode(LineReview.applying(byLine[segment.id] ?? [], to: segment).segment))
            } else {
                output.append(Data(line.utf8))
            }
            output.append(0x0A)
        }
        try output.write(to: url, options: .atomic)
    }

    /// Rewrites one day's transcript with new speaker turns, and word timings
    /// recovered for segments saved without them.
    func updateSpeakers(_ turns: [UUID: [SpeakerTurn]], words: [UUID: [TimedWord]], on day: Date) throws {
        guard !turns.isEmpty || !words.isEmpty else { return }
        let url = Self.dayURL(for: day).appendingPathComponent("transcript.jsonl")
        let text = try String(contentsOf: url, encoding: .utf8)
        var output = Data()
        for line in text.split(separator: "\n") {
            if var segment = try? decoder.decode(TranscriptSegment.self, from: Data(line.utf8)),
                turns[segment.id] != nil || words[segment.id] != nil
            {
                if let newTurns = turns[segment.id] { segment.turns = newTurns }
                if let newWords = words[segment.id] { segment.words = newWords }
                output.append(try encoder.encode(segment))
            } else {
                output.append(Data(line.utf8))
            }
            output.append(0x0A)
        }
        try output.write(to: url, options: .atomic)
    }

    /// Deletes what an iPhone recording added on these days, so a recording
    /// that was cut off partway can be transcribed again from the start.
    /// Returns the IDs removed.
    func removeSegments(fromRecording recordingId: String, on days: [Date]) throws -> Set<UUID> {
        try removeSegments(on: days) { $0.recordingId == recordingId }
    }

    /// Deletes these utterances and their audio, for Forget.
    func removeSegments(_ ids: Set<UUID>, on days: [Date]) throws {
        _ = try removeSegments(on: days) { ids.contains($0.id) }
    }

    private func removeSegments(on days: [Date], where matches: (TranscriptSegment) -> Bool) throws -> Set<UUID> {
        var removed: Set<UUID> = []
        for day in Set(days.map { Self.dayFormatter.string(from: $0) }) {
            let dayURL = Self.rootURL.appendingPathComponent(day, isDirectory: true)
            let url = dayURL.appendingPathComponent("transcript.jsonl")
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
            var output = Data()
            for line in text.split(separator: "\n") {
                if let segment = try? decoder.decode(TranscriptSegment.self, from: Data(line.utf8)), matches(segment) {
                    removed.insert(segment.id)
                    try? FileManager.default.removeItem(at: dayURL.appendingPathComponent(segment.audioFile))
                    continue
                }
                output.append(Data(line.utf8))
                output.append(0x0A)
            }
            try output.write(to: url, options: .atomic)
        }
        return removed
    }

    private func append(_ segment: TranscriptSegment, to url: URL) throws {
        var line = try encoder.encode(segment)
        line.append(0x0A)
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    private func writeAudio(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioCapture.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        let file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        guard
            let buffer = AVAudioPCMBuffer(
                pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { return }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        try file.write(from: buffer)
    }

    private static func dayURL(for date: Date) -> URL {
        rootURL.appendingPathComponent(dayFormatter.string(from: date), isDirectory: true)
    }

    /// ISO 8601 with milliseconds, so segment times line up with the audio.
    private nonisolated(unsafe) static let isoFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HHmmss"
        return formatter
    }()
}
