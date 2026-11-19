import Foundation

/// What agents can do on this Mac: read its notes, transcripts and speakers,
/// and change them the way the owner would in the app. The notes server
/// lists these tools to connected apps such as Claude and relays their calls
/// here (`AgentRelay`), and the `hobola` command calls them through
/// `AgentSocket`. Each change goes through the same code as the app's own
/// buttons, so speaker changes land in Undo, and each is logged in
/// `AgentActivity`.
@MainActor
enum AgentTools {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    struct Call {
        /// Whether the call changed anything, so a no-op isn't logged as a change.
        final class Outcome {
            var changed = true
            /// What the activity log keeps instead of the reply, when the
            /// reply holds what was said or a deleted note's title, which the
            /// log mustn't keep after the owner forgets or deletes it.
            var logged: String?
        }

        let arguments: [String: Any]
        /// The connected app, such as "Claude", or "hobola" for the command.
        let app: String
        let model: AppModel
        let outcome = Outcome()

        /// Says nothing changed, and returns what to tell the agent.
        func unchanged(_ text: String) -> String {
            outcome.changed = false
            return text
        }

        func string(_ key: String) throws -> String {
            guard let value = optionalString(key), !value.isEmpty else { throw Failure("`\(key)` is required.") }
            return value
        }

        func optionalString(_ key: String) -> String? {
            switch arguments[key] {
            case let text as String: text.trimmingCharacters(in: .whitespacesAndNewlines)
            case let number as NSNumber: number.stringValue
            default: nil
            }
        }

        func bool(_ key: String, default value: Bool) -> Bool {
            switch arguments[key] {
            case let flag as Bool: flag
            case let number as NSNumber: number.boolValue
            case let text as String: ["true", "yes", "1"].contains(text.lowercased())
            default: value
            }
        }

        func int(_ key: String) throws -> Int? { try AgentTools.int(arguments[key], key: key) }
    }

    /// A whole number, kept to a sane range so no tool does arithmetic on extremes.
    nonisolated static func int(_ value: Any?, key: String) throws -> Int? {
        let number: Int
        switch value {
        case nil, is NSNull: return nil
        case let value as NSNumber:
            let double = value.doubleValue
            guard double.isFinite, abs(double) <= 1_000_000_000 else { throw Failure("`\(key)` is out of range.") }
            number = Int(double)
        case let text as String:
            guard let value = Int(text.trimmingCharacters(in: CharacterSet(charactersIn: "LlCc "))) else {
                throw Failure("`\(key)` takes a number.")
            }
            number = value
        default: throw Failure("`\(key)` takes a number.")
        }
        // A range check: abs(Int.min) would trap.
        guard (-1_000_000_000...1_000_000_000).contains(number) else { throw Failure("`\(key)` is out of range.") }
        return number
    }

    struct Tool {
        let name: String
        let title: String
        let description: String
        /// JSON Schema properties by name.
        var properties: [String: [String: Any]] = [:]
        var required: [String] = []
        var readOnly = false
        var destructive = false
        let run: (Call) async throws -> String

        var schema: [String: Any] {
            [
                "name": name,
                "title": title,
                "description": description,
                "inputSchema": [
                    "type": "object",
                    "properties": properties,
                    "required": required,
                    "additionalProperties": false,
                ] as [String: Any],
                "annotations": [
                    "title": title,
                    "readOnlyHint": readOnly,
                    "destructiveHint": destructive,
                    "openWorldHint": false,
                ] as [String: Any],
            ]
        }
    }

    static func tool(named name: String) -> Tool? { all.first { $0.name == name } }

    /// The catalog the notes server lists, as JSON.
    static var catalog: [[String: Any]] { all.map(\.schema) }

    /// Runs a tool. A failure comes back as text for the agent to read.
    static func call(_ name: String, arguments: [String: Any], app: String, model: AppModel) async -> (
        text: String, isError: Bool
    ) {
        guard let tool = tool(named: name) else {
            return ("There's no tool \"\(name)\" on this Mac. This Mac's Hobola may be older or newer than the list you have.", true)
        }
        guard model.hasLoaded else { return ("Hobola is still starting on this Mac. Try again in a moment.", true) }
        do {
            let call = Call(arguments: arguments, app: app, model: model)
            let text = try await tool.run(call)
            if !tool.readOnly, call.outcome.changed {
                model.agentActivity.add(app: app, tool: name, text: call.outcome.logged ?? text)
            }
            return (text, false)
        } catch {
            return ("\(error)", true)
        }
    }

    // MARK: - Arguments

    private static let note: [String: Any] = [
        "type": "string",
        "description":
            "The note on this Mac: T42 (from list_topics, or \"On your Mac: T42\" in get_note), a hobola://note/42 link, the server note's ID, or \"unsorted\" for speech not sorted into a note yet.",
    ]
    private static let speaker: [String: Any] = [
        "type": "string",
        "description":
            "A voice: its handle like S2 or U-3f2a (from list_speakers or a transcript tag), its name, or \"me\".",
    ]
    private static let line: [String: Any] = [
        "type": "string", "description": "A line label from get_transcript_lines, like L12.",
    ]

    // MARK: - Tools

    static let all: [Tool] = [
        Tool(
            name: "list_topics",
            title: "List notes on this Mac",
            description:
                "Notes on this Mac, the ones talked in most recently first, with their T IDs, when, who talked and how many lines. Includes ones still going and speech not sorted yet. Use the T ID with the other Mac tools.",
            properties: [
                "limit": ["type": "integer", "description": "How many, 20 if not given."],
                "query": ["type": "string", "description": "Only notes whose title has these words."],
            ],
            readOnly: true,
            run: listTopics),
        Tool(
            name: "get_transcript_lines",
            title: "Read a note's transcript",
            description:
                "A note's transcript as this Mac has it, one line per speaker turn, labelled L1, L2… and grouped into conversations C1, C2…. Each line shows its speaker's handle and name. Use the labels to fix lines or give them to someone else.",
            properties: [
                "note": note,
                "from": ["type": "string", "description": "First line, like L10."],
                "to": ["type": "string", "description": "Last line, like L40."],
            ],
            required: ["note"],
            readOnly: true,
            run: transcript),
        Tool(
            name: "list_speakers",
            title: "List speakers",
            description:
                "Every voice Hobola knows on this Mac: handle, name, whether it's the owner (me), how much they've talked, when last heard, how many notes, and the notes account it's linked to. Unnamed voices have no name yet; voices without a number (U-…) haven't talked long enough to be kept.",
            properties: [
                "include_unnumbered": ["type": "boolean", "description": "Also list U-… voices. False if not given."],
                "include_discarded": ["type": "boolean", "description": "Also list voices discarded as not a person. False if not given."],
            ],
            readOnly: true,
            run: listSpeakers),
        Tool(
            name: "get_speaker",
            title: "Hear what a speaker said",
            description:
                "One voice in detail, with recent lines they said and where, to check who they are before naming or merging them.",
            properties: [
                "speaker": speaker,
                "lines": ["type": "integer", "description": "How many recent lines, 12 if not given."],
            ],
            required: ["speaker"],
            readOnly: true,
            run: getSpeaker),
        Tool(
            name: "rename_speaker",
            title: "Name a speaker",
            description: "Names a voice, or renames it. Every transcript and note shows the new name.",
            properties: ["speaker": speaker, "name": ["type": "string", "description": "The person's name."]],
            required: ["speaker", "name"],
            run: renameSpeaker),
        Tool(
            name: "set_me",
            title: "Mark a speaker as me",
            description: "Marks the voice that is the owner of this Mac, or unmarks it.",
            properties: ["speaker": speaker, "is_me": ["type": "boolean", "description": "False to unmark. True if not given."]],
            required: ["speaker"],
            run: setMe),
        Tool(
            name: "merge_speakers",
            title: "Merge two speakers",
            description:
                "Merges one voice into another when they're the same person, such as one person split by a different room. The source's lines become the destination's, and its voice signature improves matching. Undoable in the app.",
            properties: [
                "source": speaker.merging(["description": "The voice that goes away."]),
                "into": speaker.merging(["description": "The voice that stays."]),
            ],
            required: ["source", "into"],
            destructive: true,
            run: mergeSpeakers),
        Tool(
            name: "discard_speaker",
            title: "Discard a speaker",
            description:
                "Hides a voice that isn't a person worth knowing (music, a film, a stranger), or brings one back. Its lines stay with no speaker.",
            properties: ["speaker": speaker, "discarded": ["type": "boolean", "description": "False to bring it back. True if not given."]],
            required: ["speaker"],
            run: discardSpeaker),
        Tool(
            name: "link_speaker",
            title: "Link a speaker to an account",
            description:
                "Links a voice to a notes account, so notes shared with them show them as themselves. Pass an empty member to unlink.",
            properties: [
                "speaker": speaker,
                "member": ["type": "string", "description": "The member's name or email, as list_spaces shows them. Empty unlinks."],
            ],
            required: ["speaker", "member"],
            run: linkSpeaker),
        Tool(
            name: "assign_line",
            title: "Give a line to a speaker",
            description:
                "Says who really said a transcript line, or gives it to a new voice. The line's audio also teaches that voice.",
            properties: [
                "note": note, "line": line,
                "speaker": speaker.merging(["description": "Who said it: a handle, name, \"me\", or \"new\" for a new voice."]),
            ],
            required: ["note", "line", "speaker"],
            run: assignLine),
        Tool(
            name: "correct_line",
            title: "Fix a misheard line",
            description: "Replaces the words of a transcript line the transcriber misheard.",
            properties: ["note": note, "line": line, "text": ["type": "string", "description": "What was really said."]],
            required: ["note", "line", "text"],
            run: correctLine),
        Tool(
            name: "rename_note",
            title: "Rename a note",
            description: "Gives a note a title. It's kept when the note is written again.",
            properties: ["note": note, "title": ["type": "string"]],
            required: ["note", "title"],
            run: renameNote),
        Tool(
            name: "list_spaces",
            title: "List spaces and folders",
            description:
                "The notes server's spaces this Mac's owner is in, each with its folders as a tree, their IDs and how many notes they hold. move_note files notes in them.",
            readOnly: true,
            run: listSpaces),
        Tool(
            name: "move_note",
            title: "Move a note to a folder",
            description:
                "Files a note from this Mac in a space, or a folder in it, which shares it with everyone who can see there. \"My notes\" takes it out of every space so only the owner sees it. The same as Move in the app.",
            properties: [
                "note": note,
                "space": [
                    "type": "string",
                    "description":
                        "The space's name or ID from list_spaces, or \"My notes\" for only the owner. Can be left out when `folder` names a single folder.",
                ],
                "folder": [
                    "type": "string",
                    "description":
                        "A folder by path (\"Proletic / Team meetings\" or \"Team meetings\"), by name when only one folder has it, or by ID. Leave out for the top of the space.",
                ],
                "new_folder": [
                    "type": "string",
                    "description":
                        "Makes a folder with this name and files the note in it: inside `folder` if given, else at the top of the space. A folder already there with that name is used instead.",
                ],
            ],
            required: ["note"],
            run: moveNote),
        Tool(
            name: "delete_note",
            title: "Delete a note",
            description:
                "Deletes a note with everything it was written from: its lines, their audio, a call's recordings and the shared copy. Can't be undone.",
            properties: ["note": note],
            required: ["note"],
            destructive: true,
            run: deleteNote),
        Tool(
            name: "move_conversation",
            title: "Move a conversation",
            description:
                "Moves one finished conversation (C2 in get_transcript_lines) to another note, or to a new note of its own, and has both notes written again. A note left empty goes.",
            properties: [
                "note": note,
                "conversation": ["type": "string", "description": "The conversation, like C2."],
                "to": ["type": "string", "description": "The note to move it to, like T12, or \"new\"."],
            ],
            required: ["note", "conversation", "to"],
            run: moveConversation),
        Tool(
            name: "recheck_speakers",
            title: "Recheck speakers",
            description:
                "Runs speaker detection again over every recording, after merges or renames. Lines given a speaker by hand keep it. Takes a while; it runs in the background.",
            run: recheckSpeakers),
        Tool(
            name: "write_notes_now",
            title: "Write notes now",
            description: "Sorts new speech into notes and writes the notes that are due now, instead of at the next check.",
            run: { call in
                call.model.checkForNotesNow()
                return "Checking for notes to sort and write now."
            }),
        Tool(
            name: "pause_listening",
            title: "Pause or resume listening",
            description: "Pauses listening on this Mac for a while, or resumes it.",
            properties: [
                "paused": ["type": "boolean", "description": "False to resume."],
                "for": ["type": "string", "enum": ["30m", "1h", "tomorrow", "until_resumed"], "description": "How long, until resumed if not given."],
            ],
            required: ["paused"],
            run: pauseListening),
        Tool(
            name: "forget_recent",
            title: "Forget the last few minutes",
            description:
                "Deletes everything heard in the last few minutes on this Mac, as if it was never recorded. Can't be undone.",
            properties: ["minutes": ["type": "integer", "description": "How many minutes back, up to 60."]],
            required: ["minutes"],
            destructive: true,
            run: forgetRecent),
        Tool(
            name: "undo_agent_change",
            title: "Undo the last speaker change",
            description:
                "Takes back the last speaker change (name, merge, me, discard) when an agent made it, the same as Undo in the app.",
            run: undoAgentChange),
    ]

    // MARK: - Reading

    private static func listTopics(_ call: Call) async throws -> String {
        let library = await call.model.currentLibrary()
        let limit = max(try call.int("limit") ?? 20, 1)
        let words = call.optionalString("query")?.lowercased().split(separator: " ") ?? []
        let threads = library.threads.filter { thread in
            let title = thread.title.lowercased()
            return words.allSatisfy { title.contains($0) }
        }
        guard !threads.isEmpty else { return words.isEmpty ? "No notes on this Mac yet." : "No note titles match." }
        var out = threads.prefix(limit).map { thread in
            let lines = thread.lines.count
            var parts = [
                "\(id(thread)) \"\(thread.title)\"", NotesCLI.span(thread.start, thread.lastTalked),
                names(thread), "\(lines) line\(lines == 1 ? "" : "s")",
            ]
            if thread.isLive { parts.append("still going") } else if thread.parts.last?.note == nil, !thread.isUnsorted {
                parts.append("no note yet")
            }
            return parts.joined(separator: " · ")
        }.joined(separator: "\n")
        if threads.count > limit { out += "\n(\(threads.count - limit) more)" }
        return out
    }

    private static func transcript(_ call: Call) async throws -> String {
        let library = await call.model.currentLibrary()
        let thread = try thread(call.string("note"), call.model, library)
        return transcript(thread, from: try call.int("from"), to: try call.int("to"))
    }

    nonisolated static func transcript(_ thread: Library.Thread, from: Int?, to: Int?, shownLimit: Int = 400) -> String {
        let all = thread.lines
        let from = from ?? 1
        let to = min(to ?? all.count, all.count)
        var out = "# \(id(thread)) \"\(thread.title)\" · \(all.count) line\(all.count == 1 ? "" : "s")\n"
        guard from <= to, from >= 1 else { return out + "No lines in that range." }
        var number = 0
        var shown = 0
        for (index, conversation) in thread.conversations.enumerated() {
            let first = number + 1
            number += conversation.lines.count
            guard number >= from, first <= to else { continue }
            out += "\n## C\(index + 1) · \(NotesCLI.span(conversation.start, conversation.end))\(conversation.isLive ? " · still going" : "")\n"
            for (offset, line) in conversation.lines.enumerated() {
                let label = first + offset
                guard label >= from, label <= to else { continue }
                if shown == shownLimit {
                    out += "(Stopped at \(shownLimit) lines. Ask again with from: L\(label).)\n"
                    return out
                }
                shown += 1
                let time = TranscriptText.clock.string(from: line.start)
                out += "L\(label) \(time) \(line.isAside ? "(aside) " : "")\(tag(line.speaker)) \(line.text)\n"
            }
        }
        return out
    }

    private static func listSpeakers(_ call: Call) async throws -> String {
        let model = call.model
        let library = await model.currentLibrary()
        let unnumbered = call.bool("include_unnumbered", default: false)
        let discarded = call.bool("include_discarded", default: false)
        let profiles = model.speakers.values
            .filter { $0.mergedInto == nil && (unnumbered || $0.number != nil) && (discarded || !$0.discarded) }
            .sorted { $0.lastSeen > $1.lastSeen }
        guard !profiles.isEmpty else { return "Hobola hasn't kept any voices yet." }
        return profiles.map { describe($0, library.people[$0.id], model) }.joined(separator: "\n")
    }

    private static func getSpeaker(_ call: Call) async throws -> String {
        let model = call.model
        let library = await model.currentLibrary()
        let profile = try speaker(call.string("speaker"), model)
        let count = max(try call.int("lines") ?? 12, 1)
        var out = describe(profile, library.people[profile.id], model) + "\n"
        let lines = recentLines(of: profile.id, in: library, limit: count)
        guard !lines.isEmpty else { return out + "\nNo lines of theirs are in a note." }
        out += "\nRecent lines:\n"
        for (note, label, line) in lines {
            let time = line.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
            out += "\(note) L\(label) · \(time): \(line.text)\n"
        }
        return out
    }

    // MARK: - Speakers

    private static func renameSpeaker(_ call: Call) async throws -> String {
        let profile = try speaker(call.string("speaker"), call.model)
        let name = try call.string("name")
        let wasNamed = profile.name != nil
        let changed = await call.model.performEdit(
            .rename(profile.id, to: name, contactId: nil), name: wasNamed ? "Rename" : "Name",
            line: wasNamed ? "Renamed to \(name)" : "Named \(name)", app: call.app)
        return changed ? "\(handle(profile)) is now \(name)." : call.unchanged("\(handle(profile)) is already called \(name).")
    }

    private static func setMe(_ call: Call) async throws -> String {
        let profile = try speaker(call.string("speaker"), call.model)
        let isMe = call.bool("is_me", default: true)
        let changed = await call.model.performEdit(
            .setMe(profile.id, isMe), name: isMe ? "Mark as Me" : "Not Me", line: isMe ? "Marked as you" : nil, app: call.app)
        let who = "\(handle(profile)) \(profile.displayName)"
        guard changed else { return call.unchanged("Nothing changed: \(who) \(isMe ? "is already" : "isn't") marked as me.") }
        return isMe ? "\(who) is marked as me." : "\(who) is no longer marked as me."
    }

    private static func mergeSpeakers(_ call: Call) async throws -> String {
        let source = try speaker(call.string("source"), call.model)
        let destination = try speaker(call.string("into"), call.model)
        guard source.id != destination.id else { throw Failure("Those are the same voice.") }
        let line = "Merged \(source.displayName) into \(destination.displayName)"
        let changed = await call.model.performEdit(
            .merge(source.id, into: destination.id), name: "Merge", line: line, app: call.app)
        guard changed else { throw Failure("Couldn't merge them.") }
        return "Merged \(handle(source)) \(source.displayName) into \(handle(destination)) \(destination.displayName). undo_agent_change takes it back."
    }

    private static func discardSpeaker(_ call: Call) async throws -> String {
        let profile = try speaker(call.string("speaker"), call.model, includeDiscarded: true)
        let discard = call.bool("discarded", default: true)
        let changed = await call.model.performEdit(
            .setDiscarded(profile.id, discard), name: discard ? "Discard" : "Restore",
            line: discard ? "Discarded \(profile.displayName)" : nil, app: call.app)
        let who = "\(handle(profile)) \(profile.displayName)"
        guard changed else { return call.unchanged("Nothing changed: \(who) is already \(discard ? "discarded" : "kept").") }
        return discard ? "Discarded \(who)." : "Brought back \(who)."
    }

    private static func linkSpeaker(_ call: Call) async throws -> String {
        let model = call.model
        let profile = try speaker(call.string("speaker"), model)
        let query = call.optionalString("member") ?? ""
        guard !query.isEmpty else {
            await model.linkMemberNow(profile.id, to: nil)
            return "Unlinked \(handle(profile)) \(profile.displayName) from their account."
        }
        let members = model.sharing.me?.members ?? []
        guard !members.isEmpty else { throw Failure("This Mac isn't signed in to the notes server, or has no members yet.") }
        let lowered = query.lowercased()
        var matches = members.filter { $0.email.lowercased() == lowered || $0.id == query || $0.displayName.lowercased() == lowered }
        if matches.isEmpty {
            matches = members.filter { member in
                member.displayName.lowercased().split(separator: " ").contains { $0.hasPrefix(lowered) }
                    || member.email.lowercased().hasPrefix(lowered)
            }
        }
        guard matches.count == 1, let member = matches.first else {
            throw Failure(
                matches.isEmpty
                    ? "No member matches \"\(query)\". Members: \(members.map { "\($0.displayName) <\($0.email)>" }.joined(separator: ", "))."
                    : "\"\(query)\" could be \(matches.map { "\($0.displayName) <\($0.email)>" }.joined(separator: " or ")).")
        }
        await model.linkMemberNow(profile.id, to: member.id)
        return "Linked \(handle(profile)) \(profile.displayName) to \(member.displayName) <\(member.email)>."
    }

    // MARK: - Lines and notes

    private static func assignLine(_ call: Call) async throws -> String {
        let model = call.model
        let library = await model.currentLibrary()
        let thread = try thread(call.string("note"), model, library)
        let (label, line) = try line(call, in: thread)
        let who = try call.string("speaker")
        let target = who.lowercased() == "new" ? nil : try speaker(who, model)
        guard let given = await model.assignNow(segmentId: line.segmentId, turnIndex: line.turnIndex, to: target?.id) else {
            throw Failure("That line is gone.")
        }
        let profile = model.speaker(for: given)
        return "L\(label) of \(id(thread)) is now \(profile.map { "\(handle($0)) \($0.displayName)" } ?? "a new voice")."
    }

    private static func correctLine(_ call: Call) async throws -> String {
        let model = call.model
        let library = await model.currentLibrary()
        let thread = try thread(call.string("note"), model, library)
        let (label, line) = try line(call, in: thread)
        let text = try call.string("text")
        model.correctLine(line.segmentId, turnIndex: line.turnIndex, to: text)
        call.outcome.logged = "Fixed L\(label) of \(id(thread))."
        return "L\(label) of \(id(thread)) now reads: \(text)"
    }

    private static func renameNote(_ call: Call) async throws -> String {
        let model = call.model
        let thread = try thread(call.string("note"), model, await model.currentLibrary())
        guard !thread.isUnsorted else { throw Failure("Speech not sorted yet has no title to change.") }
        let title = try call.string("title")
        guard await model.renameNoteNow(thread.id, to: title) else {
            if thread.title == title { return call.unchanged("\(id(thread)) is already called \"\(title)\".") }
            throw Failure("Couldn't rename \(id(thread)).")
        }
        return "\(id(thread)) is now \"\(title)\"."
    }

    private static func deleteNote(_ call: Call) async throws -> String {
        let model = call.model
        let thread = try thread(call.string("note"), model, await model.currentLibrary())
        guard !thread.isUnsorted else { throw Failure("Speech not sorted yet can't be deleted as a note. Use forget_recent for the last hour.") }
        guard await model.deleteNoteNow(thread.id) else { throw Failure("Couldn't delete \(id(thread)).") }
        call.outcome.logged = "Deleted \(id(thread))."
        return "Deleted \(id(thread)) \"\(thread.title)\" and everything it was written from."
    }

    // MARK: - Spaces and folders

    /// The spaces as the server has them now, so a folder just made on the web counts.
    private static func spaces(_ call: Call) async throws -> [ServerSpace] {
        let sharing = call.model.sharing
        guard sharing.isSignedIn, sharing.server != nil else {
            throw Failure(
                "Hobola isn't signed in to the notes server on this Mac, so its notes are only in My notes. The owner signs in from Hobola's settings.")
        }
        if let failure = await sharing.reloadSpaces() {
            throw Failure("Couldn't get the spaces from the notes server: \(failure)")
        }
        guard let me = sharing.me else { throw Failure("Couldn't get the spaces from the notes server. Try again in a moment.") }
        return me.spaces
    }

    private static func listSpaces(_ call: Call) async throws -> String {
        describe(try await spaces(call))
    }

    nonisolated static func describe(_ spaces: [ServerSpace]) -> String {
        func count(_ number: Int?, _ suffix: String = "") -> String {
            guard let number else { return "" }
            return " · \(number) note\(number == 1 ? "" : "s")\(suffix)"
        }
        var out = ["My notes · only you see them, except through share links"]
        guard !spaces.isEmpty else { return out[0] + "\n\nNo spaces yet. Notes stay in My notes until a space is made on the web." }
        for space in spaces {
            out.append("")
            out.append(
                "## \(space.name) · id \(space.id) · \(space.role == "owner" ? "you own it" : "you're a member")\(count(space.noteCount, " at the top"))")
            guard !space.folders.isEmpty else {
                out.append("No folders")
                continue
            }
            func walk(_ parentId: String?, depth: Int) {
                for folder in space.children(of: parentId) {
                    let restricted = folder.restricted == true ? " · only some members see it" : ""
                    out.append(
                        "\(String(repeating: "  ", count: depth))- \(folder.name) · id \(folder.id)\(count(folder.noteCount))\(restricted)")
                    if depth < 32 { walk(folder.id, depth: depth + 1) }
                }
            }
            walk(nil, depth: 0)
        }
        return out.joined(separator: "\n")
    }

    private static func moveNote(_ call: Call) async throws -> String {
        let model = call.model
        let thread = try thread(call.string("note"), model, await model.currentLibrary())
        guard !thread.isUnsorted else { throw Failure("Speech not sorted yet isn't a note to file. Try again once it's sorted.") }
        let spaces = try await spaces(call)
        let place = try destination(
            space: call.optionalString("space"), folder: call.optionalString("folder"),
            newFolder: call.optionalString("new_folder"), in: spaces)
        let sharing = model.sharing
        let entry = sharing.published[thread.id]
        let name = "\(id(thread)) \"\(thread.title)\""
        func failed(_ failure: String?) throws {
            if let failure { throw Failure("Couldn't move \(name): \(failure)") }
        }
        // The move is sent even when this Mac thinks the note is there
        // already, since it may have been moved on the web since the last
        // sync. A note never sent to the server can only be in My notes.
        switch place {
        case .myNotes:
            guard entry != nil else { return call.unchanged("\(name) is already in My notes.") }
            try failed(await sharing.move(thread, to: nil, folderId: nil))
            call.outcome.logged = "Moved \(id(thread)) to My notes."
            return "Moved \(name) to My notes. Only the owner sees it now, except through share links."
        case let .folder(spaceId, folderId):
            let path = spaces.first { $0.id == spaceId }?.path(to: folderId) ?? spaceId
            try failed(await sharing.move(thread, to: spaceId, folderId: folderId))
            call.outcome.logged = "Moved \(id(thread)) to \(path)."
            return "Moved \(name) to \(path). Everyone who can see there can read it."
        case let .newFolder(spaceId, parentId, folder):
            let path = (spaces.first { $0.id == spaceId }?.path(to: parentId) ?? spaceId) + " / " + folder
            try failed(await sharing.moveToNewFolder(thread, spaceId: spaceId, parentId: parentId, name: folder))
            call.outcome.logged = "Made the folder \(path) and moved \(id(thread)) into it."
            return "Made the folder \(path) and moved \(name) into it. Everyone who can see there can read it."
        }
    }

    enum Destination: Equatable {
        case myNotes
        /// A space, at the top with a nil folder.
        case folder(spaceId: String, folderId: String?)
        case newFolder(spaceId: String, parentId: String?, name: String)
    }

    /// Where move_note's arguments point: a space by name or ID, a folder by
    /// ID, path or unique name, and a folder to make if it isn't there yet.
    nonisolated static func destination(
        space: String?, folder: String?, newFolder: String?, in spaces: [ServerSpace]
    ) throws -> Destination {
        func given(_ text: String?) -> String? {
            guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
            return text
        }
        let (space, folder, newFolder) = (given(space), given(folder), given(newFolder))
        if let space, ["my notes", "mynotes", "mine", "private"].contains(space.lowercased()) {
            guard folder == nil, newFolder == nil else { throw Failure("My notes has no folders. Choose a space for the folder.") }
            return .myNotes
        }
        let chosen = try space.map { try findSpace($0, in: spaces) }
        let parent = try folder.map { try findFolder($0, within: chosen, in: spaces) }
        if let newFolder {
            guard let home = parent?.space ?? chosen ?? (spaces.count == 1 ? spaces.first : nil) else {
                throw Failure(spaces.isEmpty ? noSpaces : "Which space should the new folder go in? Pass `space` too.")
            }
            let parentId = parent?.folder.id
            let existing = home.children(of: parentId).filter { $0.name.lowercased() == newFolder.lowercased() }
            if existing.count > 1 {
                let listed = existing.map { "\(home.path(to: $0.id)) (id \($0.id))" }
                throw Failure("Several folders there are called \(newFolder): \(listed.joined(separator: "; ")). Pass one's ID as `folder`.")
            }
            if let existing = existing.first { return .folder(spaceId: home.id, folderId: existing.id) }
            return .newFolder(spaceId: home.id, parentId: parentId, name: newFolder)
        }
        if let parent { return .folder(spaceId: parent.space.id, folderId: parent.folder.id) }
        guard let chosen else {
            throw Failure("Pass `space`, `folder` or both, as list_spaces shows them, or space \"My notes\" for only the owner.")
        }
        return .folder(spaceId: chosen.id, folderId: nil)
    }

    private nonisolated static let noSpaces = "The owner isn't in any spaces yet, so notes can only be in My notes."

    private nonisolated static func findSpace(_ text: String, in spaces: [ServerSpace]) throws -> ServerSpace {
        if let space = spaces.first(where: { $0.id == text }) { return space }
        let named = spaces.filter { $0.name.lowercased() == text.lowercased() }
        if named.count == 1 { return named[0] }
        if named.count > 1 {
            throw Failure("Several spaces are called \(text). Use the ID: \(named.map(\.id).joined(separator: ", ")).")
        }
        guard !spaces.isEmpty else { throw Failure(noSpaces) }
        throw Failure("No space \(text). The owner's spaces: \(spaces.map(\.name).joined(separator: ", ")).")
    }

    private nonisolated static func findFolder(
        _ text: String, within space: ServerSpace?, in spaces: [ServerSpace]
    ) throws -> (space: ServerSpace, folder: ServerFolder) {
        let all = (space.map { [$0] } ?? spaces).flatMap { space in space.folders.map { (space: space, folder: $0) } }
        if let match = all.first(where: { $0.folder.id == text }) { return match }
        let wanted = text.split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
            .joined(separator: " / ")
        let matches = all.filter {
            let path = $0.space.path(to: $0.folder.id).lowercased()
            return path == wanted || path.hasSuffix(" / " + wanted)
        }
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            let listed = matches.map { "\($0.space.path(to: $0.folder.id)) (id \($0.folder.id))" }
            throw Failure("Several folders match \(text): \(listed.joined(separator: "; ")). Use the path or ID.")
        }
        throw Failure(
            "No folder \(text)\(space.map { " in \($0.name)" } ?? ""). list_spaces shows the folders, and new_folder makes one.")
    }

    private static func moveConversation(_ call: Call) async throws -> String {
        let model = call.model
        let library = await model.currentLibrary()
        let source = try thread(call.string("note"), model, library)
        guard !source.isUnsorted else { throw Failure("Speech not sorted yet can't be moved until it's sorted into a note.") }
        guard let number = try call.int("conversation"), number >= 1, number <= source.conversations.count else {
            throw Failure("\(id(source)) has conversations C1 to C\(source.conversations.count).")
        }
        let conversation = source.conversations[number - 1]
        guard !conversation.isLive, conversation.lines.allSatisfy({ model.topicAssignments[$0.segmentId] != nil }) else {
            throw Failure("C\(number) is still going or not sorted yet. Try again once it's been sorted.")
        }
        let target = try call.string("to")
        var destination: Int?
        if target.lowercased() != "new" {
            let thread = try thread(target, model, library)
            guard !thread.isUnsorted, thread.id != source.id else { throw Failure("Choose another note, or \"new\".") }
            destination = thread.id
        }
        guard let moved = await model.move(Set(conversation.lines.map(\.segmentId)), to: destination) else {
            throw Failure("Nothing moved.")
        }
        return "Moved C\(number) of \(id(source)) to T\(moved). Both notes will be written again."
    }

    // MARK: - Listening

    private static func recheckSpeakers(_ call: Call) async throws -> String {
        let model = call.model
        guard model.speakerRecheckProgress == nil else { return call.unchanged("Speakers are already being rechecked.") }
        model.recheckSpeakers()
        guard model.speakerRecheckProgress != nil else {
            throw Failure("Speakers can't be rechecked right now: the speech models may be loading or recordings are being processed.")
        }
        return "Rechecking speakers over every recording. It runs in the background and can take a while."
    }

    private static func pauseListening(_ call: Call) async throws -> String {
        let model = call.model
        guard call.bool("paused", default: true) else {
            guard model.isUserPaused else { return call.unchanged("Listening wasn't paused.") }
            model.resume()
            return "Listening again."
        }
        let length: PauseLength =
            switch call.optionalString("for") {
            case "30m": .halfHour
            case "1h": .hour
            case "tomorrow": .untilTomorrow
            default: .untilResumed
            }
        model.pause(for: length)
        return switch length {
        case .halfHour: "Paused for 30 minutes."
        case .hour: "Paused for an hour."
        case .untilTomorrow: "Paused until tomorrow morning."
        case .untilResumed: "Paused until resumed."
        }
    }

    private static func forgetRecent(_ call: Call) async throws -> String {
        guard let minutes = try call.int("minutes"), (1...60).contains(minutes) else {
            throw Failure("`minutes` is 1 to 60.")
        }
        call.model.forget(last: TimeInterval(minutes * 60))
        return "Forgot everything heard in the last \(minutes) minute\(minutes == 1 ? "" : "s")."
    }

    private static func undoAgentChange(_ call: Call) async throws -> String {
        let model = call.model
        guard let entry = model.undoStack.last else { throw Failure("There's nothing to undo.") }
        guard entry.app != nil else {
            throw Failure("The last change was made in the app (\(entry.name)), not by an agent, so it's left alone.")
        }
        model.undo()
        return "Undid \(entry.name)."
    }

    // MARK: - Lookup

    nonisolated static func id(_ thread: Library.Thread) -> String { thread.isUnsorted ? "unsorted" : "T\(thread.id)" }

    /// `T42`, `42`, `hobola://note/42`, `unsorted`, or the server's ID for a
    /// note this Mac published: in full, as `W-1a2b3c4d`, or as its web link.
    static func thread(_ text: String, _ model: AppModel, _ library: Library) throws -> Library.Thread {
        try thread(text, in: library, published: model.sharing.published.mapValues(\.id))
    }

    /// `published` is thread IDs to the server IDs of their copies.
    nonisolated static func thread(_ text: String, in library: Library, published: [Int: String]) throws -> Library.Thread {
        let lowered = text.lowercased().trimmingCharacters(in: .whitespaces)
        if ["unsorted", "not sorted yet"].contains(lowered) {
            guard let thread = library.thread(Library.unsortedId) else { throw Failure("Everything heard is sorted into notes.") }
            return thread
        }
        let digits = lowered.replacingOccurrences(of: "hobola://note/", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "t"))
        if let number = Int(digits) {
            if let thread = library.thread(number) { return thread }
            // A topic that continues an earlier one is part of that one's thread.
            if let threadId = library.threadIdByTopic[number], let thread = library.thread(threadId) { return thread }
        }
        var key = lowered
        for prefix in [NotesServer.url("/notes/").absoluteString.lowercased(), "hobola://shared-note/", "w-"] where key.hasPrefix(prefix) {
            key = String(key.dropFirst(prefix.count))
        }
        key = key.replacingOccurrences(of: "-", with: "")
        if key.count >= 8,
            let match = published.first(where: { $0.value.lowercased().replacingOccurrences(of: "-", with: "").hasPrefix(key) }),
            let thread = library.thread(match.key)
        {
            return thread
        }
        throw Failure("There's no note \(text) on this Mac. list_topics shows its notes, with IDs like T42.")
    }

    private static func line(_ call: Call, in thread: Library.Thread) throws -> (Int, Library.Line) {
        let lines = thread.lines
        guard let label = try call.int("line"), label >= 1, label <= lines.count else {
            throw Failure("\(id(thread)) has lines L1 to L\(lines.count). get_transcript_lines shows them.")
        }
        return (label, lines[label - 1])
    }

    /// A voice by handle (`S2`, `U-3f2a`), name, first name, `me`, or UUID. Merged voices lead to where they went.
    static func speaker(_ text: String, _ model: AppModel, includeDiscarded: Bool = false) throws -> SpeakerProfile {
        try speaker(text, in: model.speakers, includeDiscarded: includeDiscarded)
    }

    nonisolated static func speaker(
        _ text: String, in speakers: [UUID: SpeakerProfile], includeDiscarded: Bool = false
    ) throws -> SpeakerProfile {
        let query = text.trimmingCharacters(in: CharacterSet(charactersIn: "@ ")).lowercased()
        let live = speakers.values.filter { $0.mergedInto == nil && (includeDiscarded || !$0.discarded) }
        func resolved(_ profile: SpeakerProfile) throws -> SpeakerProfile {
            var current = profile
            while let next = current.mergedInto, let profile = speakers[next] { current = profile }
            if current.discarded, !includeDiscarded {
                throw Failure("\(handle(current)) was discarded as not a person. discard_speaker with discarded false brings it back.")
            }
            return current
        }
        if query == "me" {
            guard let me = live.first(where: \.isMe) else { throw Failure("No voice is marked as me yet. set_me marks one.") }
            return me
        }
        if let id = UUID(uuidString: query), let profile = speakers[id] { return try resolved(profile) }
        if query.hasPrefix("s"), let number = Int(query.dropFirst()),
            let profile = speakers.values.first(where: { $0.number == number })
        {
            return try resolved(profile)
        }
        if query.hasPrefix("u-"), query.count >= 6 {
            // Handles show four characters of the UUID, which two voices can share.
            let prefix = String(query.dropFirst(2))
            let matches = speakers.values.filter { $0.id.uuidString.lowercased().hasPrefix(prefix) }
            if matches.count == 1 { return try resolved(matches[0]) }
            if matches.count > 1 {
                throw Failure(
                    "\(text) could be \(matches.count) voices. Use one of their full IDs: \(matches.map { $0.id.uuidString.lowercased() }.sorted().joined(separator: ", ")).")
            }
        }
        // Two voices can share a name, such as one person split in two, so a name must be unique.
        let exact = live.filter { $0.name?.lowercased() == query }
        let matches =
            exact.isEmpty
            ? live.filter { profile in
                profile.name?.lowercased().split(separator: " ").contains { $0.hasPrefix(query) } == true
            } : exact
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            let named = matches.sorted { ($0.number ?? .max) < ($1.number ?? .max) }
            throw Failure("\"\(text)\" could be \(named.map { "\(handle($0)) \($0.displayName)" }.joined(separator: " or ")). Use the handle.")
        }
        throw Failure("No voice is \"\(text)\". list_speakers shows them, with handles like S2.")
    }

    // MARK: - Formatting

    nonisolated static func handle(_ profile: SpeakerProfile) -> String { NotePayload.handle(for: profile) }

    nonisolated private static func tag(_ profile: SpeakerProfile?) -> String {
        guard let profile else { return "[?]" }
        let name = profile.name.map { " \($0)" } ?? ""
        return "[\(handle(profile))\(name)\(profile.isMe ? " (me)" : "")]"
    }

    private static func names(_ thread: Library.Thread) -> String {
        let named = thread.people.compactMap { $0 }.map { $0.displayName + ($0.isMe ? " (me)" : "") }
        return named.isEmpty ? "nobody identified" : named.joined(separator: ", ")
    }

    private static func describe(_ profile: SpeakerProfile, _ stats: Library.PersonStats?, _ model: AppModel) -> String {
        var parts = ["\(handle(profile)) \(profile.name ?? "(no name)")\(profile.isMe ? " (me)" : "")"]
        if profile.discarded { parts.append("discarded") }
        if let stats, stats.notes > 0 {
            parts.append("\(Format.duration(stats.seconds)) of speech in notes")
        } else {
            parts.append("no lines in notes")
        }
        parts.append("last heard \(profile.lastSeen.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()))")
        if let notes = stats?.notes, notes > 0 { parts.append("in \(notes) note\(notes == 1 ? "" : "s")") }
        if let memberId = profile.memberId {
            let member = model.sharing.me?.members.first { $0.id == memberId }
            parts.append("linked to \(member.map { "\($0.displayName) <\($0.email)>" } ?? "an account")")
        }
        return parts.joined(separator: " · ")
    }

    /// A voice's most recent lines in notes, newest first, with each one's note and line number.
    nonisolated static func recentLines(
        of speakerId: UUID, in library: Library, limit: Int
    ) -> [(note: String, label: Int, line: Library.Line)] {
        var found: [(note: String, label: Int, line: Library.Line)] = []
        for thread in library.threads {
            for (index, line) in thread.lines.enumerated() where line.speaker?.id == speakerId {
                found.append((id(thread), index + 1, line))
            }
        }
        return Array(found.sorted { $0.line.start > $1.line.start }.prefix(limit))
    }
}

extension Dictionary where Key == String, Value == Any {
    fileprivate func merging(_ other: [String: Any]) -> [String: Any] {
        merging(other) { _, new in new }
    }
}
