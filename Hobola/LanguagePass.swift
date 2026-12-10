import AVFoundation
import Foundation
import NaturalLanguage
import Speech

/// Transcribes again the lines that were spoken in Hindi or Chinese.
///
/// Parakeet only knows English, so Hindi and Chinese come out as text that
/// looks like a random European language. Lines that look like that are
/// transcribed again with macOS's own on-device transcribers for English,
/// Hindi and Mandarin, and the one that is clearly surest of itself wins.
/// Hindi is written in Latin letters, as the Hindi transcriber gives it, with
/// English words left as English, so a sentence that switches language midway
/// stays readable. Chinese is written as pinyin.
///
/// The rule was tuned on real recordings: of 45 garbled lines it rewrote 11,
/// all of them right, and left the rest alone. It is cautious on purpose. A
/// line it isn't sure of stays as it was.
///
/// Parakeet often writes Hindi as English words it is sure of, which no
/// check of the text catches, so lines near one found to be Hindi or Chinese
/// are checked too (see `due`). On three weeks of recordings that checked 243
/// more lines and rewrote 45 of them, after `readsAsChinese` turned away four
/// where the Mandarin transcriber had written worse English.
///
/// Needs macOS 26, whose transcribers these are. The Hindi and Mandarin models
/// are downloaded by the system the first time a line needs them.
actor LanguagePass {
    struct Rewrite: Sendable {
        /// "hi" or "zh".
        let language: String
        let text: String
        let words: [TimedWord]
    }

    enum Outcome: Sendable {
        case rewrite(Rewrite)
        /// Checked, and best left as it is.
        case keep
        /// Couldn't check now, such as while the models can't be downloaded.
        case unavailable
    }

    /// Hindi must be this sure, and Mandarin this sure.
    private static let minHindi = 0.6
    private static let minMandarin = 0.7
    /// The winner must beat English by this much, and the other language by this much.
    private static let marginOverEnglish = 0.15
    private static let marginOverOther = 0.1

    private var isInstalled = false
    private var lastInstallFailure: Date?

    /// Whether a line looks like it wasn't English: letters outside the
    /// Latin alphabet, text that reads as another language, or an unsure
    /// transcription that doesn't read as English.
    static func isSuspect(_ segment: TranscriptSegment, recognizer: NLLanguageRecognizer = NLLanguageRecognizer()) -> Bool {
        let words = segment.text.split(separator: " ").count
        guard words >= 3 else { return false }
        if segment.text.unicodeScalars.contains(where: { $0.value > 0x24F && $0.properties.isAlphabetic }) { return true }
        recognizer.reset()
        recognizer.processString(segment.text)
        let english = recognizer.languageHypotheses(withMaximum: 3)[.english] ?? 0
        if recognizer.dominantLanguage != .english && english < 0.3 && words >= 4 { return true }
        return segment.confidence < 0.6 && english < 0.8
    }

    /// Lines this close to one that turned out to be Hindi or Chinese are
    /// checked too, however English they read and however short they are.
    /// Parakeet often turns Hindi into ordinary English words it is sure of,
    /// and those lines never look suspect, but someone who switched language
    /// once is likely to switch again nearby.
    static let neighbourhood: TimeInterval = 10 * 60

    /// The lines to check, oldest first: lines not checked yet that ended
    /// before `settled` and either look like they weren't English or are
    /// near a line that wasn't. Each line found to be Hindi or Chinese
    /// brings the lines around it in, so the checks follow a conversation
    /// for as long as it keeps switching.
    nonisolated static func due(_ segments: [TranscriptSegment], suspects: [UUID: Bool], settled: Date)
        -> [TranscriptSegment]
    {
        let ids = Set(suspects.compactMap { $0.value ? $0.key : nil })
        return due(segments, suspectIds: ids, settled: settled)
    }

    nonisolated static func due(_ segments: [TranscriptSegment], suspectIds: Set<UUID>, settled: Date)
        -> [TranscriptSegment]
    {
        let found = segments.filter { $0.language == "hi" || $0.language == "zh" }.map(\.start).sorted()
        func isNear(_ segment: TranscriptSegment) -> Bool {
            guard !found.isEmpty else { return false }
            // The first line found at or after this one starts, and the one before it.
            var low = 0
            var high = found.count
            while low < high {
                let mid = (low + high) / 2
                if found[mid] < segment.start { low = mid + 1 } else { high = mid }
            }
            let after = low < found.count ? found[low].timeIntervalSince(segment.start) : .infinity
            let before = low > 0 ? segment.start.timeIntervalSince(found[low - 1]) : .infinity
            return min(after, before) <= neighbourhood
        }
        return segments.filter { segment in
            segment.language == nil && segment.end < settled && (suspectIds.contains(segment.id) || isNear(segment))
        }
    }

    /// `isSuspect` for many lines with one detector, whose model is slow to load.
    nonisolated static func suspects(_ segments: [TranscriptSegment]) -> [UUID: Bool] {
        let recognizer = NLLanguageRecognizer()
        var out: [UUID: Bool] = [:]
        for segment in segments { out[segment.id] = isSuspect(segment, recognizer: recognizer) }
        return out
    }

    /// Only returns IDs of lines that look suspect, avoiding retaining a 34k-entry
    /// dictionary of `false` verdicts in memory.
    nonisolated static func suspectIds(_ segments: [TranscriptSegment]) -> Set<UUID> {
        let recognizer = NLLanguageRecognizer()
        var out: Set<UUID> = []
        for segment in segments where isSuspect(segment, recognizer: recognizer) {
            out.insert(segment.id)
        }
        return out
    }

    func check(_ url: URL) async -> Outcome {
        // Its audio is gone, so there's nothing to transcribe again, ever.
        guard FileManager.default.fileExists(atPath: url.path) else { return .keep }
        guard #available(macOS 26.0, *) else { return .unavailable }
        guard await install() else { return .unavailable }
        guard let english = await transcribe(url, "en_US"),
            let hindi = await transcribe(url, "hi_IN"),
            let mandarin = await transcribe(url, "zh_CN")
        else { return .unavailable }

        if hindi.confidence >= Self.minHindi, hindi.confidence - english.confidence >= Self.marginOverEnglish,
            hindi.confidence - mandarin.confidence >= Self.marginOverOther, Self.readsAsHindi(hindi.pieces)
        {
            let words = hindi.pieces.map { TimedWord(text: $0.text, start: $0.start, end: $0.end) }
            return .rewrite(Rewrite(language: "hi", text: words.map(\.text).joined(separator: " "), words: words))
        }
        if mandarin.confidence >= Self.minMandarin, mandarin.confidence - english.confidence >= Self.marginOverEnglish,
            mandarin.confidence - hindi.confidence >= Self.marginOverOther, Self.readsAsChinese(mandarin.pieces)
        {
            let words = Self.pinyin(mandarin.pieces)
            // One stray syllable isn't worth trusting over what was there.
            if words.count >= 2 {
                return .rewrite(Rewrite(language: "zh", text: words.map(\.text).joined(separator: " "), words: words))
            }
        }
        return .keep
    }

    // MARK: Transcribing

    /// One word or character as a transcriber gave it, with its time in the audio.
    struct Piece: Sendable {
        let text: String
        let start: TimeInterval
        let end: TimeInterval
    }

    private struct Heard {
        let pieces: [Piece]
        /// The mean of the transcriber's confidence in each piece.
        let confidence: Double
    }

    /// Downloads the transcribers' models if the system doesn't have them yet.
    /// After a failure it waits an hour before trying again.
    @available(macOS 26.0, *)
    private func install() async -> Bool {
        if isInstalled { return true }
        if let lastInstallFailure, Date().timeIntervalSince(lastInstallFailure) < 3600 { return false }
        do {
            let modules = ["en_US", "hi_IN", "zh_CN"].map { Self.transcriber($0) }
            if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
                try await request.downloadAndInstall()
            }
            isInstalled = true
            return true
        } catch {
            print("Couldn't get the Hindi and Chinese transcribers: \(error)")
            lastInstallFailure = Date()
            return false
        }
    }

    @available(macOS 26.0, *)
    private static func transcriber(_ locale: String) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: Locale(identifier: locale), transcriptionOptions: [], reportingOptions: [],
            attributeOptions: [.transcriptionConfidence, .audioTimeRange])
    }

    @available(macOS 26.0, *)
    private func transcribe(_ url: URL, _ locale: String) async -> Heard? {
        do {
            let transcriber = Self.transcriber(locale)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            let file = try AVAudioFile(forReading: url)
            async let collected: Heard = {
                var pieces: [Piece] = []
                var total = 0.0
                var count = 0.0
                for try await result in transcriber.results {
                    for run in result.text.runs {
                        if let confidence = run.transcriptionConfidence {
                            total += confidence
                            count += 1
                        }
                        let text = String(result.text[run.range].characters).trimmingCharacters(in: .whitespaces)
                        guard !text.isEmpty else { continue }
                        let range = run.audioTimeRange
                        let start = range?.start.seconds ?? pieces.last?.end ?? 0
                        pieces.append(Piece(text: text, start: start, end: range?.end.seconds ?? start))
                    }
                }
                return Heard(pieces: pieces, confidence: count > 0 ? total / count : 0)
            }()
            if let last = try await analyzer.analyzeSequence(from: file) {
                try await analyzer.finalizeAndFinish(through: last)
            } else {
                await analyzer.cancelAndFinishNow()
            }
            return try await collected
        } catch {
            return nil
        }
    }

    // MARK: Hindi

    /// Common Hindi words as the transcriber writes them, without any that are
    /// also English words.
    private static let hindiWords: Set<String> = [
        "hai", "hain", "nahin", "nahi", "kya", "kyun", "kyon", "kyunki", "tu", "tum", "aap", "mera", "meri", "mere",
        "tera", "teri", "tere", "tumhara", "kar", "karo", "karna", "karun", "karenge", "karta", "karti",
        "kiya", "rahe", "raha", "rahi", "tha", "thi", "hoga", "hogi", "agar", "lekin", "aur", "bhi", "toh", "ki",
        "ka", "ke", "ko", "se", "mein", "yeh", "ye", "woh", "wo", "kuch", "kaise", "kaisa", "kahan", "kab", "kaun",
        "acha", "accha", "achha", "theek", "thik", "bahut", "abhi", "kal", "aaj", "baat", "bolo", "bol", "dekho",
        "dekh", "chalo", "chal", "haan", "bhai", "yaar", "matlab", "phir", "wala", "wali", "lagta", "hota",
        "hoti", "khana", "khaega", "pani", "ghar", "mujhe", "tujhe", "usko", "isko", "apna", "apni", "sab", "kuchh",
        "parson", "meko", "tereko", "kitna", "kitne", "idhar", "udhar", "jaldi", "pata", "gaya", "gayi",
    ]

    /// The Hindi transcriber writes English it hears as English. This checks
    /// that what it wrote has Hindi in it: two Hindi words, or one in a line
    /// of four words or fewer.
    static func readsAsHindi(_ pieces: [Piece]) -> Bool {
        let words = pieces.map { $0.text.lowercased().trimmingCharacters(in: .punctuationCharacters) }
        let hits = words.filter(hindiWords.contains).count
        return hits >= 2 || (hits == 1 && words.count <= 4)
    }

    // MARK: Pinyin

    /// The Mandarin transcriber writes English it hears as English, and can
    /// be surer of its English than the English transcriber is. This checks
    /// that what it wrote is mostly Chinese: at least as many characters as
    /// English words.
    static func readsAsChinese(_ pieces: [Piece]) -> Bool {
        var characters = 0
        var words = 0
        // A run of other letters is a word, even where it touches Chinese with no space between.
        for piece in pieces {
            var inWord = false
            for scalar in piece.text.unicodeScalars {
                if scalar.properties.isIdeographic {
                    characters += 1
                    inWord = false
                } else if scalar.properties.isAlphabetic {
                    if !inWord { words += 1 }
                    inWord = true
                } else {
                    inWord = false
                }
            }
        }
        return characters > 0 && characters >= words
    }

    private static let punctuation: [Character: String] = [
        "，": ",", "。": ".", "？": "?", "！": "!", "、": ",", "；": ";", "：": ":", ",": ",", ".": ".", "?": "?", "!": "!",
    ]

    /// Pinyin words from the characters the Mandarin transcriber gave. The
    /// characters are grouped into words first, so "现在" is "xiànzài" and
    /// not "xiàn zài". Punctuation goes on the end of the word before it.
    static func pinyin(_ pieces: [Piece]) -> [TimedWord] {
        // Every character with the piece it came from, for its time.
        var characters: [(character: Character, piece: Int)] = []
        for (index, piece) in pieces.enumerated() {
            if !characters.isEmpty, !isHan(piece.text), !isHan(String(characters[characters.count - 1].character)) {
                characters.append((" ", index))
            }
            for character in piece.text { characters.append((character, index)) }
        }
        let full = String(characters.map(\.character))
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = full
        tokenizer.setLanguage(.simplifiedChinese)

        var words: [TimedWord] = []
        var cursor = 0
        func attachPunctuation(upTo end: Int) {
            for index in cursor..<end {
                guard let mark = punctuation[characters[index].character], !words.isEmpty else { continue }
                let last = words.removeLast()
                if !last.text.hasSuffix(mark) { words.append(TimedWord(text: last.text + mark, start: last.start, end: last.end)) } else { words.append(last) }
            }
        }
        tokenizer.enumerateTokens(in: full.startIndex..<full.endIndex) { range, _ in
            let lower = full.distance(from: full.startIndex, to: range.lowerBound)
            let upper = full.distance(from: full.startIndex, to: range.upperBound)
            guard lower < upper, upper <= characters.count else { return true }
            attachPunctuation(upTo: lower)
            let token = String(full[range])
            let text =
                isHan(token)
                ? (token.applyingTransform(.mandarinToLatin, reverse: false) ?? token).replacingOccurrences(of: " ", with: "")
                : token
            let first = pieces[characters[lower].piece]
            let last = pieces[characters[upper - 1].piece]
            words.append(TimedWord(text: text, start: first.start, end: max(last.end, first.start)))
            cursor = upper
            return true
        }
        attachPunctuation(upTo: characters.count)
        return words
    }

    private static func isHan(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isIdeographic }
    }

    // MARK: Speakers

    /// The line's speaker turns with the new words: each word goes to the turn
    /// talking at its midpoint, or the nearest one. Who said what stays as it
    /// was decided; only the words change.
    static func turns(_ old: [SpeakerTurn]?, words: [TimedWord]) -> [SpeakerTurn]? {
        guard let old, !old.isEmpty else { return old }
        var texts = [[String]](repeating: [], count: old.count)
        for word in words {
            let time = (word.start + word.end) / 2
            let index =
                old.firstIndex { $0.start <= time && time <= $0.end }
                ?? old.indices.min { a, b in
                    min(abs(old[a].start - time), abs(old[a].end - time)) < min(abs(old[b].start - time), abs(old[b].end - time))
                } ?? 0
            texts[index].append(word.text)
        }
        return zip(old, texts).compactMap { turn, text in
            text.isEmpty
                ? nil
                : SpeakerTurn(
                    speakerId: turn.speakerId, start: turn.start, end: turn.end, text: text.joined(separator: " "),
                    isManual: turn.isManual)
        }
    }
}
