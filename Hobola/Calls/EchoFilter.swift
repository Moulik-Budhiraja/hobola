import Foundation

/// Spots microphone lines that are only the other side of the call coming
/// out of the speakers. The call's own audio is captured separately, so
/// keeping those lines would put everything the others say in twice, once
/// as the owner.
///
/// It compares words rather than audio. Echo reaches the microphone within
/// milliseconds of the call playing it, so a microphone line is an echo when
/// most of its words were also said on the call's audio at the same moment.
/// Someone repeating the owner's words back a few seconds later, or a call
/// app replaying a sound check, doesn't line up and is kept. Pure, so it can
/// be tested without audio.
enum EchoFilter {
    struct Word: Equatable {
        let text: String
        /// When the word was said: the middle of it.
        let time: Date
    }

    struct Heard: Equatable {
        let start: Date
        let end: Date
        let words: [Word]

        init(start: Date, end: Date, words: [Word]) {
            self.start = start
            self.end = end
            self.words = words
        }

        /// Without word timings, words are spread evenly across the line.
        init(start: Date, end: Date, text: String) {
            let texts = EchoFilter.words(text)
            let step = end.timeIntervalSince(start) / Double(max(texts.count, 1))
            self.init(
                start: start, end: end,
                words: texts.enumerated().map { Word(text: $1, time: start.addingTimeInterval(step * (Double($0) + 0.5))) })
        }

        /// A transcribed utterance, with its words' own timings when it has them.
        init(start: Date, end: Date, text: String, timed: [TimedWord]) {
            let words = timed.flatMap { word in
                EchoFilter.words(word.text).map { Word(text: $0, time: start.addingTimeInterval((word.start + word.end) / 2)) }
            }
            if words.isEmpty {
                self.init(start: start, end: end, text: text)
            } else {
                self.init(start: start, end: end, words: words)
            }
        }
    }

    /// How far apart the same word can be in the two tracks and still be
    /// echo. The tracks' clocks and word timings each drift a little.
    static let tolerance: TimeInterval = 0.75
    /// Share of the microphone line's words that must be echoed.
    static let threshold = 0.6
    /// How long after a microphone line its echo can still be transcribed.
    static let slack: TimeInterval = 2

    static func isEcho(_ mic: Heard, remote: [Heard]) -> Bool {
        guard !mic.words.isEmpty else { return false }
        let said = remote
            .filter { $0.start < mic.end.addingTimeInterval(tolerance) && $0.end > mic.start.addingTimeInterval(-tolerance) }
            .flatMap(\.words)
        guard !said.isEmpty else { return false }
        let echoed = mic.words.filter { word in
            said.contains { $0.text == word.text && abs($0.time.timeIntervalSince(word.time)) <= tolerance }
        }.count
        // One or two words, like "yeah", only count when all of them match.
        if mic.words.count < 3 { return echoed == mic.words.count }
        return Double(echoed) / Double(mic.words.count) >= threshold
    }

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
}
