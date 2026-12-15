import XCTest

@testable import Hobola

final class ServerProfileTests: XCTestCase {
    private let original = URL(string: "https://original.example.org")!
    private let other = URL(string: "https://notes.example.org")!

    func testCanonicalOrigin() {
        for input in ["notes.example.org", " HTTPS://NOTES.example.ORG:443/ ", "https://notes.example.org"] {
            XCTAssertEqual(ServerProfile.origin(input), other)
        }
        for input in ["http://localhost:3000", "http://127.0.0.1:3456", "http://[::1]:8080", "https://notes.example.org:8443"] {
            XCTAssertEqual(ServerProfile.origin(input)?.absoluteString, input)
        }
        for input in [
            "", "https://", "http://other.org", "http://localhost.example.org", "file:///tmp", "https://me@notes.org",
            "example.org/path", "example.org?q=1", "example.org#", "example.org:0", "example.org:65536", "example.org:",
            "bad host", "https://notes.example.org%2f", "https://other.org\\@notes.org",
        ] {
            XCTAssertNil(ServerProfile.origin(input), input)
        }
    }

    func testSwitchAndReturnKeepLibraryAndSyncStateTogether() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func open() -> ServerProfile { ServerProfile(root: root, original: original) }
        let initial = open()
        XCTAssertEqual(initial.server, original)
        XCTAssertEqual(initial.dataURL, root)
        XCTAssertEqual(initial.key("sharingInstallId"), "sharingInstallId")
        try initial.save(other)
        XCTAssertEqual(initial.server, original)
        let switched = open()
        let hash = "88a1042397372f4a00a06cbd55730d76221fe9da8b7c485848fc0568a1f4b4c6"
        XCTAssertEqual(switched.server, other)
        XCTAssertEqual(switched.dataURL, root.appendingPathComponent("Servers/\(hash)", isDirectory: true))
        XCTAssertEqual(switched.key("sharingInstallId"), "sharingInstallId.\(hash)")
        XCTAssertNotEqual(switched.key("forgottenPublishedNotes"), initial.key("forgottenPublishedNotes"))
        try FileManager.default.createDirectory(at: switched.dataURL, withIntermediateDirectories: true)
        try switched.save(original)
        XCTAssertEqual(open().dataURL, root)
        XCTAssertEqual(open().server, original)
        let offline = await open().canOpen(other)
        XCTAssertTrue(offline)
        try open().save(other)
        XCTAssertEqual(open().dataURL, switched.dataURL)
        let forced = ServerProfile(root: root, original: original, override: other.absoluteString)
        XCTAssertEqual(forced.dataURL, switched.dataURL)
        let fixture = ServerProfile(root: root, original: original, override: "http://localhost:9876", fixture: true)
        XCTAssertEqual(fixture.server.absoluteString, "http://localhost:9876")
        XCTAssertEqual(fixture.dataURL, root)
    }
}
