import Foundation

/// Splits the transcript into topics with a Codex agent, well after the fact.
///
/// Once an hour of transcript has built up past the last assigned line, a run
/// takes the first 30 minutes as its decide region and the 30 minutes after it
/// as look-ahead, so every decision can see what followed. The agent works in a
/// folder of its own and changes topics only through `./topics`. The app checks
/// the result before saving it. When there is a backlog, runs repeat until it
/// is cleared.
///
/// A cut the owner makes by hand runs it at once instead: every line said in
/// person before the cut is sorted, nothing after it is read, and the topic
/// open at the cut ends there.
actor Segmenter {
    static let decideWindow: TimeInterval = 30 * 60
    static let lookaheadWindow: TimeInterval = 30 * 60
    /// Earlier transcript shown for reading.
    static let contextWindow: TimeInterval = 45 * 60
    /// A failed run waits this long before the same window is tried again.
    static let retryDelay: TimeInterval = 30 * 60
    static let runTimeout: TimeInterval = 20 * 60
    static let keptRuns = 100

    static let runsURL = TranscriptStore.dataURL.appendingPathComponent("Runs/segmenter", isDirectory: true)

    enum Outcome: CustomStringConvertible {
        case notDue
        case saved(folder: URL, decided: Int)
        case failed(folder: URL?, reason: String)

        var description: String {
            switch self {
            case .notDue: "Nothing to segment yet."
            case .saved(let folder, let decided): "Saved \(decided) lines. Run folder: \(folder.path)"
            case .failed(let folder, let reason): "Failed: \(reason)\(folder.map { " Run folder: \($0.path)" } ?? "")"
            }
        }
    }

    private let transcripts = TranscriptStore()
    let topics = TopicStore()
    private let codex = CodexRunner()
    private var isRunning = false
    /// Asked for while a batch was going, which goes round again for it.
    private var isAskedAgain = false
    private var lastFailure: Date?
    /// Remembered from the last scan so idle 5-minute ticks skip scanning
    /// every day when no transcript or topic file has changed.
    private var lastIdleScan: IdleScan?
    private var lastCallsStamp: FileStamp?
    private var lastCallsTopicsRevision: Int?
    private var hasUndoneCalls = true

    private struct IdleScan {
        let dayStamps: [DayStamp]
        let topicsRevision: Int
        let firstUnsorted: Date?
        let openTopicLastLineAt: Date?
        let nextCut: Date?
    }

    private struct DayStamp: Equatable {
        let name: String
        let stamp: FileStamp?
    }

    /// Runs a cut's batch now even if the last run failed a moment ago.
    func retryNow() {
        lastFailure = nil
    }

    /// Runs until nothing more is due, a run fails, or `limit` runs have
    /// happened. Asked while a batch is going, the batch goes round again
    /// once it's done, so a cut made meanwhile isn't left for the next check.
    func runUntilCaughtUp(now: @Sendable () -> Date = Date.init, limit: Int = 50) async -> [Outcome] {
        guard !isRunning else {
            isAskedAgain = true
            return []
        }
        isRunning = true
        defer {
            isRunning = false
            Task { await self.topics.unload() }
        }
        var outcomes: [Outcome] = []
        repeat {
            isAskedAgain = false
            outcomes += await runBatch(now: now, limit: limit)
        } while isAskedAgain
        return outcomes
    }

    private func runBatch(now: @Sendable () -> Date, limit: Int) async -> [Outcome] {
        // Calls don't need the agent, so they get their topics even while
        // segmenting is waiting to retry.
        do {
            try await addFinishedCalls(now: now())
        } catch {
            print("Couldn't add call topics: \(error)")
        }

        if let lastFailure, now().timeIntervalSince(lastFailure) < Self.retryDelay { return [] }

        var outcomes: [Outcome] = []
        for _ in 0..<limit {
            let outcome = await runOnce(now: now())
            outcomes.append(outcome)
            switch outcome {
            case .saved: continue
            case .failed: lastFailure = now()
            case .notDue: break
            }
            break
        }
        return outcomes
    }

    private func runOnce(now: Date) async -> Outcome {
        do {
            let dayStamps = currentDayStamps()
            let topicsRevision = await topics.revision
            if let idle = lastIdleScan, idle.dayStamps == dayStamps, idle.topicsRevision == topicsRevision {
                let isOpenStale = idle.openTopicLastLineAt.map { now.timeIntervalSince($0) > TopicRules.maxGap } ?? false
                let hasFinishableCut = idle.nextCut.map { cut in idle.firstUnsorted.map { cut <= $0 } ?? true } ?? false
                if !isOpenStale && !hasFinishableCut && !isDue(firstUnsorted: idle.firstUnsorted, cut: idle.nextCut, now: now) {
                    return .notDue
                }
            }
            try await topics.closeStaleTopic(now: now)
            if let idle = lastIdleScan, idle.dayStamps == dayStamps, idle.topicsRevision == (await topics.revision) {
                try await topics.finishCuts(firstUnsorted: idle.firstUnsorted, now: now)
                if await topics.revision == topicsRevision {
                    let cut = await topics.nextCut
                    if !isDue(firstUnsorted: idle.firstUnsorted, cut: cut, now: now) {
                        return .notDue
                    }
                }
            }

            let days = await transcripts.loadCachedDays()
            let inPerson = loadInPersonRefs(from: days)
            let unassigned = try await unassignedRefs(inPerson)
            let firstUnsorted = unassigned.first.map { Date(timeIntervalSinceReferenceDate: $0.start) }
            // Cuts with nothing before them left to sort end the note open at them.
            try await topics.finishCuts(firstUnsorted: firstUnsorted, now: now)
            let updatedRevision = await topics.revision
            let cut = await topics.nextCut
            let openLastLine = await topics.openTopic?.lastLineAt
            lastIdleScan = IdleScan(
                dayStamps: dayStamps, topicsRevision: updatedRevision, firstUnsorted: firstUnsorted,
                openTopicLastLineAt: openLastLine, nextCut: cut)

            guard isDue(firstUnsorted: firstUnsorted, cut: cut, now: now),
                let run = await makeRun(days: days, inPerson: inPerson, unassigned: unassigned, cut: cut, now: now)
            else { return .notDue }

            let folder = try prepareFolder(for: run)
            let result = await codex.run(prompt: prompt(for: run), in: folder, timeout: Self.runTimeout)

            guard let raw = try? Data(contentsOf: folder.appendingPathComponent(TopicsCLI.stateFile)),
                let state = try? TopicStore.decoder.decode(RunState.self, from: raw)
            else {
                return .failed(folder: folder, reason: "The run's state.json is missing or unreadable. \(result.summary)")
            }
            let problems = state.problems()
            guard problems.isEmpty else {
                return .failed(folder: folder, reason: "The agent left problems: \(problems.joined(separator: " ")) \(result.summary)")
            }
            var times: [UUID: Date] = [:]
            times.reserveCapacity(inPerson.count)
            for ref in inPerson where times[ref.id] == nil {
                times[ref.id] = Date(timeIntervalSinceReferenceDate: ref.start)
            }
            try await topics.apply(state, segmentTimes: times)
            lastIdleScan = nil
            pruneOldRuns()
            return .saved(folder: folder, decided: state.range(.decide)?.count ?? 0)
        } catch {
            return .failed(folder: nil, reason: "\(error)")
        }
    }

    // MARK: Building a run

    private struct SegmentRef {
        let day: Int32
        let index: Int32
        let id: UUID
        let start: Double
    }

    private func currentDayStamps() -> [DayStamp] {
        let root = TranscriptStore.rootURL.path
        return TranscriptCache.dayDirectoryNames(at: root).map { name in
            DayStamp(name: name, stamp: FileStamp.of(path: root + "/" + name + "/transcript.jsonl"))
        }
    }

    private func isDue(firstUnsorted: Date?, cut: Date?, now: Date) -> Bool {
        guard let first = firstUnsorted else { return false }
        if let cut, first < cut { return true }
        return now.timeIntervalSince(first) >= Self.decideWindow + Self.lookaheadWindow
    }

    /// Every finished call becomes its own topic, here so new topic numbers
    /// never clash with a run's.
    private func addFinishedCalls(now: Date) async throws {
        let stamp = FileStamp.of(path: CallStore.fileURL.path)
        let topicsRevision = await topics.revision
        if !hasUndoneCalls && stamp == lastCallsStamp && topicsRevision == lastCallsTopicsRevision { return }
        let calls = CallStore.load().filter { $0.endedAt != nil }
        guard !calls.isEmpty else {
            lastCallsStamp = stamp
            lastCallsTopicsRevision = topicsRevision
            hasUndoneCalls = false
            return
        }
        let pending = await topics.callsNeedingTopics(calls, now: now)
        if !pending.isEmpty {
            var callSegments: [TranscriptSegment] = []
            for day in await transcripts.loadCachedDays() {
                for i in 0..<day.segmentCount where day.hasCallId(at: i) {
                    callSegments.append(TranscriptSegment(cached: day, index: UInt32(i)))
                }
            }
            try await topics.addCalls(pending, segments: callSegments, now: now)
        }
        let done = Set(await topics.data.topics.compactMap(\.callId))
        lastCallsStamp = stamp
        lastCallsTopicsRevision = await topics.revision
        hasUndoneCalls = calls.contains { !done.contains($0.id) }
    }

    /// In-person segment headers in chronological order, read straight from
    /// each day's index table without decoding text, turns, or speakers.
    private func loadInPersonRefs(from days: [CachedDay]) -> [SegmentRef] {
        var total = 0
        var alreadySorted = true
        var lastMax = -Double.infinity
        for day in days {
            total += day.segmentCount
            if day.segmentCount > 0 {
                if !day.isSortedByStart || day.minStart < lastMax {
                    alreadySorted = false
                }
                lastMax = day.maxStart
            }
        }
        var refs: [SegmentRef] = []
        refs.reserveCapacity(total)
        for (dayIdx, day) in days.enumerated() {
            let d = Int32(dayIdx)
            for i in 0..<day.segmentCount where !day.hasCallId(at: i) {
                refs.append(SegmentRef(day: d, index: Int32(i), id: day.id(at: i), start: day.startInterval(at: i)))
            }
        }
        if !alreadySorted {
            refs.sort { $0.start < $1.start }
        }
        return refs
    }

    /// The lines not sorted yet, in time order. Utterances transcribed after
    /// their time was already segmented go with the utterance before them,
    /// and so do ones from before a cut that has been reached.
    private func unassignedRefs(_ refs: [SegmentRef]) async throws -> [SegmentRef] {
        let stored = await topics.data
        var assigned = await topics.assignedUUIDs()
        let reachedCut = stored.lastCut.flatMap { (stored.cuts ?? []).contains($0) ? nil : $0 }?.timeIntervalSinceReferenceDate
        var lastAssigned: Double?
        var previous: UUID?
        var unassigned: [SegmentRef] = []
        for ref in refs {
            let sortedThrough: Double?
            switch (lastAssigned, reachedCut) {
            case (let a?, let c?): sortedThrough = max(a, c)
            case (let a?, nil): sortedThrough = a
            case (nil, let c?): sortedThrough = c
            case (nil, nil): sortedThrough = nil
            }
            if assigned.contains(ref.id) {
                lastAssigned = ref.start
            } else if let sortedThrough, ref.start < sortedThrough {
                try await topics.assignLateArrival(ref.id, like: previous)
                assigned.insert(ref.id)
            } else {
                unassigned.append(ref)
            }
            previous = ref.id
        }
        return unassigned
    }

    /// The next run, or nil when none is due. A run is due once an hour has
    /// built up past the first unsorted line, or at once when that line is
    /// before `cut`. Then neither region reaches past the cut.
    private func makeRun(
        days: [CachedDay], inPerson: [SegmentRef], unassigned: [SegmentRef], cut: Date?, now: Date
    ) async -> RunState? {
        guard let first = unassigned.first else { return nil }
        let firstStart = Date(timeIntervalSinceReferenceDate: first.start)
        let limit = cut.flatMap { firstStart < $0 ? $0 : nil }
        guard limit != nil || now.timeIntervalSince(firstStart) >= Self.decideWindow + Self.lookaheadWindow
        else { return nil }

        var decideEnd = firstStart.addingTimeInterval(Self.decideWindow)
        var lookaheadEnd = decideEnd.addingTimeInterval(Self.lookaheadWindow)
        if let limit {
            decideEnd = min(decideEnd, limit)
            lookaheadEnd = min(lookaheadEnd, limit)
        }
        let contextStart = firstStart.addingTimeInterval(-Self.contextWindow)
        let contextStartInterval = contextStart.timeIntervalSinceReferenceDate
        let firstStartInterval = first.start
        let decideEndInterval = decideEnd.timeIntervalSinceReferenceDate
        let lookaheadEndInterval = lookaheadEnd.timeIntervalSinceReferenceDate

        let stored = await topics.data
        let open = await topics.openTopic
        let speakers = SpeakerDirectory.load()
        var lines: [RunLine] = []

        func add(_ ref: SegmentRef, _ region: RunLine.Region, _ assignment: TopicAssignment?) {
            let segment = TranscriptSegment(cached: days[Int(ref.day)], index: UInt32(ref.index))
            lines.append(
                RunLine(
                    label: "L\(lines.count + 1)", segmentId: ref.id, start: segment.start,
                    end: segment.end, region: region, text: speakers.render(segment), assignment: assignment))
        }

        for ref in inPerson where ref.start >= contextStartInterval && ref.start < firstStartInterval {
            if let assignment = stored.assignments[ref.id.uuidString] {
                add(ref, .context, assignment)
            }
        }
        for ref in unassigned where ref.start < decideEndInterval {
            add(ref, .decide, nil)
        }
        for ref in inPerson where ref.start >= decideEndInterval && ref.start < lookaheadEndInterval {
            add(ref, .lookahead, nil)
        }

        let firstShown = lines.first?.start ?? firstStart
        return RunState(
            lines: lines,
            topics: Array(stored.topics.suffix(30)),
            openTopicId: open?.id,
            editableTopicIds: open.map { [$0.id] } ?? [],
            nextTopicId: stored.nextTopicId,
            baseTopicId: stored.nextTopicId,
            openTopicHasEarlierLines: open.map { $0.firstLineAt < firstShown } ?? false,
            initialOpenTopicId: open?.id,
            initialOpenTopicHasEarlierLines: open.map { $0.firstLineAt < firstShown } ?? false,
            createdAt: now,
            cut: limit)
    }

    private func prepareFolder(for run: RunState) throws -> URL {
        let name = run.createdAt.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
            .replacingOccurrences(of: ":", with: "")
        let folder = Self.runsURL.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try TopicStore.encoder.encode(run).write(to: folder.appendingPathComponent(TopicsCLI.stateFile))
        try transcriptText(for: run).write(to: folder.appendingPathComponent("transcript.txt"), atomically: true, encoding: .utf8)

        // `./topics` runs this same binary in its command-line mode.
        let executable = Bundle.main.executablePath ?? CommandLine.arguments[0]
        let script = "#!/bin/sh\nexec '\(executable.replacingOccurrences(of: "'", with: "'\\''"))' topics \"$@\"\n"
        let scriptURL = folder.appendingPathComponent("topics")
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return folder
    }

    private func transcriptText(for run: RunState) -> String {
        var out = "# Transcript for this segmenter run. Braces on context lines show where they were assigned before this run.\n"
        for (region, name) in [(RunLine.Region.context, "Context"), (.decide, "Decide"), (.lookahead, "Look-ahead")] {
            if let range = run.range(region) {
                out += "# \(name): \(run.lines[range.lowerBound].label)–\(run.lines[range.upperBound].label)\n"
            } else {
                out += "# \(name): none\n"
            }
        }

        var rows: [TranscriptText.Row] = []
        for (index, line) in run.lines.enumerated() {
            var header: String?
            if index == 0 || run.lines[index - 1].region != line.region {
                switch line.region {
                case .context: header = "===== CONTEXT: earlier lines ====="
                case .decide: header = "===== DECIDE: assign every line ====="
                case .lookahead: header = "===== LOOK-AHEAD: read only ====="
                }
            }
            var tag = ""
            if line.region == .context, let assignment = line.assignment {
                switch assignment.kind {
                case .topic: tag = "{T\(assignment.topic ?? 0)} "
                case .aside: tag = "{T\(assignment.topic ?? 0) aside} "
                case .noise: tag = "{noise} "
                }
            }
            rows.append(TranscriptText.Row(label: line.label, start: line.start, end: line.end, text: tag + line.text, header: header))
        }
        return out + TranscriptText.render(rows)
    }

    private func prompt(for run: RunState) -> String {
        let base = Bundle.main.url(forResource: "segmenter", withExtension: "md")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        func describe(_ region: RunLine.Region) -> String {
            guard let range = run.range(region) else { return "none" }
            let first = run.lines[range.lowerBound]
            let last = run.lines[range.upperBound]
            return "\(first.label)–\(last.label), \(Self.clock.string(from: first.start)) to \(Self.clock.string(from: last.start))"
        }
        return base + Vocabulary.promptSection() + """


            ## This run

            Your working folder has `transcript.txt`, `state.json` and the `./topics` command. Never edit `state.json` directly.

            - Context: \(describe(.context))
            - Decide: \(describe(.decide))
            - Look-ahead: \(describe(.lookahead))

            \(cutNote(for: run))
            Start with `./topics status`.
            """
    }

    /// What a run that stops at a cut needs to know.
    private func cutNote(for run: RunState) -> String {
        guard let cut = run.cut else { return "" }
        let time = Self.clock.string(from: cut)
        if run.range(.lookahead) == nil {
            return """
                The owner cut the conversation by hand at \(time), where the decide region ends. Nothing after the cut is part of this run. Whatever topic is open at the end of the decide region is closed at the cut once you're done, so split the region as if nothing followed it, and give the last topic a title and description that cover all of it.

                """
        }
        return """
            The owner cut the conversation by hand at \(time), where the look-ahead ends. Nothing after the cut is part of this run.

            """
    }

    private func pruneOldRuns() {
        let fm = FileManager.default
        guard let runs = try? fm.contentsOfDirectory(at: Self.runsURL, includingPropertiesForKeys: nil) else { return }
        for old in runs.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).dropLast(Self.keptRuns) {
            try? fm.removeItem(at: old)
        }
    }

    private static var clock: DateFormatter { TranscriptText.clock }
}

/// Transcript lines as the agents read them, with day and silence markers.
enum TranscriptText {
    struct Row {
        let label: String
        let start: Date
        let end: Date
        let text: String
        /// A line printed before this row, such as a region heading.
        var header: String? = nil
    }

    static func render(_ rows: [Row]) -> String {
        var out = ""
        var previous: Row?
        for row in rows {
            if let header = row.header { out += "\n\(header)\n" }
            if previous == nil || !Calendar.current.isDate(row.start, inSameDayAs: previous!.start) {
                out += "--- \(row.start.formatted(.dateTime.weekday(.wide).month(.wide).day())) ---\n"
            }
            if let previous {
                let gap = row.start.timeIntervalSince(previous.end)
                if gap > 120 { out += "--- \(duration(gap)) silence ---\n" }
            }
            out += "\(row.label) \(clock.string(from: row.start)) \(row.text)\n"
            previous = row
        }
        return out
    }

    static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds / 60)
        return minutes < 90 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
}

/// Speaker names for the transcript the agents read, from `speakers.json`.
struct SpeakerDirectory {
    private struct Stored: Decodable {
        var profiles: [SpeakerProfile]
    }

    let profiles: [UUID: SpeakerProfile]

    static func load() -> SpeakerDirectory {
        guard let raw = try? Data(contentsOf: SpeakerRegistry.fileURL),
            let stored = try? JSONDecoder().decode(Stored.self, from: raw)
        else { return SpeakerDirectory(profiles: [:]) }
        return SpeakerDirectory(profiles: Dictionary(stored.profiles.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }))
    }

    /// Follows merges to the speaker an ID belongs to now.
    func resolve(_ id: UUID?) -> SpeakerProfile? {
        var current = id.flatMap { profiles[$0] }
        var hops = 0
        while let next = current?.mergedInto, hops < 20 {
            current = profiles[next]
            hops += 1
        }
        // A discarded voice, such as music or a film, is nobody.
        return current?.discarded == true ? nil : current
    }

    struct Speaker: Codable, Hashable {
        /// `S2`, or `U-3f2a` for a voice without a number. Nil when nobody could be determined.
        let handle: String?
        let name: String
        let isMe: Bool
    }

    func speaker(for id: UUID?) -> Speaker {
        guard let profile = resolve(id) else { return Speaker(handle: nil, name: "?", isMe: false) }
        guard let number = profile.number else {
            return Speaker(handle: "U-\(profile.id.uuidString.prefix(4).lowercased())", name: "Unknown voice", isMe: false)
        }
        let name = profile.name.flatMap { $0.isEmpty ? nil : $0 } ?? (profile.isMe ? "Me" : "Speaker \(number)")
        return Speaker(handle: "S\(number)", name: name, isMe: profile.isMe)
    }

    /// `[S2 Jeffrey]`, `[S1 Moulik (me)]`, `[U-3f2a Unknown voice]` or `[?]`.
    func tag(for id: UUID?) -> String {
        let speaker = speaker(for: id)
        guard let handle = speaker.handle else { return "[?]" }
        return "[\(handle) \(speaker.name)\(speaker.isMe ? " (me)" : "")]"
    }

    /// One utterance as a single line, with a tag wherever the speaker changes.
    func render(_ segment: TranscriptSegment) -> String {
        guard let turns = segment.turns, !turns.isEmpty else {
            return "[?] \(segment.text)"
        }
        var parts: [String] = []
        var lastTag: String?
        for turn in turns {
            let tag = self.tag(for: turn.speakerId)
            if tag != lastTag {
                parts.append("\(tag) \(turn.text)")
                lastTag = tag
            } else {
                parts[parts.count - 1] += " \(turn.text)"
            }
        }
        return parts.joined(separator: " ")
    }
}
