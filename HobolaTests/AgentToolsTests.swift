import XCTest

@testable import Hobola

@MainActor
final class AgentToolsTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    private func profile(
        _ number: Int?, _ name: String?, isMe: Bool = false, mergedInto: UUID? = nil, discarded: Bool = false
    ) -> SpeakerProfile {
        var profile = SpeakerProfile(
            id: UUID(), number: number, name: name, isMe: isMe, centroid: [], speechSeconds: 60, firstSeen: start,
            lastSeen: start, mergedInto: mergedInto, voiceSeconds: 60)
        profile.isDiscarded = discarded ? true : nil
        return profile
    }

    // MARK: Catalog

    func testTheCatalogIsValidJSONWithUniqueNamesAndKnownRequiredArguments() throws {
        let catalog = AgentTools.catalog
        XCTAssertNoThrow(try JSONSerialization.data(withJSONObject: ["tools": catalog]))
        let names = catalog.compactMap { $0["name"] as? String }
        XCTAssertEqual(names.count, Set(names).count)
        for tool in catalog {
            let schema = try XCTUnwrap(tool["inputSchema"] as? [String: Any])
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
            let required = try XCTUnwrap(schema["required"] as? [String])
            XCTAssertTrue(Set(required).isSubset(of: properties.keys), "\(tool["name"] ?? "")")
            // The server adds `mac` to every Mac tool, for choosing between Macs.
            XCTAssertNil(properties["mac"])
        }
    }

    // MARK: Speakers

    func testSpeakersAreFoundByHandleNameFirstNameAndMe() throws {
        let jeffrey = profile(2, "Jeffrey Chen")
        let me = profile(1, "Moulik", isMe: true)
        let unnumbered = profile(nil, nil)
        let speakers = Dictionary(uniqueKeysWithValues: [jeffrey, me, unnumbered].map { ($0.id, $0) })
        XCTAssertEqual(try AgentTools.speaker("S2", in: speakers).id, jeffrey.id)
        XCTAssertEqual(try AgentTools.speaker("@s2", in: speakers).id, jeffrey.id)
        XCTAssertEqual(try AgentTools.speaker("jeffrey chen", in: speakers).id, jeffrey.id)
        XCTAssertEqual(try AgentTools.speaker("Jeff", in: speakers).id, jeffrey.id)
        XCTAssertEqual(try AgentTools.speaker("me", in: speakers).id, me.id)
        let handle = AgentTools.handle(unnumbered)
        XCTAssertTrue(handle.hasPrefix("U-"))
        XCTAssertEqual(try AgentTools.speaker(handle, in: speakers).id, unnumbered.id)
        XCTAssertThrowsError(try AgentTools.speaker("Priya", in: speakers))
    }

    func testTwoPeopleWithTheSameFirstNameNeedTheHandle() {
        let a = profile(2, "Sam Lee")
        let b = profile(3, "Sam Patel")
        let speakers = [a.id: a, b.id: b]
        XCTAssertThrowsError(try AgentTools.speaker("Sam", in: speakers)) { error in
            XCTAssertTrue("\(error)".contains("S2"))
            XCTAssertTrue("\(error)".contains("S3"))
        }
    }

    func testTwoVoicesWithTheSameFullNameNeedTheHandle() {
        let a = profile(2, "Jeffrey")
        let b = profile(9, "Jeffrey")
        XCTAssertThrowsError(try AgentTools.speaker("Jeffrey", in: [a.id: a, b.id: b])) { error in
            XCTAssertTrue("\(error)".contains("S2"))
            XCTAssertTrue("\(error)".contains("S9"))
        }
    }

    func testUnnumberedHandlesThatTwoVoicesShareNeedTheFullID() throws {
        var a = profile(nil, nil)
        var b = profile(nil, nil)
        a = SpeakerProfile(
            id: UUID(uuidString: "3F2A0000-0000-0000-0000-000000000001")!, number: nil, name: nil, isMe: false, centroid: [],
            speechSeconds: 1, firstSeen: start, lastSeen: start, mergedInto: nil, voiceSeconds: 1)
        b = SpeakerProfile(
            id: UUID(uuidString: "3F2A0000-0000-0000-0000-000000000002")!, number: nil, name: nil, isMe: false, centroid: [],
            speechSeconds: 1, firstSeen: start, lastSeen: start, mergedInto: nil, voiceSeconds: 1)
        let speakers = [a.id: a, b.id: b]
        XCTAssertThrowsError(try AgentTools.speaker("U-3f2a", in: speakers))
        XCTAssertEqual(try AgentTools.speaker(b.id.uuidString.lowercased(), in: speakers).id, b.id)
    }

    func testAMergedVoiceLeadsToWhereItWent() throws {
        let kept = profile(2, "Jeffrey")
        let merged = profile(7, nil, mergedInto: kept.id)
        let speakers = [kept.id: kept, merged.id: merged]
        XCTAssertEqual(try AgentTools.speaker("S7", in: speakers).id, kept.id)
    }

    func testADiscardedVoiceIsOnlyFoundToBringItBack() throws {
        let music = profile(5, "Radio", discarded: true)
        let speakers = [music.id: music]
        XCTAssertThrowsError(try AgentTools.speaker("S5", in: speakers))
        XCTAssertEqual(try AgentTools.speaker("S5", in: speakers, includeDiscarded: true).id, music.id)
    }

    // MARK: Notes and lines

    private func segment(at offset: TimeInterval, _ turns: [(SpeakerProfile, String)]) -> TranscriptSegment {
        var at: TimeInterval = 0
        let speakerTurns = turns.map { speaker, text in
            defer { at += 2 }
            return SpeakerTurn(speakerId: speaker.id, start: at, end: at + 2, text: text)
        }
        return TranscriptSegment(
            id: UUID(), start: start.addingTimeInterval(offset), end: start.addingTimeInterval(offset + at),
            text: turns.map(\.1).joined(separator: " "), confidence: 1, audioFile: "", turns: speakerTurns)
    }

    private func topic(_ id: Int, continues: Int? = nil) -> Topic {
        Topic(
            id: id, title: "Deck \(id)", description: "", continues: continues, isClosed: true, firstLineAt: start,
            lastLineAt: start, createdAt: start, updatedAt: start)
    }

    private func library(_ speakers: [SpeakerProfile]) -> (Library, [TranscriptSegment]) {
        let (jeffrey, me) = (speakers[0], speakers[1])
        // Two conversations an hour apart, the first with two speakers in one utterance.
        let segments = [
            segment(at: 0, [(jeffrey, "Shall we cut the deck?"), (me, "Yes, to ten slides.")]),
            segment(at: 10, [(jeffrey, "I'll send it tonight.")]),
            segment(at: 3600, [(me, "Sent the deck.")]),
            segment(at: 90_000, [(jeffrey, "Back to the deck.")]),
        ]
        let byId = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, $0) })
        let library = Library(
            segments: segments, topics: [topic(4), topic(9, continues: 4)], notes: [:],
            assignments: [
                segments[0].id: TopicAssignment(kind: .topic, topic: 4),
                segments[1].id: TopicAssignment(kind: .topic, topic: 4),
                segments[2].id: TopicAssignment(kind: .topic, topic: 4),
                segments[3].id: TopicAssignment(kind: .topic, topic: 9),
            ],
            isListening: false, now: start.addingTimeInterval(200_000), speaker: { $0.flatMap { byId[$0] } })
        return (library, segments)
    }

    func testNotesAreFoundByTheirMacIDLinkOrServerID() throws {
        let (library, _) = library([profile(2, "Jeffrey"), profile(1, "Moulik", isMe: true)])
        let published = [4: "0a1b2c3d-4e5f-6789-abcd-ef0123456789"]
        for text in ["T4", "t4", "4", "hobola://note/4", "W-0a1b2c3d", "0a1b2c3d-4e5f-6789-abcd-ef0123456789",
            "https://notes.proletic.co/notes/0a1b2c3d-4e5f-6789-abcd-ef0123456789"]
        {
            XCTAssertEqual(try AgentTools.thread(text, in: library, published: published).id, 4, text)
        }
        // A topic that continues another is a note of its own.
        XCTAssertEqual(try AgentTools.thread("T9", in: library, published: published).id, 9)
        XCTAssertThrowsError(try AgentTools.thread("T12", in: library, published: published))
        XCTAssertThrowsError(try AgentTools.thread("W-ffff", in: library, published: published))
    }

    func testTheTranscriptNumbersEveryTurnAndGroupsConversations() throws {
        let (library, _) = library([profile(2, "Jeffrey"), profile(1, "Moulik", isMe: true)])
        let thread = try XCTUnwrap(library.thread(4))
        let text = AgentTools.transcript(thread, from: nil, to: nil)
        XCTAssertTrue(text.hasPrefix("# T4 "))
        XCTAssertTrue(text.contains("4 lines"))
        XCTAssertTrue(text.contains("## C1 "))
        XCTAssertTrue(text.contains("## C2 "))
        XCTAssertTrue(text.contains("[S2 Jeffrey] Shall we cut the deck?"))
        XCTAssertTrue(text.contains("[S1 Moulik (me)] Yes, to ten slides."))
        let labels = text.split(separator: "\n").filter { $0.hasPrefix("L") }.map { $0.split(separator: " ")[0] }
        XCTAssertEqual(labels, ["L1", "L2", "L3", "L4"])
        // Lines line up with thread.lines, which the line tools index.
        XCTAssertEqual(thread.lines[1].text, "Yes, to ten slides.")

        let part = AgentTools.transcript(thread, from: 3, to: 4)
        XCTAssertFalse(part.contains("L1 "))
        XCTAssertTrue(part.contains("L3 "))
        XCTAssertTrue(part.contains("L4 "))

        let capped = AgentTools.transcript(thread, from: nil, to: nil, shownLimit: 2)
        XCTAssertTrue(capped.contains("from: L3"))
        XCTAssertFalse(capped.contains("L3 "))
    }

    func testASpeakersRecentLinesIncludeShortOnesNewestFirst() throws {
        let jeffrey = profile(2, "Jeffrey")
        let (library, _) = library([jeffrey, profile(1, "Moulik", isMe: true)])
        let lines = AgentTools.recentLines(of: jeffrey.id, in: library, limit: 2)
        XCTAssertEqual(lines.map(\.line.text), ["Back to the deck.", "I'll send it tonight."])
        XCTAssertEqual(lines.map(\.note), ["T9", "T4"])
        XCTAssertEqual(lines.map(\.label), [1, 3])
    }

    func testExtremeNumbersAreRefusedInsteadOfCrashing() throws {
        for value in ["-9223372036854775808", "9223372036854775807", Double.infinity, -1e300] as [Any] {
            XCTAssertThrowsError(try AgentTools.int(value, key: "line"))
        }
        XCTAssertEqual(try AgentTools.int("L12", key: "line"), 12)
        XCTAssertEqual(try AgentTools.int(NSNumber(value: 3), key: "line"), 3)
        XCTAssertNil(try AgentTools.int(nil, key: "line"))
    }

    // MARK: Spaces and folders

    private let spaces = [
        ServerSpace(
            id: "proletic", name: "Proletic", role: "owner", noteCount: 2,
            folders: [
                ServerFolder(id: "meetings", name: "Team meetings", parentId: nil, restricted: nil, noteCount: 4),
                ServerFolder(id: "weekly", name: "Weekly", parentId: "meetings", restricted: true, noteCount: 1),
                ServerFolder(id: "hiring", name: "Hiring", parentId: nil, restricted: nil, noteCount: 0),
            ]),
        ServerSpace(
            id: "home", name: "Home", role: "member", noteCount: 0,
            folders: [ServerFolder(id: "home-weekly", name: "Weekly", parentId: nil, restricted: nil, noteCount: 1)]),
    ]

    private func destination(space: String? = nil, folder: String? = nil, newFolder: String? = nil) throws
        -> AgentTools.Destination
    {
        try AgentTools.destination(space: space, folder: folder, newFolder: newFolder, in: spaces)
    }

    func testFoldersAreFoundByPathUniqueNameOrID() throws {
        let meetings = AgentTools.Destination.folder(spaceId: "proletic", folderId: "meetings")
        XCTAssertEqual(try destination(folder: "Proletic / Team meetings"), meetings)
        XCTAssertEqual(try destination(folder: "team meetings"), meetings)
        XCTAssertEqual(try destination(space: "proletic", folder: "Team meetings"), meetings)
        XCTAssertEqual(try destination(folder: "meetings"), meetings)
        XCTAssertEqual(try destination(folder: "Team meetings/Weekly"), .folder(spaceId: "proletic", folderId: "weekly"))
        // Two spaces have a Weekly: the space or the path tells them apart.
        XCTAssertThrowsError(try destination(folder: "Weekly"))
        XCTAssertEqual(try destination(space: "Home", folder: "Weekly"), .folder(spaceId: "home", folderId: "home-weekly"))
        XCTAssertThrowsError(try destination(space: "Home", folder: "Team meetings"))
        XCTAssertThrowsError(try destination(folder: "Design"))
    }

    func testASpaceAloneIsItsTopAndMyNotesIsOnlyTheOwner() throws {
        XCTAssertEqual(try destination(space: "Proletic"), .folder(spaceId: "proletic", folderId: nil))
        XCTAssertEqual(try destination(space: "home"), .folder(spaceId: "home", folderId: nil))
        XCTAssertEqual(try destination(space: "My notes"), .myNotes)
        XCTAssertThrowsError(try destination(space: "My notes", folder: "Hiring"))
        XCTAssertThrowsError(try destination(space: "Acme"))
        XCTAssertThrowsError(try destination())
    }

    func testANewFolderIsMadeOnlyWhenThereIsntOneWithThatName() throws {
        XCTAssertEqual(
            try destination(space: "Proletic", newFolder: "Investors"),
            .newFolder(spaceId: "proletic", parentId: nil, name: "Investors"))
        XCTAssertEqual(
            try destination(folder: "Team meetings", newFolder: "Standups"),
            .newFolder(spaceId: "proletic", parentId: "meetings", name: "Standups"))
        XCTAssertEqual(try destination(space: "Proletic", newFolder: "hiring"), .folder(spaceId: "proletic", folderId: "hiring"))
        // With several spaces, a new folder needs to be told which.
        XCTAssertThrowsError(try destination(newFolder: "Investors"))
        XCTAssertEqual(
            try AgentTools.destination(space: nil, folder: nil, newFolder: "Investors", in: [spaces[1]]),
            .newFolder(spaceId: "home", parentId: nil, name: "Investors"))
        XCTAssertThrowsError(try AgentTools.destination(space: nil, folder: nil, newFolder: "Investors", in: []))
        // Two folders with the name already: the agent has to choose one.
        let twice = ServerSpace(
            id: "s", name: "S", role: "owner", noteCount: 0,
            folders: [
                ServerFolder(id: "a", name: "Hiring", parentId: nil, restricted: nil, noteCount: 0),
                ServerFolder(id: "b", name: "Hiring", parentId: nil, restricted: nil, noteCount: 0),
            ])
        XCTAssertThrowsError(try AgentTools.destination(space: "S", folder: nil, newFolder: "Hiring", in: [twice]))
    }

    func testSpacesAreListedWithTheirFolderTrees() {
        let text = AgentTools.describe(spaces)
        XCTAssertTrue(text.contains("## Proletic · id proletic · you own it · 2 notes at the top"), text)
        XCTAssertTrue(text.contains("\n- Team meetings · id meetings · 4 notes\n  - Weekly · id weekly · 1 note · only some members see it"), text)
        XCTAssertTrue(text.contains("## Home · id home · you're a member"), text)
        XCTAssertTrue(AgentTools.describe([]).contains("No spaces yet"))
    }

    // MARK: The command's arguments

    func testCommandArgumentsReadAsKeyValuesOrJSON() throws {
        let pairs = try HobolaCLI.toolArguments(["source=S7", "into=Jeffrey Chen", "lines=5", "is_me=false"])
        XCTAssertEqual(pairs["source"] as? String, "S7")
        XCTAssertEqual(pairs["into"] as? String, "Jeffrey Chen")
        XCTAssertEqual(pairs["lines"] as? Int, 5)
        XCTAssertEqual(pairs["is_me"] as? Bool, false)
        let json = try HobolaCLI.toolArguments([#"{"note": "T4", "line": "L2"}"#])
        XCTAssertEqual(json["note"] as? String, "T4")
        XCTAssertThrowsError(try HobolaCLI.toolArguments(["S7"]))
    }
}
