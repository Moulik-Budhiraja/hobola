import XCTest

@testable import Hobola

final class DiskUsageTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("hobola-disk-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: folder)
    }

    /// Random bytes, so the file system can't store them as nothing.
    private func write(_ bytes: Int, to path: String) throws {
        let url = folder.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: url)
    }

    func testCountsEveryFileUnderTheFolders() throws {
        try write(200_000, to: "Recordings/2026-11-13/audio/a.m4a")
        try write(100_000, to: "Recordings/2026-11-13/transcript.jsonl")
        try write(300_000, to: "Calls/2026-11-13/101502-1a2b3c4d/mic.m4a")
        let recordings = DiskUsage.bytes(under: [folder.appendingPathComponent("Recordings")])
        // Space on disk is a little more than the files' lengths.
        XCTAssertGreaterThanOrEqual(recordings, 300_000)
        XCTAssertLessThan(recordings, 400_000)
        let all = DiskUsage.bytes(under: [folder.appendingPathComponent("Recordings"), folder.appendingPathComponent("Calls")])
        XCTAssertGreaterThanOrEqual(all, 600_000)
        XCTAssertLessThan(all, 700_000)
    }

    func testMissingFolderIsEmpty() {
        XCTAssertEqual(DiskUsage.bytes(under: [folder.appendingPathComponent("Nothing")]), 0)
        XCTAssertEqual(DiskUsage.bytes(under: []), 0)
    }

    func testFormatting() {
        let text = DiskUsage.formatted(12_400_000_000)
        XCTAssertTrue(text.hasPrefix("12"), text)
        XCTAssertTrue(text.hasSuffix("GB"), text)
        XCTAssertTrue(DiskUsage.formatted(0).hasPrefix("0"), DiskUsage.formatted(0))
    }
}
