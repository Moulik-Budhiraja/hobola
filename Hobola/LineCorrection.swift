import Foundation

extension TranscriptSegment {
    /// What one line says: a speaker's turn, or the whole utterance when it
    /// has no turns.
    func lineText(_ turnIndex: Int) -> String? {
        guard let turns, !turns.isEmpty else { return turnIndex == 0 ? text : nil }
        return turns.indices.contains(turnIndex) ? turns[turnIndex].text : nil
    }

    /// This utterance with one line's words corrected by hand. Nil when
    /// there's no such line, or nothing to change.
    ///
    /// The correction goes into the timed words as well as the text. Speaker
    /// passes build each line from the words again, and would bring the
    /// misheard ones back. The new words share the time the old ones took.
    /// What the transcriber wrote is kept in `heardAs`, and the line counts
    /// as checked, so the language pass leaves it alone.
    func correcting(turn turnIndex: Int, to newText: String) -> TranscriptSegment? {
        let tokens = newText.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty, let old = lineText(turnIndex) else { return nil }
        let corrected = tokens.joined(separator: " ")
        guard corrected != old else { return nil }

        var newTurns = turns
        var newWords = words
        let duration = max(end.timeIntervalSince(start), 0)
        if let turns, !turns.isEmpty {
            let turn = turns[turnIndex]
            newTurns?[turnIndex] = SpeakerTurn(
                speakerId: turn.speakerId, start: turn.start, end: turn.end, text: corrected, isManual: turn.isManual)
            if let words {
                // The words this turn was made from: each belongs to the turn
                // talking at its midpoint, or the nearest one.
                let mine = words.indices.filter { Self.turn(of: words[$0], in: turns) == turnIndex }
                let from = mine.first.map { words[$0].start } ?? turn.start
                let to = mine.last.map { words[$0].end } ?? turn.end
                let position = mine.first ?? words.firstIndex { $0.start >= turn.start } ?? words.count
                var kept = words
                for index in mine.reversed() { kept.remove(at: index) }
                kept.insert(contentsOf: Self.spread(tokens, from: from, to: to), at: min(position, kept.count))
                newWords = kept
            }
        } else if let words {
            newWords = Self.spread(tokens, from: words.first?.start ?? 0, to: words.last?.end ?? duration)
        }

        return TranscriptSegment(
            id: id, start: start, end: end,
            text: newTurns.flatMap { $0.isEmpty ? nil : $0.map(\.text).joined(separator: " ") } ?? corrected,
            confidence: confidence, audioFile: audioFile, turns: newTurns, recordingId: recordingId, words: newWords,
            language: language ?? "en", heardAs: heardAs ?? text, callId: callId, track: track, reviewed: reviewed)
    }

    /// The turn a word belongs to, as `LanguagePass.turns` decides it.
    private static func turn(of word: TimedWord, in turns: [SpeakerTurn]) -> Int {
        let time = (word.start + word.end) / 2
        return turns.firstIndex { $0.start <= time && time <= $0.end }
            ?? turns.indices.min { a, b in
                min(abs(turns[a].start - time), abs(turns[a].end - time))
                    < min(abs(turns[b].start - time), abs(turns[b].end - time))
            } ?? 0
    }

    /// Words given equal shares of a stretch of time.
    private static func spread(_ tokens: [String], from: TimeInterval, to: TimeInterval) -> [TimedWord] {
        let step = max(to - from, 0) / Double(tokens.count)
        return tokens.enumerated().map { index, token in
            TimedWord(text: token, start: from + step * Double(index), end: from + step * Double(index + 1))
        }
    }
}
