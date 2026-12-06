import XCTest

@testable import Hobola

final class TranscriptCacheTests: XCTestCase {
    private var rootDir: URL!
    private var recordingsDir: URL!
    private var cacheDir: URL!

    override func setUpWithError() throws {
        rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hobola-cache-tests-\(UUID().uuidString)", isDirectory: true)
        recordingsDir = rootDir.appendingPathComponent("Recordings", isDirectory: true)
        cacheDir = rootDir.appendingPathComponent("Cache/transcripts", isDirectory: true)
        try FileManager.default.createDirectory(at: recordingsDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: rootDir)
    }

    private func writeDay(_ day: String, lines: [String]) throws -> URL {
        let dir = recordingsDir.appendingPathComponent(day, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("transcript.jsonl")
        let body = lines.joined(separator: "\n") + (lines.isEmpty ? "" : "\n")
        try Data(body.utf8).write(to: url, options: .atomic)
        return url
    }

    private func encodeSegment(_ segment: TranscriptSegment) throws -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatter.string(from: date))
        }
        return String(decoding: try encoder.encode(segment), as: UTF8.self)
    }

    func testSegmentStructIsCompact() {
        XCTAssertLessThanOrEqual(MemoryLayout<TranscriptSegment>.stride, 16)
    }

    func testRoundTripPreservesEveryFieldAndEdgeCase() throws {
        let s1 = UUID()
        let s2 = UUID()
        let t0 = Date(timeIntervalSince1970: 1_796_455_772.123)

        let expected: [TranscriptSegment] = [
            // Single turn with identical text (exercises single-turn text dedup) + escapes & Unicode
            TranscriptSegment(
                id: UUID(),
                start: t0,
                end: t0.addingTimeInterval(3.456),
                text: "Quote \"hi\" \\ slash \n newline, café, नमस्ते, 你好, 😀",
                confidence: 0.9125,
                audioFile: "audio/083000-11111111.m4a",
                turns: [
                    SpeakerTurn(
                        speakerId: s1, start: 0.0, end: 3.45,
                        text: "Quote \"hi\" \\ slash \n newline, café, नमस्ते, 你好, 😀", isManual: true)
                ],
                recordingId: "rec-1",
                words: [
                    TimedWord(text: "Quote", start: 0.0, end: 0.5),
                    TimedWord(text: "😀", start: 2.9, end: 3.4),
                ],
                language: "hi",
                heardAs: "original english",
                callId: "call-42",
                track: .remote,
                reviewed: true),
            // Multi-turn with nil speaker, isManual false/nil, track .mic, reviewed false
            TranscriptSegment(
                id: UUID(),
                start: t0.addingTimeInterval(10.0),
                end: t0.addingTimeInterval(15.25),
                text: "hello there general",
                confidence: 0.75,
                audioFile: "audio/083010-22222222.m4a",
                turns: [
                    SpeakerTurn(speakerId: nil, start: 0.0, end: 2.0, text: "hello there", isManual: false),
                    SpeakerTurn(speakerId: s2, start: 2.1, end: 5.2, text: "general", isManual: nil),
                ],
                recordingId: nil,
                words: [],
                language: "en",
                heardAs: nil,
                callId: "call-42",
                track: .mic,
                reviewed: false),
            // Missing optional arrays (turns == nil, words == nil, reviewed == nil)
            TranscriptSegment(
                id: UUID(),
                start: t0.addingTimeInterval(20.0),
                end: t0.addingTimeInterval(22.5),
                text: "plain line",
                confidence: 1.0,
                audioFile: "audio/083020-33333333.m4a",
                turns: nil,
                words: nil),
            // Empty turns array vs nil turns
            TranscriptSegment(
                id: UUID(),
                start: t0.addingTimeInterval(30.0),
                end: t0.addingTimeInterval(31.0),
                text: "empty turns",
                confidence: 0.5,
                audioFile: "audio/083030-44444444.m4a",
                turns: [],
                words: nil),
        ]

        // Include a blank line, a malformed line, and a line with a non-Z timezone offset (fallback path)
        let fallbackId = UUID()
        let fallbackJSON =
            "{\"id\":\"\(fallbackId.uuidString)\",\"start\":\"2026-12-05T10:30:00.500+02:00\",\"end\":\"2026-12-05T10:30:02.500+02:00\",\"text\":\"tz fallback \\uD83D\\uDE00\",\"confidence\":0.8,\"audioFile\":\"audio/083000-fallback.m4a\"}"
        let fallbackExpected = try TranscriptStore.fallbackDecode(Data(fallbackJSON.utf8))

        var lines = try expected.map(encodeSegment)
        lines.insert("", at: 1)
        lines.insert("{not valid json", at: 2)
        lines.append(fallbackJSON)
        try writeDay("2026-12-05", lines: lines)

        // Compare bit-for-bit against the legacy JSONDecoder + ISO8601DateFormatter path.
        let expectedAll = lines
            .compactMap { try? TranscriptStore.fallbackDecode(Data($0.utf8)) }
            .sorted { $0.start < $1.start }
        XCTAssertEqual(expectedAll.count, 5)

        // Cold load builds the cache
        let cold = TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir)
        XCTAssertEqual(cold, expectedAll)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("2026-12-05.tcache").path))

        // Invalidate in-memory map so the next load exercises mmap from disk
        TranscriptCache.invalidate(dayName: "2026-12-05", cacheDir: cacheDir)
        let warm = TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir)
        XCTAssertEqual(warm, expectedAll)

        // Cached and owned values have identical hashes and Codable output
        for (got, want) in zip(warm, expectedAll) {
            XCTAssertEqual(got, want)
            XCTAssertEqual(got.hashValue, want.hashValue)
            XCTAssertEqual(got.hasTurns, want.turns != nil)
            XCTAssertEqual(got.hasCallId, want.callId != nil)
        }
    }

    func testCopyOnWriteMutationPreservesValueSemantics() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_455_772.0)
        let seg = TranscriptSegment(
            id: UUID(), start: t0, end: t0.addingTimeInterval(2), text: "hello world", confidence: 0.9,
            audioFile: "audio/a.m4a",
            turns: [SpeakerTurn(speakerId: UUID(), start: 0, end: 2, text: "hello world")],
            words: [TimedWord(text: "hello", start: 0, end: 1), TimedWord(text: "world", start: 1, end: 2)])
        try writeDay("2026-12-05", lines: [try encodeSegment(seg)])

        let loaded = TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir)
        XCTAssertEqual(loaded.count, 1)
        let original = loaded[0]
        var copy = original
        copy.reviewed = true
        copy.language = "en"

        XCTAssertNil(original.reviewed)
        XCTAssertNil(original.language)
        XCTAssertEqual(copy.reviewed, true)
        XCTAssertEqual(copy.language, "en")
        XCTAssertEqual(copy.words, seg.words)
        XCTAssertNotEqual(original, copy)

        // Mutating an already-owned copy still preserves CoW isolation.
        var copy2 = copy
        copy2.language = "hi"
        XCTAssertEqual(copy.language, "en")
        XCTAssertEqual(copy2.language, "hi")
    }

    func testCacheRebuildsOnAppendReplaceCorruptionAndDeletion() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_455_772.0)
        let first = TranscriptSegment(
            id: UUID(), start: t0, end: t0.addingTimeInterval(1), text: "first", confidence: 0.9,
            audioFile: "audio/1.m4a", turns: nil)
        let second = TranscriptSegment(
            id: UUID(), start: t0.addingTimeInterval(5), end: t0.addingTimeInterval(6), text: "second", confidence: 0.8,
            audioFile: "audio/2.m4a", turns: nil)
        let jsonlURL = try writeDay("2026-12-05", lines: [try encodeSegment(first)])
        XCTAssertEqual(TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir), [first])

        // Append a line
        let handle = try FileHandle(forWritingTo: jsonlURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((try encodeSegment(second) + "\n").utf8))
        try handle.close()
        XCTAssertEqual(TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir), [first, second])

        // Corrupt the cache file on disk and clear memory cache -> must rebuild cleanly
        let cacheFile = cacheDir.appendingPathComponent("2026-12-05.tcache")
        try Data("corrupted".utf8).write(to: cacheFile, options: .atomic)
        TranscriptCache.invalidate(dayName: "2026-12-05", cacheDir: cacheDir)
        XCTAssertEqual(TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir), [first, second])

        // Replace atomically with modified text of identical length
        let edited = TranscriptSegment(
            id: first.id, start: first.start, end: first.end, text: "FIRST", confidence: first.confidence,
            audioFile: first.audioFile, turns: nil)
        try writeDay("2026-12-05", lines: [try encodeSegment(edited)])
        XCTAssertEqual(TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir), [edited])

        // Delete source file -> cache invalidated and empty result
        try FileManager.default.removeItem(at: jsonlURL)
        XCTAssertEqual(TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir), [])
    }

    func testRollbackClearsInternedStringsAndRemoveDeletesDiskCache() throws {
        // 1. A truncated line interns language/callId/recordingId before failing.
        // 2. A valid fallback line (offset date) interns language before triggering fallback.
        // 3. A following normal line writes text before referencing those same interned strings.
        let fallbackId = UUID()
        let normalId = UUID()
        let lines = [
            "{\"language\":\"en\",\"callId\":\"call-truncated\",\"recordingId\":\"rec-truncated\",",
            "{\"language\":\"hi\",\"callId\":\"call-fb\",\"recordingId\":\"rec-fb\",\"id\":\"\(fallbackId.uuidString)\",\"start\":\"2026-12-05T10:30:00.500+02:00\",\"end\":\"2026-12-05T10:30:02.500+02:00\",\"text\":\"hello fallback\",\"confidence\":0.8,\"audioFile\":\"audio/fb.m4a\"}",
            "{\"text\":\"hello normal\",\"id\":\"\(normalId.uuidString)\",\"start\":\"2026-12-05T08:30:10.000Z\",\"end\":\"2026-12-05T08:30:12.000Z\",\"confidence\":0.9,\"audioFile\":\"audio/n.m4a\",\"language\":\"en\",\"callId\":\"call-truncated\",\"recordingId\":\"rec-truncated\"}",
        ]
        try writeDay("2026-12-05", lines: lines)

        let loaded = TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir)
        XCTAssertEqual(loaded.count, 2)
        XCTAssertEqual(loaded[0].id, fallbackId)
        XCTAssertEqual(loaded[0].language, "hi")
        XCTAssertEqual(loaded[0].callId, "call-fb")
        XCTAssertEqual(loaded[0].recordingId, "rec-fb")
        XCTAssertEqual(loaded[1].id, normalId)
        XCTAssertEqual(loaded[1].language, "en")
        XCTAssertEqual(loaded[1].callId, "call-truncated")
        XCTAssertEqual(loaded[1].recordingId, "rec-truncated")

        // Verify disk cache is removed immediately when `remove` is called (e.g. Forget).
        let cacheFile = cacheDir.appendingPathComponent("2026-12-05.tcache")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))
        TranscriptCache.remove(dayName: "2026-12-05", cacheDir: cacheDir)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheFile.path))
    }

    func testUnsortedDaysAreStillReturnedSortedByStart() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_455_772.0)
        let later = TranscriptSegment(
            id: UUID(), start: t0.addingTimeInterval(100), end: t0.addingTimeInterval(102), text: "later",
            confidence: 0.9, audioFile: "audio/2.m4a", turns: nil)
        let earlier = TranscriptSegment(
            id: UUID(), start: t0, end: t0.addingTimeInterval(2), text: "earlier",
            confidence: 0.9, audioFile: "audio/1.m4a", turns: nil)
        try writeDay("2026-12-05", lines: [try encodeSegment(later), try encodeSegment(earlier)])
        let loaded = TranscriptCache.loadAll(rootURL: recordingsDir, cacheDir: cacheDir)
        XCTAssertEqual(loaded.map(\.id), [earlier.id, later.id])
    }

    func testFastTopicParserMatchesJSONDecoder() throws {
        let t0 = Date(timeIntervalSince1970: 1_796_455_772)
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let stored = TopicStore.Stored(
            nextTopicId: 3,
            topics: [
                Topic(
                    id: 1, title: "Morning \"coffee\" & sync", description: "Line 1\nLine 2 😀",
                    continues: nil, isClosed: true, firstLineAt: t0, lastLineAt: t0.addingTimeInterval(600),
                    createdAt: t0.addingTimeInterval(700), updatedAt: t0.addingTimeInterval(800),
                    callId: "call-1", manualTitle: "Standup"),
                Topic(
                    id: 2, title: "Follow up", description: "Continued",
                    continues: 1, isClosed: false, firstLineAt: t0.addingTimeInterval(1000),
                    lastLineAt: t0.addingTimeInterval(1200), createdAt: t0.addingTimeInterval(1300),
                    updatedAt: t0.addingTimeInterval(1400), callId: nil, manualTitle: nil),
            ],
            assignments: [
                id1.uuidString: TopicAssignment(kind: .topic, topic: 1, note: nil, isManual: true),
                id2.uuidString: TopicAssignment(kind: .aside, topic: 2, note: "Quick \"detour\"", isManual: false),
                id3.uuidString: TopicAssignment(kind: .noise, topic: nil, note: "TV background", isManual: nil),
            ],
            cuts: [t0.addingTimeInterval(900)],
            lastCut: t0.addingTimeInterval(900))

        let url = rootDir.appendingPathComponent("topics.json")
        let encoded = try TopicStore.encoder.encode(stored)
        try encoded.write(to: url, options: .atomic)

        let decoded = try TopicStore.decoder.decode(TopicStore.Stored.self, from: encoded)
        let fast = try XCTUnwrap(TopicStore.parseFast(path: url.path))

        XCTAssertEqual(fast.stored.nextTopicId, decoded.nextTopicId)
        XCTAssertEqual(fast.stored.topics, decoded.topics)
        XCTAssertEqual(fast.stored.assignments, decoded.assignments)
        XCTAssertEqual(fast.stored.cuts, decoded.cuts)
        XCTAssertEqual(fast.stored.lastCut, decoded.lastCut)
        XCTAssertEqual(fast.assignedIds, Set([id1, id2, id3]))
    }
}
