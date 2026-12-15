import AVFoundation
import Foundation

struct TranscriptSegment: Codable, Identifiable, Hashable, @unchecked Sendable {
    private enum Storage {
        case cached(CachedDay, UInt32)
        case owned(Owned)
    }

    private final class Owned {
        let id: UUID
        let start: Date
        let end: Date
        let text: String
        let confidence: Float
        let audioFile: String
        var turns: [SpeakerTurn]?
        var recordingId: String?
        var words: [TimedWord]?
        var language: String?
        var heardAs: String?
        var callId: String?
        var track: CallTrack?
        var reviewed: Bool?

        init(
            id: UUID, start: Date, end: Date, text: String, confidence: Float, audioFile: String,
            turns: [SpeakerTurn]?, recordingId: String?, words: [TimedWord]?, language: String?,
            heardAs: String?, callId: String?, track: CallTrack?, reviewed: Bool?
        ) {
            self.id = id
            self.start = start
            self.end = end
            self.text = text
            self.confidence = confidence
            self.audioFile = audioFile
            self.turns = turns
            self.recordingId = recordingId
            self.words = words
            self.language = language
            self.heardAs = heardAs
            self.callId = callId
            self.track = track
            self.reviewed = reviewed
        }

        convenience init(from day: CachedDay, index: Int) {
            self.init(
                id: day.id(at: index),
                start: day.start(at: index),
                end: day.end(at: index),
                text: day.text(at: index),
                confidence: day.confidence(at: index),
                audioFile: day.audioFile(at: index),
                turns: day.turns(at: index),
                recordingId: day.recordingId(at: index),
                words: day.words(at: index),
                language: day.language(at: index),
                heardAs: day.heardAs(at: index),
                callId: day.callId(at: index),
                track: day.track(at: index),
                reviewed: day.reviewed(at: index))
        }

        func copy() -> Owned {
            Owned(
                id: id, start: start, end: end, text: text, confidence: confidence, audioFile: audioFile,
                turns: turns, recordingId: recordingId, words: words, language: language,
                heardAs: heardAs, callId: callId, track: track, reviewed: reviewed)
        }
    }

    private nonisolated(unsafe) static let placeholder = Owned(
        id: UUID(), start: .distantPast, end: .distantPast, text: "", confidence: 0, audioFile: "",
        turns: nil, recordingId: nil, words: nil, language: nil, heardAs: nil, callId: nil, track: nil, reviewed: nil)

    private var storage: Storage

    init(
        id: UUID,
        start: Date,
        end: Date,
        text: String,
        confidence: Float,
        audioFile: String,
        turns: [SpeakerTurn]? = nil,
        recordingId: String? = nil,
        words: [TimedWord]? = nil,
        language: String? = nil,
        heardAs: String? = nil,
        callId: String? = nil,
        track: CallTrack? = nil,
        reviewed: Bool? = nil
    ) {
        self.storage = .owned(
            Owned(
                id: id, start: start, end: end, text: text, confidence: confidence, audioFile: audioFile,
                turns: turns, recordingId: recordingId, words: words, language: language,
                heardAs: heardAs, callId: callId, track: track, reviewed: reviewed))
    }

    init(cached day: CachedDay, index: UInt32) {
        self.storage = .cached(day, index)
    }

    var id: UUID {
        switch storage {
        case .cached(let day, let index): day.id(at: Int(index))
        case .owned(let box): box.id
        }
    }

    var start: Date {
        switch storage {
        case .cached(let day, let index): day.start(at: Int(index))
        case .owned(let box): box.start
        }
    }

    var end: Date {
        switch storage {
        case .cached(let day, let index): day.end(at: Int(index))
        case .owned(let box): box.end
        }
    }

    var text: String {
        switch storage {
        case .cached(let day, let index): day.text(at: Int(index))
        case .owned(let box): box.text
        }
    }

    var confidence: Float {
        switch storage {
        case .cached(let day, let index): day.confidence(at: Int(index))
        case .owned(let box): box.confidence
        }
    }

    /// Path of the segment's audio, relative to the day folder.
    var audioFile: String {
        switch storage {
        case .cached(let day, let index): day.audioFile(at: Int(index))
        case .owned(let box): box.audioFile
        }
    }

    /// Who said what. Missing on segments recorded before speaker detection existed.
    var turns: [SpeakerTurn]? {
        get {
            switch storage {
            case .cached(let day, let index): day.turns(at: Int(index))
            case .owned(let box): box.turns
            }
        }
        set { uniqueOwned().turns = newValue }
    }

    /// Whether `turns` is non-nil, without decoding the turns array.
    var hasTurns: Bool {
        switch storage {
        case .cached(let day, let index): day.hasTurns(at: Int(index))
        case .owned(let box): box.turns != nil
        }
    }

    /// The iPhone recording it was transcribed from. Nil when this Mac heard it.
    var recordingId: String? {
        get {
            switch storage {
            case .cached(let day, let index): day.recordingId(at: Int(index))
            case .owned(let box): box.recordingId
            }
        }
        set { uniqueOwned().recordingId = newValue }
    }

    /// Every word with its time, so speakers can be decided again later.
    /// Missing on segments saved before words were kept.
    var words: [TimedWord]? {
        get {
            switch storage {
            case .cached(let day, let index): day.words(at: Int(index))
            case .owned(let box): box.words
            }
        }
        set { uniqueOwned().words = newValue }
    }

    /// Set once `LanguagePass` has looked at a line that didn't read as
    /// English: "hi" or "zh" when it was transcribed again in that language,
    /// "en" when it was left as it was.
    var language: String? {
        get {
            switch storage {
            case .cached(let day, let index): day.language(at: Int(index))
            case .owned(let box): box.language
            }
        }
        set { uniqueOwned().language = newValue }
    }

    /// What the English transcriber wrote, kept when the text was replaced.
    var heardAs: String? {
        get {
            switch storage {
            case .cached(let day, let index): day.heardAs(at: Int(index))
            case .owned(let box): box.heardAs
            }
        }
        set { uniqueOwned().heardAs = newValue }
    }

    /// The call it was said on. Nil for in-person speech.
    var callId: String? {
        get {
            switch storage {
            case .cached(let day, let index): day.callId(at: Int(index))
            case .owned(let box): box.callId
            }
        }
        set { uniqueOwned().callId = newValue }
    }

    /// Whether `callId` is non-nil, without allocating a string.
    var hasCallId: Bool {
        switch storage {
        case .cached(let day, let index): day.hasCallId(at: Int(index))
        case .owned(let box): box.callId != nil
        }
    }

    /// Which side of the call: the owner's microphone or the call's audio.
    var track: CallTrack? {
        get {
            switch storage {
            case .cached(let day, let index): day.track(at: Int(index))
            case .owned(let box): box.track
            }
        }
        set { uniqueOwned().track = newValue }
    }

    /// Set once `LineReview` has read the line in context and fixed what it
    /// could, whether or not it changed anything.
    var reviewed: Bool? {
        get {
            switch storage {
            case .cached(let day, let index): day.reviewed(at: Int(index))
            case .owned(let box): box.reviewed
            }
        }
        set { uniqueOwned().reviewed = newValue }
    }

    private mutating func takeOwned() -> Owned? {
        guard case .owned(let box) = storage else { return nil }
        storage = .owned(Self.placeholder)
        return box
    }

    private mutating func uniqueOwned() -> Owned {
        if var box = takeOwned() {
            if !isKnownUniquelyReferenced(&box) {
                box = box.copy()
            }
            storage = .owned(box)
            return box
        }
        guard case .cached(let day, let index) = storage else {
            fatalError("Unreachable storage state")
        }
        let owned = Owned(from: day, index: Int(index))
        storage = .owned(owned)
        return owned
    }

    enum CodingKeys: String, CodingKey {
        case id, start, end, text, confidence, audioFile, turns, recordingId, words, language, heardAs, callId, track,
            reviewed
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try c.decode(UUID.self, forKey: .id),
            start: try c.decode(Date.self, forKey: .start),
            end: try c.decode(Date.self, forKey: .end),
            text: try c.decode(String.self, forKey: .text),
            confidence: try c.decode(Float.self, forKey: .confidence),
            audioFile: try c.decode(String.self, forKey: .audioFile),
            turns: try c.decodeIfPresent([SpeakerTurn].self, forKey: .turns),
            recordingId: try c.decodeIfPresent(String.self, forKey: .recordingId),
            words: try c.decodeIfPresent([TimedWord].self, forKey: .words),
            language: try c.decodeIfPresent(String.self, forKey: .language),
            heardAs: try c.decodeIfPresent(String.self, forKey: .heardAs),
            callId: try c.decodeIfPresent(String.self, forKey: .callId),
            track: try c.decodeIfPresent(CallTrack.self, forKey: .track),
            reviewed: try c.decodeIfPresent(Bool.self, forKey: .reviewed))
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(start, forKey: .start)
        try c.encode(end, forKey: .end)
        try c.encode(text, forKey: .text)
        try c.encode(confidence, forKey: .confidence)
        try c.encode(audioFile, forKey: .audioFile)
        try c.encodeIfPresent(turns, forKey: .turns)
        try c.encodeIfPresent(recordingId, forKey: .recordingId)
        try c.encodeIfPresent(words, forKey: .words)
        try c.encodeIfPresent(language, forKey: .language)
        try c.encodeIfPresent(heardAs, forKey: .heardAs)
        try c.encodeIfPresent(callId, forKey: .callId)
        try c.encodeIfPresent(track, forKey: .track)
        try c.encodeIfPresent(reviewed, forKey: .reviewed)
    }

    static func == (lhs: TranscriptSegment, rhs: TranscriptSegment) -> Bool {
        if case .cached(let ld, let li) = lhs.storage, case .cached(let rd, let ri) = rhs.storage,
            ld === rd && li == ri
        {
            return true
        }
        return lhs.id == rhs.id
            && lhs.start == rhs.start
            && lhs.end == rhs.end
            && lhs.text == rhs.text
            && lhs.confidence == rhs.confidence
            && lhs.audioFile == rhs.audioFile
            && lhs.turns == rhs.turns
            && lhs.recordingId == rhs.recordingId
            && lhs.words == rhs.words
            && lhs.language == rhs.language
            && lhs.heardAs == rhs.heardAs
            && lhs.callId == rhs.callId
            && lhs.track == rhs.track
            && lhs.reviewed == rhs.reviewed
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(start)
        hasher.combine(end)
        hasher.combine(text)
        hasher.combine(confidence)
        hasher.combine(audioFile)
        hasher.combine(turns)
        hasher.combine(recordingId)
        hasher.combine(words)
        hasher.combine(language)
        hasher.combine(heardAs)
        hasher.combine(callId)
        hasher.combine(track)
        hasher.combine(reviewed)
    }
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
        // Keep the original installation's folder. A fork with its own bundle
        // ID starts with an empty library, as does its bundled command.
        let id = Bundle.main.bundleIdentifier ?? "local.hobola"
        let folder = id == "dev.moulik.hobola" ? "Hobola" : id
        return support.appendingPathComponent(folder, isDirectory: true)
    }()

    static let rootURL = dataURL.appendingPathComponent("Recordings", isDirectory: true)
    static let cacheURL = TranscriptCache.cacheURL(in: dataURL)

    private lazy var encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(TranscriptStore.isoFormatter.string(from: date))
        }
        return encoder
    }()

    private lazy var decoder = TranscriptStore.segmentDecoder
    private static let fallbackDecoderLock = NSLock()

    nonisolated static func fallbackDecode(_ data: Data) throws -> TranscriptSegment {
        try fallbackDecoderLock.withLock {
            try segmentDecoder.decode(TranscriptSegment.self, from: data)
        }
    }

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
        let dayName = Self.dayFormatter.string(from: utterance.start)
        let dayURL = Self.rootURL.appendingPathComponent(dayName, isDirectory: true)
        let audioDir = dayURL.appendingPathComponent("audio", isDirectory: true)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)

        let audioName = "audio/\(Self.timeFormatter.string(from: utterance.start))-\(id.uuidString.prefix(8)).m4a"
        try writeAudio(utterance.samples, to: dayURL.appendingPathComponent(audioName))

        let segment = TranscriptSegment(
            id: id, start: utterance.start, end: utterance.end, text: utterance.text,
            confidence: utterance.confidence, audioFile: audioName, turns: utterance.turns,
            recordingId: recordingId, words: utterance.words, callId: call?.id, track: call?.track)
        try append(segment, to: dayURL.appendingPathComponent("transcript.jsonl"))
        TranscriptCache.invalidate(dayName: dayName, cacheDir: Self.cacheURL)
        return segment
    }

    func loadSegments(for day: Date) -> [TranscriptSegment] {
        let dayName = Self.dayFormatter.string(from: day)
        return TranscriptCache.loadDay(dayName: dayName, rootURL: Self.rootURL, cacheDir: Self.cacheURL)?.segments() ?? []
    }

    /// Every saved segment, oldest first, loaded from the per-day binary cache.
    func loadAllSegments() -> [TranscriptSegment] {
        TranscriptCache.loadAll(rootURL: Self.rootURL, cacheDir: Self.cacheURL)
    }

    /// Cached days in chronological order, for readers that inspect headers or
    /// index fields without materialising every segment.
    func loadCachedDays() -> [CachedDay] {
        TranscriptCache.loadAllDays(rootURL: Self.rootURL, cacheDir: Self.cacheURL)
    }

    /// Days that still have at least one utterance without speaker turns.
    func loadDaysWithMissingTurns() -> [(day: Date, segments: [TranscriptSegment])] {
        var pending: [(Date, [TranscriptSegment])] = []
        for name in TranscriptCache.dayDirectoryNames(at: Self.rootURL.path) {
            guard let cached = TranscriptCache.loadDay(dayName: name, rootURL: Self.rootURL, cacheDir: Self.cacheURL),
                cached.hasMissingTurns,
                let day = Self.dayFormatter.date(from: name)
            else { continue }
            let missing = cached.segments().filter { !$0.hasTurns }
            if !missing.isEmpty { pending.append((day, missing)) }
        }
        return pending
    }

    /// Every saved segment, oldest first, read straight from disk. For readers
    /// outside the app's actors, like the `hobola` command.
    nonisolated static func allSegments() -> [TranscriptSegment] {
        TranscriptCache.loadAll(rootURL: rootURL, cacheDir: cacheURL)
    }

    /// Every day that has a transcript, oldest first.
    func days() -> [Date] {
        TranscriptCache.dayDirectoryNames(at: Self.rootURL.path).compactMap { Self.dayFormatter.date(from: $0) }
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
        TranscriptCache.remove(dayName: Self.dayFormatter.string(from: day), cacheDir: Self.cacheURL)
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
        TranscriptCache.remove(dayName: Self.dayFormatter.string(from: day), cacheDir: Self.cacheURL)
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
        TranscriptCache.remove(dayName: Self.dayFormatter.string(from: day), cacheDir: Self.cacheURL)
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
            TranscriptCache.remove(dayName: day, cacheDir: Self.cacheURL)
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
