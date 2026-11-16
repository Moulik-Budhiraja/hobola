import Foundation

/// Fixes what the transcriber misheard, with a model reading the lines in
/// context: Hindi and Chinese that Parakeet wrote as English-looking words,
/// and names it got wrong.
///
/// Every line is read once, in passages of about 2,000 words with the talk
/// before and after them for context. The model only answers with the lines
/// it changed, and a change is kept only when it swaps words for others: one
/// that drops or adds words is thrown away, as the model sometimes tidies
/// speech up instead of fixing what was misheard. On two real passages (a
/// Chinese lesson and an English conversation) GPT-6.1 Terra fixed 81 lines,
/// nearly all of them right, at about 33k tokens a passage. GPT-6 Luna came
/// back with nothing on half its runs.
enum LineReview {
    /// The model, overridable with the `lineReviewModel` user default.
    static var model: String { UserDefaults.standard.string(forKey: "lineReviewModel") ?? "gpt-6.1-terra" }

    /// How much a passage fixes at most.
    static let wordBudget = 2000
    static let lineLimit = 300
    /// How much talk around it the model reads as well.
    static let wordsBefore = 1200
    static let wordsAfter = 1000
    /// A line waits this long, so there's talk after it to read.
    static let settle: TimeInterval = 10 * 60
    /// A passage shorter than the budget waits this long from its first line for more.
    static let waitForMore: TimeInterval = 30 * 60

    struct Chunk: Sendable {
        let before: [TranscriptSegment]
        let lines: [TranscriptSegment]
        let after: [TranscriptSegment]
        /// Full, or its first line has waited long enough for more.
        let isReady: Bool
    }

    /// One line the model may change: a speaker's turn, or a whole utterance without turns.
    struct Line: Hashable, Sendable {
        let segmentId: UUID
        let turn: Int
        let speaker: String
        let text: String
    }

    struct Edit: Hashable, Sendable {
        let segmentId: UUID
        let turn: Int
        /// The line as the model read it. The edit is made only while it still says this.
        let old: String
        let new: String
    }

    /// A line with the edits made that still fit it, marked read, and whether any were made.
    static func applying(_ edits: [Edit], to segment: TranscriptSegment) -> (segment: TranscriptSegment, edited: Bool) {
        var updated = segment
        var edited = false
        for edit in edits.sorted(by: { $0.turn < $1.turn }) where edit.segmentId == segment.id {
            // A line changed since the model read it, such as by hand, stays as it is.
            guard updated.lineText(edit.turn) == edit.old, let corrected = updated.correcting(turn: edit.turn, to: edit.new)
            else { continue }
            updated = corrected
            edited = true
        }
        updated.reviewed = true
        return (updated, edited)
    }

    // MARK: Picking lines

    /// The passages to fix, oldest first, from lines in time order. A line is
    /// fixed once it has settled, while `pending` holds lines another pass
    /// is still going to rewrite. A passage stops at a line that can't be
    /// fixed yet, or at the budget.
    static func chunks(_ segments: [TranscriptSegment], pending: Set<UUID>, now: Date) -> [Chunk] {
        func isDue(_ segment: TranscriptSegment) -> Bool {
            segment.reviewed != true && now.timeIntervalSince(segment.end) >= settle && !pending.contains(segment.id)
        }
        var out: [Chunk] = []
        var index = 0
        while index < segments.count {
            guard isDue(segments[index]) else {
                index += 1
                continue
            }
            let first = index
            var words = 0
            var lines = 0
            var isFull = false
            while index < segments.count, isDue(segments[index]) {
                let segment = segments[index]
                let count = wordCount(segment.text)
                let turns = max(segment.turns?.count ?? 1, 1)
                if index > first, words + count > wordBudget || lines + turns > lineLimit {
                    isFull = true
                    break
                }
                words += count
                lines += turns
                index += 1
            }
            let picked = Array(segments[first..<index])
            out.append(
                Chunk(
                    before: context(segments[..<first].reversed(), words: wordsBefore).reversed(),
                    lines: picked,
                    after: context(segments[index...], words: wordsAfter),
                    isReady: isFull || now.timeIntervalSince(picked[0].end) >= waitForMore))
        }
        return out
    }

    private static func context<S: Sequence>(_ segments: S, words limit: Int) -> [TranscriptSegment]
    where S.Element == TranscriptSegment {
        var out: [TranscriptSegment] = []
        var words = 0
        for segment in segments {
            guard words < limit else { break }
            out.append(segment)
            words += wordCount(segment.text)
        }
        return out
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: \.isWhitespace).count
    }

    // MARK: The passage

    /// The passage the model reads, and the lines it may change by label.
    static func passage(_ chunk: Chunk, speakers: SpeakerDirectory) -> (text: String, lines: [String: Line]) {
        var rows: [TranscriptText.Row] = []
        var lines: [String: Line] = [:]
        let sections: [(String, [TranscriptSegment], Bool)] = [
            ("PRE", chunk.before, false), ("REWRITE", chunk.lines, true), ("POST", chunk.after, false),
        ]
        for (name, segments, editable) in sections {
            var header: String? = "=== \(name) ==="
            for segment in segments {
                let turns: [(speakerId: UUID?, start: TimeInterval, text: String)] =
                    segment.turns.flatMap { $0.isEmpty ? nil : $0.map { ($0.speakerId, $0.start, $0.text) } }
                    ?? [(nil, 0, segment.text)]
                for (turnIndex, turn) in turns.enumerated() {
                    let label = String(format: "L%04d", rows.count + 1)
                    let speaker = speakers.speaker(for: turn.speakerId)
                    let name = speaker.isMe ? "\(speaker.name) (me)" : speaker.name
                    let start = segment.start.addingTimeInterval(turn.start)
                    var row = TranscriptText.Row(label: label, start: start, end: start, text: "\(name): \(turn.text)")
                    row.header = header
                    header = nil
                    rows.append(row)
                    if editable {
                        lines[label] = Line(segmentId: segment.id, turn: turnIndex, speaker: name, text: turn.text)
                    }
                }
            }
        }
        return (TranscriptText.render(rows), lines)
    }

    static func prompt(passage: String, vocabulary: [VocabularyTerm]) -> String {
        let base =
            Bundle.main.url(forResource: "line-review", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        let words = vocabulary.isEmpty ? "(none yet)" : Vocabulary.listing(vocabulary)
        return base + "\n# Vocabulary\n\n" + words + "\n\n# Passage\n" + passage
    }

    static let schema = """
        {"type":"object","additionalProperties":false,"required":["changes"],"properties":{"changes":{"type":"array","items":{"type":"object","additionalProperties":false,"required":["id","text","why"],"properties":{"id":{"type":"string"},"text":{"type":"string"},"why":{"type":"string"}}}}}}
        """

    // MARK: The answer

    struct Answer: Decodable {
        struct Change: Decodable {
            let id: String
            let text: String
            let why: String
        }
        let changes: [Change]
    }

    /// The edits worth making from the model's answer, and why each other change was turned away.
    static func edits(from report: String, lines: [String: Line]) -> (edits: [Edit], rejected: [String])? {
        guard let answer = try? JSONDecoder().decode(Answer.self, from: Data(report.utf8)) else { return nil }
        var edits: [Edit] = []
        var rejected: [String] = []
        var seen: Set<String> = []
        for change in answer.changes {
            guard let line = lines[change.id] else {
                rejected.append("\(change.id): not a line it could change")
                continue
            }
            guard seen.insert(change.id).inserted else { continue }
            let text = stripPrefix(change.text, speaker: line.speaker)
            if let reason = problem(old: line.text, new: text) {
                rejected.append("\(change.id): \(reason): \"\(line.text)\" → \"\(text)\"")
                continue
            }
            edits.append(Edit(segmentId: line.segmentId, turn: line.turn, old: line.text, new: text))
        }
        return (edits, rejected)
    }

    /// The model sometimes copies a line's label, time or speaker into its text.
    static func stripPrefix(_ text: String, speaker: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: #"^(L\d{4}\s+)?(\d{2}:\d{2}:\d{2}\s+)?"#, options: .regularExpression) {
            text.removeSubrange(range)
        }
        if text.hasPrefix(speaker + ":") { text = String(text.dropFirst(speaker.count + 1)) }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why a change isn't kept, or nil when it is. A change must swap words
    /// for about as many others: one that adds or drops words, or changes
    /// nothing but punctuation and capitals, is thrown away.
    static func problem(old: String, new: String) -> String? {
        let a = keys(old)
        let b = keys(new)
        if b.isEmpty { return "empty" }
        if a == b { return "no words changed" }
        var removed: Set<Int> = []
        var inserted: Set<Int> = []
        for change in b.difference(from: a) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): inserted.insert(offset)
            }
        }
        var i = 0
        var j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, !removed.contains(i), !inserted.contains(j) {
                i += 1
                j += 1
                continue
            }
            var dropped = 0
            var added = 0
            while i < a.count, removed.contains(i) {
                i += 1
                dropped += 1
            }
            while j < b.count, inserted.contains(j) {
                j += 1
                added += 1
            }
            // A misheard stretch is a few words written as about as many
            // others. Words that went or came from nothing, or far more of
            // one than the other, weren't misheard.
            if dropped == 0 || added > dropped * 2 + 1 { return "adds words" }
            if added == 0 || dropped > added * 2 + 1 { return "drops words" }
        }
        return nil
    }

    /// Words as compared: lowercase, without punctuation around them. Tone marks count.
    private static func keys(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace)
            .map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters.union(.symbols)) }
            .filter { !$0.isEmpty }
    }
}

/// Runs the model on one passage at a time.
actor LineReviewer {
    enum Outcome: Sendable {
        /// Every line in the passage was read. These are the changes worth making.
        case reviewed([LineReview.Edit])
        case failed(String)
    }

    static let runsURL = TranscriptStore.dataURL.appendingPathComponent("Runs/review", isDirectory: true)
    /// The IDs of every line a run's passage has, so Forget finds the runs that read them.
    static let linesFile = "lines.txt"
    private static let keptRuns = 300
    private static let timeout: TimeInterval = 15 * 60

    private let codex = CodexRunner()
    /// Goes up with every Forget, so a run that read lines since forgotten
    /// deletes its folder and makes no edits.
    private var forgets = 0

    func forgot() {
        forgets += 1
    }

    func review(_ chunk: LineReview.Chunk, speakers: SpeakerDirectory) async -> Outcome {
        let forgetsBefore = forgets
        let (outcome, folder) = await run(chunk, speakers: speakers)
        guard forgets == forgetsBefore else {
            if let folder { try? FileManager.default.removeItem(at: folder) }
            return .failed("Forget ran while the passage was being read.")
        }
        return outcome
    }

    private func run(_ chunk: LineReview.Chunk, speakers: SpeakerDirectory) async -> (Outcome, URL?) {
        let (passage, lines) = LineReview.passage(chunk, speakers: speakers)
        guard !lines.isEmpty else { return (.reviewed([]), nil) }
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let folder = Self.runsURL.appendingPathComponent("\(stamp)-\(UUID().uuidString.prefix(6))", isDirectory: true)
        let schema = folder.appendingPathComponent("schema.json")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try LineReview.schema.write(to: schema, atomically: true, encoding: .utf8)
            try passage.write(to: folder.appendingPathComponent("passage.txt"), atomically: true, encoding: .utf8)
            let ids = (chunk.before + chunk.lines + chunk.after).map(\.id.uuidString).joined(separator: "\n")
            try ids.write(to: folder.appendingPathComponent(Self.linesFile), atomically: true, encoding: .utf8)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            return (.failed("Couldn't make the run folder: \(error)"), nil)
        }
        defer { pruneOldRuns() }

        let prompt = LineReview.prompt(passage: passage, vocabulary: Vocabulary.load())
        let result = await codex.run(
            prompt: prompt, in: folder, timeout: Self.timeout, model: LineReview.model, outputSchema: schema)
        guard let (edits, rejected) = LineReview.edits(from: result.report, lines: lines) else {
            let log = (try? String(contentsOf: folder.appendingPathComponent("codex.log"), encoding: .utf8)) ?? ""
            return (.failed("\(result.summary) No answer. \(log.suffix(400))"), folder)
        }
        let summary =
            edits.map { "kept: \"\($0.old)\" → \"\($0.new)\"" } + rejected.map { "turned away: \($0)" }
        try? summary.joined(separator: "\n").write(
            to: folder.appendingPathComponent("result.txt"), atomically: true, encoding: .utf8)
        return (.reviewed(edits), folder)
    }

    private func pruneOldRuns() {
        let fm = FileManager.default
        guard let runs = try? fm.contentsOfDirectory(at: Self.runsURL, includingPropertiesForKeys: nil) else { return }
        // Named by when they started, so they sort by name.
        for old in runs.sorted { $0.lastPathComponent < $1.lastPathComponent }.dropLast(Self.keptRuns) {
            try? fm.removeItem(at: old)
        }
    }
}
