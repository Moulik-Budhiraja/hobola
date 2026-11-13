import XCTest

@testable import Hobola

final class RecordingImportTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 2_000_000)

    func testARecordingStartsWhenItsFileWasMade() {
        let created = now.addingTimeInterval(-86_400)
        XCTAssertEqual(RecordingImports.startDate(created: created, duration: 1800, now: now), created)
    }

    func testARecordingNeverRunsIntoTheFuture() {
        // The file was made as a 30 minute recording ended, 10 minutes ago.
        let created = now.addingTimeInterval(-600)
        XCTAssertEqual(
            RecordingImports.startDate(created: created, duration: 1800, now: now), now.addingTimeInterval(-1800))
        // A file dated in the future, with a length that couldn't be read.
        XCTAssertEqual(RecordingImports.startDate(created: now.addingTimeInterval(60), duration: 0, now: now), now)
    }

    func testProgressAndResultsAreWordedForTheSettingsRow() {
        XCTAssertNil(RecordingImports.summary(.idle))
        XCTAssertEqual(RecordingImports.summary(.importing(file: 1, of: 1, progress: 0.4)), "40%")
        XCTAssertEqual(RecordingImports.summary(.importing(file: 2, of: 3, progress: 0.999)), "2 of 3 · 99%")
        XCTAssertEqual(RecordingImports.summary(.importing(file: 1, of: 1, progress: 1.2)), "100%")
        XCTAssertEqual(RecordingImports.summary(.done(lines: 12, alreadyImported: 0)), "12 lines")
        XCTAssertEqual(RecordingImports.summary(.done(lines: 1, alreadyImported: 1)), "1 line")
        XCTAssertEqual(RecordingImports.summary(.done(lines: 0, alreadyImported: 0)), "No new lines")
        XCTAssertEqual(RecordingImports.summary(.done(lines: 0, alreadyImported: 2)), "Already imported")
        XCTAssertEqual(RecordingImports.summary(.failed("The recording couldn't be read")), "The recording couldn't be read")
    }

    func testOnlyAudioFilesAreTaken() {
        XCTAssertTrue(RecordingImports.isAudio(URL(fileURLWithPath: "/tmp/Lunch with Priya.m4a")))
        XCTAssertTrue(RecordingImports.isAudio(URL(fileURLWithPath: "/tmp/memo.WAV")))
        XCTAssertTrue(RecordingImports.isAudio(URL(fileURLWithPath: "/tmp/talk.mp3")))
        XCTAssertFalse(RecordingImports.isAudio(URL(fileURLWithPath: "/tmp/notes.md")))
        XCTAssertFalse(RecordingImports.isAudio(URL(fileURLWithPath: "/tmp/clip.mov")))
        XCTAssertFalse(RecordingImports.isAudio(URL(fileURLWithPath: "/tmp/folder")))
        XCTAssertFalse(RecordingImports.isAudio(URL(string: "https://example.com/a.m4a")!))
    }

    func testTheSameAudioUnderAnotherNameIsTheSameRecording() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let audio = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let first = folder.appendingPathComponent("a.m4a")
        let copy = folder.appendingPathComponent("copy of a.m4a")
        let other = folder.appendingPathComponent("b.m4a")
        try audio.write(to: first)
        try audio.write(to: copy)
        try (audio + Data([1])).write(to: other)

        let hash = try XCTUnwrap(RecordingImports.hash(of: first))
        XCTAssertEqual(hash.count, 16)
        XCTAssertEqual(RecordingImports.hash(of: copy), hash)
        XCTAssertNotEqual(RecordingImports.hash(of: other), hash)
        XCTAssertNil(RecordingImports.hash(of: folder.appendingPathComponent("missing.m4a")))
    }
}
