import XCTest

@testable import Hobola

/// The order guarantees of work moved off the main thread: the library
/// builds, note reloads and sync payload checks.
@MainActor
final class LatestBuildTests: XCTestCase {
    /// Inputs that a build copies, and a build that takes a while.
    private final class Inputs {
        var value = 0
    }

    private func builds(_ inputs: Inputs, taking seconds: Double) -> LatestBuild<Int> {
        LatestBuild(0) {
            let value = inputs.value
            return {
                Thread.sleep(forTimeInterval: seconds)
                return value
            }
        }
    }

    func testCurrentIncludesEveryChangeBeforeTheCall() async {
        let inputs = Inputs()
        let latest = builds(inputs, taking: 0.02)
        inputs.value = 1
        latest.changed()
        inputs.value = 2
        latest.changed()
        let current = await latest.current()
        XCTAssertEqual(current, 2)
    }

    func testCurrentWithNoChangesReturnsAtOnce() async {
        let latest = builds(Inputs(), taking: 5)
        let started = Date()
        let current = await latest.current()
        XCTAssertEqual(current, 0)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }

    /// A change arrives during every build, as new lines do in a long
    /// conversation. A caller waits only for the changes made before it
    /// asked, not for the changes to stop.
    func testCurrentIsNotHeldUpByLaterChanges() async {
        let inputs = Inputs()
        let latest = builds(inputs, taking: 0.03)
        let stream = Task { @MainActor in
            for _ in 0..<200 {
                inputs.value += 1
                latest.changed()
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        try? await Task.sleep(for: .milliseconds(50))
        let asked = inputs.value
        let started = Date()
        let current = await latest.current()
        XCTAssertGreaterThanOrEqual(current, asked)
        // The stream goes on for two seconds; one or two builds take 0.06.
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
        stream.cancel()
    }

    func testPublishesInOrderAndTheLastIncludesTheLastChange() async {
        let inputs = Inputs()
        let latest = builds(inputs, taking: 0.01)
        var published: [Int] = []
        latest.publish = { published.append($0) }
        for _ in 0..<20 {
            inputs.value += 1
            latest.changed()
            try? await Task.sleep(for: .milliseconds(3))
        }
        _ = await latest.current()
        XCTAssertEqual(published, published.sorted())
        XCTAssertEqual(Set(published).count, published.count)
        XCTAssertEqual(published.last, 20)
        XCTAssertEqual(latest.value, 20)
    }
}

@MainActor
final class InOrderTests: XCTestCase {
    /// An older reload whose read is slow still finishes before a newer one
    /// starts, so the newer result is the one left in place.
    func testSlowOlderWorkFinishesBeforeNewerWorkStarts() async {
        let order = InOrder()
        var events: [String] = []
        var state = ""
        let older = Task { @MainActor in
            await order.run {
                events.append("older read")
                try? await Task.sleep(for: .milliseconds(100))
                state = "older"
                events.append("older applied")
            }
        }
        try? await Task.sleep(for: .milliseconds(10))
        let newer = Task { @MainActor in
            await order.run {
                events.append("newer read")
                state = "newer"
                events.append("newer applied")
            }
        }
        await older.value
        await newer.value
        XCTAssertEqual(events, ["older read", "older applied", "newer read", "newer applied"])
        XCTAssertEqual(state, "newer")
    }

    func testRunReturnsAfterItsOwnWork() async {
        let order = InOrder()
        var done = false
        await order.run {
            try? await Task.sleep(for: .milliseconds(20))
            done = true
        }
        XCTAssertTrue(done)
    }
}

@MainActor
final class SyncCheckTests: XCTestCase {
    private func source(
        titles: [Int: String] = [1: "Lunch"], published: [Int: String] = [1: "note-1"], owner: String? = "me",
        speakers: [UUID: SpeakerProfile] = [:]
    ) -> SyncSource {
        SyncSource(
            library: Library(), speakers: speakers, notes: [:], topicTitles: titles, publishedIds: published,
            ownerMemberId: owner)
    }

    func testSameInputsBuildTheSame() {
        XCTAssertTrue(source().builds(7, sameAs: source()))
    }

    /// A note links to others by their titles and published IDs, so a
    /// rename or a publish elsewhere makes a payload built before it stale.
    func testLinkedNoteChangesMakeAPayloadStale() {
        XCTAssertFalse(source().builds(7, sameAs: source(titles: [1: "Lunch with Sam"])))
        XCTAssertFalse(source().builds(7, sameAs: source(published: [1: "note-2"])))
        XCTAssertFalse(source().builds(7, sameAs: source(owner: "someone else")))
        let speaker = SpeakerProfile(
            id: UUID(), number: 3, name: "Sam", isMe: false, centroid: [], speechSeconds: 0, firstSeen: Date(),
            lastSeen: Date(), mergedInto: nil, voiceSeconds: 0)
        XCTAssertFalse(source().builds(7, sameAs: source(speakers: [speaker.id: speaker])))
    }

    /// Snapshots handed out in turn: what the note is built from, then what
    /// it is after the build.
    private final class Snapshots {
        var values: [Int]
        var taken = 0
        init(_ values: [Int]) { self.values = values }
        func next() -> Int {
            defer { taken += 1 }
            return values[min(taken, values.count - 1)]
        }
    }

    func testUnchangedSnapshotKeepsTheFirstBuild() async {
        let snapshots = Snapshots([1, 1])
        let built = await SyncSource.checked(
            snapshot: { snapshots.next() }, build: { "built from \($0)" }, unchanged: { $0 == $1 })
        XCTAssertEqual(built, "built from 1")
        XCTAssertEqual(snapshots.taken, 2)
    }

    /// The note changed while it was being built: the first build is thrown
    /// away and it's built again from the new state, which is then sent.
    func testChangeDuringTheBuildBuildsAgain() async {
        let snapshots = Snapshots([1, 2, 2, 2])
        let built = await SyncSource.checked(
            snapshot: { snapshots.next() }, build: { "built from \($0)" }, unchanged: { $0 == $1 })
        XCTAssertEqual(built, "built from 2")
        XCTAssertEqual(snapshots.taken, 4)
    }

    func testKeepsChangingGivesUp() async {
        let snapshots = Snapshots(Array(0..<20))
        let built = await SyncSource.checked(
            attempts: 5, snapshot: { snapshots.next() }, build: { "built from \($0)" }, unchanged: { $0 == $1 })
        XCTAssertNil(built)
        XCTAssertEqual(snapshots.taken, 10)
    }

    func testGoneNoteBuildsNothing() async {
        let snapshots = Snapshots([1])
        let built: String? = await SyncSource.checked(
            snapshot: { snapshots.next() }, build: { _ in nil }, unchanged: { $0 == $1 })
        XCTAssertNil(built)
        XCTAssertEqual(snapshots.taken, 1)
    }
}

/// Notes go to the server before they're written, so the iPhone and the web
/// can read their transcripts: open topics, and speech not sorted yet.
@MainActor
final class UnwrittenPayloadTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let sam = SpeakerProfile(
        id: UUID(), number: 3, name: "Sam", isMe: false, centroid: [], speechSeconds: 0, firstSeen: Date(),
        lastSeen: Date(), mergedInto: nil, voiceSeconds: 0)

    private func segment(at offset: TimeInterval, _ text: String) -> TranscriptSegment {
        TranscriptSegment(
            id: UUID(), start: start.addingTimeInterval(offset), end: start.addingTimeInterval(offset + 5), text: text,
            confidence: 1, audioFile: "",
            turns: [SpeakerTurn(speakerId: sam.id, start: 0, end: 5, text: text)])
    }

    private func payload(_ thread: Library.Thread, library: Library) -> NotePayload {
        let source = SyncSource(
            library: library, speakers: [sam.id: sam], notes: [:], topicTitles: [:], publishedIds: [:],
            ownerMemberId: nil)
        return NotePayload(thread: thread, source: source, sourceKey: "mac:\(thread.id)", spaceId: nil, folderId: nil)
    }

    func testSpeechNotSortedYetGoesOutWithItsTranscript() throws {
        let segments = [segment(at: 0, "Shall we get lunch?"), segment(at: 10, "Sure.")]
        let library = Library(
            segments: segments, topics: [], notes: [:], assignments: [:], isListening: false, now: start,
            speaker: { [sam] id in id == sam.id ? sam : nil })
        let thread = try XCTUnwrap(library.thread(Library.unsortedId))
        let built = payload(thread, library: library)
        XCTAssertEqual(built.title, "Not sorted yet")
        XCTAssertEqual(built.body, "")
        XCTAssertEqual(built.transcript.flatMap(\.lines).map(\.text), ["Shall we get lunch?", "Sure."])
        XCTAssertEqual(built.people.map(\.handle), ["S3"])
    }

    func testOpenTopicGoesOutBeforeItsNoteIsWritten() throws {
        let first = segment(at: 0, "About the deck.")
        let topic = Topic(
            id: 4, title: "", description: "", continues: nil, isClosed: false, firstLineAt: first.start,
            lastLineAt: first.end, createdAt: start, updatedAt: start)
        let library = Library(
            segments: [first], topics: [topic], notes: [:], assignments: [first.id: TopicAssignment(kind: .topic, topic: 4)],
            isListening: false, now: start, speaker: { [sam] id in id == sam.id ? sam : nil })
        let thread = try XCTUnwrap(library.thread(4))
        XCTAssertNil(thread.parts.last?.note)
        let built = payload(thread, library: library)
        // The server needs a title, and this topic doesn't have one yet.
        XCTAssertEqual(built.title, "Untitled")
        XCTAssertEqual(built.body, "")
        XCTAssertEqual(built.transcript.flatMap(\.lines).map(\.text), ["About the deck."])
    }
}
