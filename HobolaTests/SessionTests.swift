import XCTest

@testable import Hobola

/// Which notes lists show together as one stretch of talking.
final class SessionTests: XCTestCase {
    private let day = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func person(_ number: Int, isMe: Bool = false) -> SpeakerProfile {
        SpeakerProfile(
            id: UUID(), number: number, name: "Person \(number)", isMe: isMe, centroid: [], speechSeconds: 0,
            firstSeen: day, lastSeen: day, mergedInto: nil, voiceSeconds: 0)
    }

    /// A note talked about from `start` to `end` minutes into the day, on a
    /// call unless `inPerson`.
    private func note(
        _ id: Int, _ start: Double, _ end: Double, _ people: [SpeakerProfile], inPerson: Bool = false
    ) -> Library.Thread {
        let lines = people.enumerated().map { index, speaker in
            Library.Line(
                segmentId: UUID(), turnIndex: index, start: day.addingTimeInterval(start * 60),
                end: day.addingTimeInterval(end * 60), speaker: speaker, text: "words", isAside: false)
        }
        let topic = Topic(
            id: id, title: "Note \(id)", description: "", continues: nil, isClosed: true,
            firstLineAt: day.addingTimeInterval(start * 60), lastLineAt: day.addingTimeInterval(end * 60),
            createdAt: day, updatedAt: day, callId: inPerson ? nil : "call-\(id)")
        return Library.Thread(
            id: id, parts: [Library.Part(topic: topic, note: nil)], conversations: [Library.Conversation(lines: lines)],
            talk: people.map { Library.Talk(speaker: $0, seconds: 60) })
    }

    private func ids(_ threads: [Library.Thread]) -> [[Int]] {
        Library.sessions(threads).map { $0.threads.map(\.id) }
    }

    func testCallsThatFollowStraightOnAreOneSession() {
        let (me, archie) = (person(1, isMe: true), person(2))
        let threads = [
            note(3, 31, 51, [me, archie]), note(2, 26, 31, [archie, me]), note(1, 20, 26, [me, archie]),
        ]
        XCTAssertEqual(ids(threads), [[3, 2, 1]])
        let session = Library.sessions(threads)[0]
        XCTAssertEqual(session.id, 1)
        XCTAssertEqual(session.start, day.addingTimeInterval(20 * 60))
        XCTAssertEqual(session.end, day.addingTimeInterval(51 * 60))
        XCTAssertEqual(session.summary, "3 notes · 31m")
        // The owner comes last, whoever talked most.
        XCTAssertEqual(session.people.map { $0?.number }, [2, 1])
    }

    func testALongSilenceStartsAnotherSession() {
        let (me, archie) = (person(1, isMe: true), person(2))
        let threads = [note(3, 80, 90, [me, archie]), note(2, 26, 31, [me, archie]), note(1, 20, 26, [me, archie])]
        XCTAssertEqual(ids(threads), [[3], [2, 1]])
    }

    func testSomeoneElseEntirelyIsAnotherSession() {
        let (me, archie, sam) = (person(1, isMe: true), person(2), person(3))
        let threads = [note(2, 26, 31, [me, sam]), note(1, 20, 26, [me, archie])]
        XCTAssertEqual(ids(threads), [[2], [1]])
        // Someone joining doesn't split it.
        let joined = [note(2, 26, 31, [me, archie, sam]), note(1, 20, 26, [me, archie])]
        XCTAssertEqual(ids(joined), [[2, 1]])
    }

    func testInPersonNotesAreNeverGrouped() {
        let (me, archie) = (person(1, isMe: true), person(2))
        // One long conversation the segmenter split by subject.
        let talk = [
            note(3, 31, 51, [me, archie], inPerson: true), note(2, 26, 31, [archie, me], inPerson: true),
            note(1, 20, 26, [me, archie], inPerson: true),
        ]
        XCTAssertEqual(ids(talk), [[3], [2], [1]])
        // Nor with a call straight before or after.
        let mixed = [
            note(3, 31, 51, [me, archie]), note(2, 26, 31, [archie, me], inPerson: true),
            note(1, 20, 26, [me, archie]),
        ]
        XCTAssertEqual(ids(mixed), [[3], [2], [1]])
    }

    func testACallWithNobodyElseGoesWithItsNeighbour() {
        let (me, archie) = (person(1, isMe: true), person(2))
        let threads = [note(2, 26, 31, [me]), note(1, 20, 26, [me, archie])]
        XCTAssertEqual(ids(threads), [[2, 1]])
    }

    func testSomeoneFromAnEarlierDayDoesNotJoinTheNotes() {
        let (me, archie, sam) = (person(1, isMe: true), person(2), person(3))
        // Talked about with Archie the day before, and again now with Sam.
        let before = note(2, -1440, -1430, [me, archie]).conversations
        let again = note(2, 26, 31, [me, sam])
        let returned = Library.Thread(
            id: 2, parts: again.parts, conversations: before + again.conversations,
            talk: [me, archie, sam].map { Library.Talk(speaker: $0, seconds: 60) })
        let threads = [returned, note(1, 20, 26, [me, archie])]
        XCTAssertEqual(ids(threads), [[2], [1]])
        // And he isn't shown among the people of a session it does join.
        let session = Library.sessions([returned, note(1, 20, 26, [me, sam])])[0]
        XCTAssertEqual(session.threads.map(\.id), [2, 1])
        XCTAssertEqual(session.people.map { $0?.number }, [3, 1])
    }

    func testUnsortedSpeechStandsAlone() {
        let (me, archie) = (person(1, isMe: true), person(2))
        let threads = [note(Library.unsortedId, 26, 31, [me, archie], inPerson: true), note(1, 20, 26, [me, archie])]
        XCTAssertEqual(ids(threads), [[Library.unsortedId], [1]])
    }

    // MARK: A call's notes

    private func callOf(_ threads: [Library.Thread], _ calls: [Int: String]) -> [UUID: String] {
        var out: [UUID: String] = [:]
        for thread in threads {
            guard let call = calls[thread.id] else { continue }
            for line in thread.lines { out[line.segmentId] = call }
        }
        return out
    }

    func testACallsNotesAreTheCallsThatRanOnFromIt() {
        let (me, archie, sam) = (person(1, isMe: true), person(2), person(3))
        let threads = [
            note(4, 80, 90, [me, archie]), note(3, 31, 51, [me, archie]), note(2, 26, 31, [archie, me]),
            note(1, 10, 15, [me, sam], inPerson: true),
        ]
        let calls = callOf(threads, [4: "c", 3: "b", 2: "a"])
        XCTAssertEqual(Library.callNotes(of: threads[1], in: threads, callOf: calls).map(\.id), [2, 3])
        XCTAssertEqual(Library.callNotes(of: threads[0], in: threads, callOf: calls).map(\.id), [4])
        // Talking in person isn't a call.
        XCTAssertEqual(Library.callNotes(of: threads[3], in: threads, callOf: calls).map(\.id), [])
    }

    func testNotesMadeFromACallsLinesAreItsNotes() {
        let (me, archie) = (person(1, isMe: true), person(2))
        // Note 5 was moved out of the call by hand, and is a note of its own.
        let threads = [note(5, 200, 210, [me, archie], inPerson: true), note(2, 26, 31, [archie, me])]
        let calls = callOf(threads, [5: "a", 2: "a"])
        XCTAssertEqual(Library.callNotes(of: threads[1], in: threads, callOf: calls).map(\.id), [2, 5])
    }
}

/// What the folder suggester offers, and how its answer is read.
final class FolderSuggesterTests: XCTestCase {
    private func shared(_ id: String, space: String, folder: String?, daysAgo: Double = 0) -> SharedNote {
        SharedNote(
            id: id, title: "Note \(id)", body: "### Heading\n- @S2 said something", ownerId: "me", ownerName: "Me",
            spaceId: space, spaceName: "Proletic", folderId: folder,
            startedAt: Date(timeIntervalSinceReferenceDate: 800_000_000 - daysAgo * 86400), durationSeconds: 60,
            transcript: [],
            people: [SharedNote.Person(handle: "S2", name: "Archie", label: "Archie", isOwner: false, memberId: nil)])
    }

    private let space = ServerSpace(
        id: "space", name: "Proletic", role: "owner", noteCount: 0,
        folders: [
            ServerFolder(id: "hobola", name: "Hobola", parentId: nil, restricted: nil, noteCount: nil),
            ServerFolder(id: "design", name: "Design", parentId: "hobola", restricted: nil, noteCount: nil),
            ServerFolder(id: "empty", name: "Empty", parentId: nil, restricted: nil, noteCount: nil),
        ])

    func testOnlyFoldersWithEnoughNotesAreOffered() {
        var notes = (1...4).map { shared("h\($0)", space: "space", folder: "hobola", daysAgo: Double($0)) }
        notes += (1...2).map { shared("d\($0)", space: "space", folder: "design") }
        notes += (1...3).map { shared("t\($0)", space: "space", folder: nil) }
        let folders = FolderSuggester.folders(spaces: [space], notes: notes)
        XCTAssertEqual(folders.map(\.path), ["Proletic / Hobola", "Proletic (top of the space, in no folder)"])
        XCTAssertEqual(folders.map(\.label), ["F1", "F2"])
        XCTAssertEqual(folders[0].noteCount, 4)
        // Newest first, with handles written out as names.
        XCTAssertEqual(folders[0].examples.first?.title, "Note h1")
        XCTAssertEqual(folders[0].examples.first?.excerpt, "### Heading / - Archie said something")
    }

    func testANoteCanBeLeftOutOfAFoldersExamples() {
        let notes = (1...4).map { shared("h\($0)", space: "space", folder: "hobola", daysAgo: Double($0)) }
        let folders = FolderSuggester.folders(spaces: [space], notes: notes) { note in
            note.id == "h1" ? nil : FolderSuggester.Example(title: "Mine", date: note.startedAt, people: [], excerpt: "")
        }
        // Still counted as in the folder, but not shown.
        XCTAssertEqual(folders[0].noteCount, 4)
        XCTAssertEqual(folders[0].examples.map(\.title), ["Mine", "Mine", "Mine"])
    }

    func testNoFoldersWithoutNotes() {
        XCTAssertTrue(FolderSuggester.folders(spaces: [space], notes: []).isEmpty)
    }

    func testReadsTheAnswer() {
        let notes = (1...3).map { shared("h\($0)", space: "space", folder: "hobola") }
        let folders = FolderSuggester.folders(spaces: [space], notes: notes)
        let candidates = [11, 12, 13].enumerated().map { index, id in
            FolderSuggester.Candidate(
                label: "N\(index + 1)", threadId: id, title: "Title", date: Date(), people: [], body: "Body")
        }
        let report = """
            Here you go:
            {"notes": [{"note": "N1", "folder": "F1"}, {"note": "N2", "folder": null}, {"note": "N9", "folder": "F1"}]}
            """
        let chosen = FolderSuggester.parse(report, folders: folders, notes: candidates)
        XCTAssertEqual(chosen?[11]??.folderId, "hobola")
        // Turned down, and left out: both belong nowhere.
        XCTAssertEqual(chosen?[12], .some(nil))
        XCTAssertEqual(chosen?[13], .some(nil))
        XCTAssertEqual(chosen?.count, 3)
        // A folder that wasn't offered is no folder.
        let unknown = FolderSuggester.parse(#"{"notes": [{"note": "N1", "folder": "F7"}]}"#, folders: folders, notes: candidates)
        XCTAssertEqual(unknown?[11], .some(nil))
        XCTAssertNil(FolderSuggester.parse("codex stub: agents are off", folders: folders, notes: candidates))
    }

    func testThePromptListsFoldersAndNotes() {
        let notes = (1...3).map { shared("h\($0)", space: "space", folder: "hobola") }
        var folders = FolderSuggester.folders(spaces: [space], notes: notes)
        folders[0].declined = ["Lunch plans"]
        let candidate = FolderSuggester.Candidate(
            label: "N1", threadId: 5, title: "Sync pill design", date: Date(), people: ["Archie", "Moulik"],
            body: "### Pill\n- Dashed outline")
        let prompt = FolderSuggester.prompt(folders: folders, notes: [candidate])
        XCTAssertTrue(prompt.contains("#### F1: Proletic / Hobola (3 notes)"))
        XCTAssertTrue(prompt.contains("The owner declined to move these here: \"Lunch plans\""))
        XCTAssertTrue(prompt.contains("#### N1: \"Sync pill design\""))
        XCTAssertTrue(prompt.contains("with Archie, Moulik"))
        XCTAssertTrue(prompt.contains("### Pill / - Dashed outline"))
    }
}
