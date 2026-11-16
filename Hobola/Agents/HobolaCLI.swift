import Foundation

/// The `hobola` command coding agents use to look up the owner's
/// notes and transcripts: their own conversations on this Mac, and the copy
/// of the workspace's notes the app keeps, which includes notes others shared
/// and the owner's notes from other Macs. Reading works from disk without the
/// app; `tools` and `run` ask the running app to change things. `~/.local/bin/hobola`
/// links to the Hobola binary, which runs this instead of the app when it's started under that name.
enum HobolaCLI {
    static let usage = """
        Usage: hobola <command> [options]

          search "<query>" [--transcripts] [--with <person>] [--since <when>] [--until <when>] [--limit N]
                                       Search notes, or what people said with --transcripts.
          recent [--with <person>] [--since <when>] [--until <when>] [--limit N]
                                       Notes, newest first.
          show <note>                  One note in full.
          transcript <note> [--lines L10-L40]
                                       A note's transcript.
          people                       Everyone with a name.

          tools                        What the running app can do: read and change
                                       speakers, transcript lines and notes.
          run <tool> [key=value ...]   Runs one of those, such as
                                       hobola run merge_speakers source=S7 into=S2
          run <tool> '<json>'          The same, with the arguments as JSON.

        <note> is an ID like T42 for a conversation on this Mac, or W-1a2b3c4d
        for a note from the workspace. <when> is today, yesterday, 3d, 2w or 2026-10-01.
        Queries use SQLite FTS5 syntax: words, "exact phrase", OR, deck*.
        """

    static func run(_ arguments: [String]) -> Int32 {
        guard let command = arguments.first else {
            print(usage)
            return 1
        }
        let options = TopicsCLI.Options(Array(arguments.dropFirst()), switches: ["transcripts", "help"])
        if ["help", "--help", "-h"].contains(command) || options.has("help") {
            print(usage)
            return 0
        }
        if command == "tools" || command == "run" {
            return runInApp(command, Array(arguments.dropFirst()))
        }
        do {
            let library = try Library.load()
            switch command {
            case "search":
                let query = try options.positional(0, name: "query")
                let filter = try Filter(options, library)
                let limit = try limit(options, default: 10)
                print(options.has("transcripts")
                    ? try library.searchTranscripts(query, filter: filter, limit: limit)
                    : try library.searchNotes(query, filter: filter, limit: limit))
            case "recent":
                print(library.recent(filter: try Filter(options, library), limit: try limit(options, default: 20)))
            case "show":
                print(library.show(try library.item(options.positional(0, name: "note"))))
            case "transcript":
                let item = try library.item(options.positional(0, name: "note"))
                print(try library.transcript(item, lines: options.value("lines")))
            case "people":
                print(library.people())
            default:
                throw RunState.Failure("Unknown command \"\(command)\".\n\n\(usage)")
            }
            return 0
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            return 1
        }
    }

    /// `tools` and `run`, which go to the running app through `AgentSocket`.
    private static func runInApp(_ command: String, _ arguments: [String]) -> Int32 {
        do {
            if command == "tools" {
                let reply = try AgentSocket.exchange(Data(#"{"list":true}"#.utf8))
                let tools = (try? JSONSerialization.jsonObject(with: reply) as? [String: Any])?["tools"] as? [[String: Any]] ?? []
                print(tools.map(describe).joined(separator: "\n\n"))
                return 0
            }
            guard let tool = arguments.first else { throw RunState.Failure("Usage: hobola run <tool> [key=value ...]. hobola tools lists them.") }
            let request: [String: Any] = ["tool": tool, "arguments": try toolArguments(Array(arguments.dropFirst()))]
            let reply = try AgentSocket.exchange(try JSONSerialization.data(withJSONObject: request))
            guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else {
                throw RunState.Failure("Hobola sent back something unreadable.")
            }
            let text = object["text"] as? String ?? ""
            if object["isError"] as? Bool == true {
                FileHandle.standardError.write(Data("error: \(text)\n".utf8))
                return 1
            }
            print(text)
            return 0
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            return 1
        }
    }

    /// `key=value` pairs, or one JSON object. Values that read as JSON
    /// (numbers, true, false) are taken as such, the rest as text.
    static func toolArguments(_ words: [String]) throws -> [String: Any] {
        if words.count == 1, words[0].hasPrefix("{") {
            guard let object = try? JSONSerialization.jsonObject(with: Data(words[0].utf8)) as? [String: Any] else {
                throw RunState.Failure("Couldn't read the arguments as a JSON object.")
            }
            return object
        }
        var out: [String: Any] = [:]
        for word in words {
            guard let equals = word.firstIndex(of: "=") else {
                throw RunState.Failure("Arguments are key=value, like speaker=S2. \"\(word)\" has no =.")
            }
            let key = String(word[..<equals]).trimmingCharacters(in: CharacterSet(charactersIn: "- "))
            let value = String(word[word.index(after: equals)...])
            if ["true", "false"].contains(value) {
                out[key] = value == "true"
            } else if let number = Int(value) {
                out[key] = number
            } else {
                out[key] = value
            }
        }
        return out
    }

    private static func describe(_ tool: [String: Any]) -> String {
        let name = tool["name"] as? String ?? ""
        let description = tool["description"] as? String ?? ""
        let schema = tool["inputSchema"] as? [String: Any]
        let properties = schema?["properties"] as? [String: [String: Any]] ?? [:]
        let required = Set(schema?["required"] as? [String] ?? [])
        let keys = properties.keys.sorted { (required.contains($0) ? 0 : 1, $0) < (required.contains($1) ? 0 : 1, $1) }
        let arguments = keys.map { required.contains($0) ? "\($0)=…" : "[\($0)=…]" }.joined(separator: " ")
        return "\(name) \(arguments)\n  \(description)"
    }

    private static func limit(_ options: TopicsCLI.Options, default value: Int) throws -> Int {
        guard let text = options.value("limit") else { return value }
        guard let limit = Int(text), limit > 0 else { throw RunState.Failure("--limit takes a number, like --limit 5.") }
        return limit
    }

    /// The `--with`, `--since` and `--until` options.
    struct Filter {
        var person: SpeakerDirectory.Speaker?
        var since: Date?
        var until: Date?

        init(_ options: TopicsCLI.Options, _ library: Library) throws {
            person = try options.value("with").map(library.person)
            since = try options.value("since").map { try Self.date($0, endOfDay: false) }
            until = try options.value("until").map { try Self.date($0, endOfDay: true) }
        }

        func matches(_ item: Item, _ library: Library) -> Bool {
            if let since, item.end < since { return false }
            if let until, item.start > until { return false }
            guard let person else { return true }
            switch item {
            case .topic(let topic):
                return library.people(in: topic.id).contains { $0.handle == person.handle }
            case .shared(let note):
                // Someone in another person's note is only known by name.
                let first = person.name.split(separator: " ").first.map { $0.lowercased() } ?? ""
                return note.people.contains { other in
                    if person.isMe { return other.memberId != nil && other.memberId == library.myId }
                    let names = [other.name, other.fullName ?? other.name].map { $0.lowercased() }
                    return names.contains(person.name.lowercased())
                        || other.name.split(separator: " ").first.map { $0.lowercased() } == first
                }
            }
        }

        /// `today`, `yesterday`, `3d`, `2w`, `12h` or `2026-10-01`. A day as
        /// `--until` means the end of that day.
        static func date(_ text: String, endOfDay: Bool, now: Date = Date()) throws -> Date {
            let calendar = Calendar.current
            func day(_ date: Date) -> Date {
                let start = calendar.startOfDay(for: date)
                return endOfDay ? calendar.date(byAdding: .day, value: 1, to: start)!.addingTimeInterval(-1) : start
            }
            switch text.lowercased() {
            case "today": return day(now)
            case "yesterday": return day(calendar.date(byAdding: .day, value: -1, to: now)!)
            default: break
            }
            if let match = text.lowercased().wholeMatch(of: #/(\d+)([hdw])/#), let count = Int(match.1) {
                let hours = switch match.2 { case "h": 1; case "d": 24; default: 24 * 7 }
                return now.addingTimeInterval(-Double(count * hours) * 3600)
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd"
            if let date = formatter.date(from: text) { return day(date) }
            throw RunState.Failure("Couldn't read the date \"\(text)\". Use today, yesterday, 3d, 2w or 2026-10-01.")
        }
    }

    /// A conversation on this Mac, or a kept copy of a note from the workspace.
    enum Item {
        case topic(Topic)
        case shared(SharedNote)

        var start: Date {
            switch self {
            case .topic(let topic): topic.firstLineAt
            case .shared(let note): note.startedAt
            }
        }

        var end: Date {
            switch self {
            case .topic(let topic): topic.lastLineAt
            case .shared(let note): note.startedAt.addingTimeInterval(TimeInterval(note.durationSeconds))
            }
        }
    }

    /// Topics, notes, speakers and transcripts as saved on disk, and the
    /// workspace's notes as the app keeps them.
    struct Library {
        struct Line {
            let label: String
            let segment: TranscriptSegment
            let isAside: Bool
        }

        let topics: [Topic]
        let notes: [Int: Note]
        let speakers: SpeakerDirectory
        let lines: [Int: [Line]]
        /// Workspace notes, oldest first, without this Mac's own, which are topics.
        let workspace: [SharedNote]
        /// This Mac's own notes on the server, by server ID, to their topics.
        let topicOfCopy: [String: Int]
        /// Spaces and folders, and the owner's account.
        let me: ServerMe?

        var myId: String? { me?.user.id }

        static func load() throws -> Library {
            let stored = try (try? Data(contentsOf: TopicStore.fileURL)).map {
                try TopicStore.decoder.decode(TopicStore.Stored.self, from: $0)
            }
            let notes = (try? Data(contentsOf: NoteStore.fileURL))
                .flatMap { try? TopicStore.decoder.decode(NoteStore.Stored.self, from: $0) }?.notes ?? []

            // Numbered per topic in time order, the same way the note writer saw them.
            var lines: [Int: [Line]] = [:]
            if let stored {
                for segment in TranscriptStore.allSegments() {
                    guard let assignment = stored.assignments[segment.id.uuidString], let topic = assignment.topic,
                        assignment.kind != .noise
                    else { continue }
                    let label = "L\((lines[topic]?.count ?? 0) + 1)"
                    lines[topic, default: []].append(Line(label: label, segment: segment, isAside: assignment.kind == .aside))
                }
            }

            // This Mac's own notes are already here as topics, with their
            // audio's transcript, unless this Mac's data was cleared since.
            // Run through the link, this process isn't in the app's bundle, so
            // the app's settings are read by its domain.
            let domain = "dev.moulik.hobola"
            let settings = Bundle.main.bundleIdentifier == domain ? .standard : UserDefaults(suiteName: domain) ?? .standard
            let thisMac = settings.string(forKey: "sharingInstallId").map { "\($0):" }
            let topicIds = Set((stored?.topics ?? []).map(\.id))
            var workspace: [SharedNote] = []
            var topicOfCopy: [String: Int] = [:]
            for note in WorkspaceCopy.loadNotes().values {
                if let thisMac, let key = note.sourceKey, key.hasPrefix(thisMac),
                    let topic = Int(key.dropFirst(thisMac.count)), topicIds.contains(topic)
                {
                    topicOfCopy[note.id] = topic
                } else {
                    workspace.append(note)
                }
            }
            workspace.sort { $0.startedAt < $1.startedAt }

            guard stored != nil || !workspace.isEmpty else {
                throw RunState.Failure(
                    "Hobola has no notes yet. It keeps them in \(TranscriptStore.dataURL.path), and keeps the workspace's notes there once you sign in.")
            }
            return Library(
                topics: (stored?.topics ?? []).sorted { $0.id < $1.id },
                notes: Dictionary(notes.map { ($0.topicId, $0) }, uniquingKeysWith: { _, last in last }),
                speakers: SpeakerDirectory.load(),
                lines: lines,
                workspace: workspace,
                topicOfCopy: topicOfCopy,
                me: WorkspaceCopy.loadMe())
        }

        var items: [Item] { topics.map(Item.topic) + workspace.map(Item.shared) }

        // MARK: Commands

        func searchNotes(_ query: String, filter: Filter, limit: Int) throws -> String {
            let items = self.items
            let index = try SearchIndex(columns: [("title", 5), ("description", 2), ("body", 1)])
            for (position, item) in items.enumerated() {
                switch item {
                case .topic(let topic):
                    let note = notes[topic.id]
                    try index.insert(
                        id: Int64(position), [note?.title ?? topic.title, topic.description, note.map { resolve($0.body) } ?? ""])
                case .shared(let note):
                    try index.insert(id: Int64(position), [note.title, "", resolve(note.body, in: note)])
                }
            }
            let hits = try index.search(query)
                .map { (item: items[Int($0.id)], snippet: $0.snippet) }
                .filter { filter.matches($0.item, self) }
            guard !hits.isEmpty else {
                return "No notes match \"\(query)\". Try other words, or search what was said with --transcripts."
            }
            return hits.prefix(limit).map { hit in
                "\(heading(hit.item))\n  \(link(hit.item))\n  \(flatten(hit.snippet))"
            }.joined(separator: "\n\n")
        }

        func searchTranscripts(_ query: String, filter: Filter, limit: Int) throws -> String {
            // One row per speaker turn, so each hit shows who said it.
            struct Entry {
                let item: Item
                let label: String
                let start: Date
                let isAside: Bool
                let tag: String
            }
            var entries: [Entry] = []
            let index = try SearchIndex(columns: [("text", 1)])
            func add(_ entry: Entry, _ text: String) throws {
                try index.insert(id: Int64(entries.count), [text])
                entries.append(entry)
            }
            for item in items where filter.matches(item, self) {
                switch item {
                case .topic(let topic):
                    for line in lines[topic.id] ?? [] {
                        let turns = line.segment.turns ?? []
                        let parts = turns.isEmpty ? [(speaker: UUID?.none, text: line.segment.text)] : turns.map { (speaker: $0.speakerId, text: $0.text) }
                        for part in parts {
                            try add(
                                Entry(
                                    item: item, label: line.label, start: line.segment.start, isAside: line.isAside,
                                    tag: speakers.tag(for: part.speaker)), part.text)
                        }
                    }
                case .shared(let note):
                    for line in sharedLines(note) {
                        try add(
                            Entry(item: item, label: line.label, start: line.start, isAside: line.isAside, tag: line.tag),
                            line.text)
                    }
                }
            }

            var order: [String] = []
            var found: [String: (item: Item, lines: [String])] = [:]
            for hit in try index.search(query) {
                let entry = entries[Int(hit.id)]
                let key = id(entry.item)
                if found[key] == nil {
                    order.append(key)
                    found[key] = (entry.item, [])
                }
                let time = TranscriptText.clock.string(from: entry.start)
                let aside = entry.isAside ? "(aside) " : ""
                found[key]?.lines.append("\(entry.label) \(time) \(aside)\(entry.tag) \(flatten(hit.snippet))")
            }
            guard !order.isEmpty else { return "Nobody said anything matching \"\(query)\"." }

            let shown = 5
            return order.prefix(limit).compactMap { key in
                guard let (item, lines) = found[key] else { return nil }
                var out = "\(heading(item))\n  \(link(item))\n" + lines.prefix(shown).map { "  \($0)" }.joined(separator: "\n")
                if lines.count > shown { out += "\n  (\(lines.count - shown) more)" }
                return out
            }.joined(separator: "\n\n")
        }

        func recent(filter: Filter, limit: Int) -> String {
            let recent = items.filter { filter.matches($0, self) }.sorted { $0.end > $1.end }.prefix(limit)
            guard !recent.isEmpty else { return "No notes match." }
            return recent.map { item in
                "\(heading(item))\n  \(link(item))\n  \(summary(item))"
            }.joined(separator: "\n\n")
        }

        func show(_ item: Item) -> String {
            switch item {
            case .topic(let topic): show(topic)
            case .shared(let note): show(note)
            }
        }

        func transcript(_ item: Item, lines range: String?) throws -> String {
            switch item {
            case .topic(let topic): return try transcript(topic, lines: range)
            case .shared(let note):
                let rows = sharedLines(note).map { line in
                    TranscriptText.Row(
                        label: line.label, start: line.start, end: line.end,
                        text: (line.isAside ? "(aside) " : "") + "\(line.tag) \(line.text)")
                }
                return try render(rows, range: range, header: "# Transcript of \(id(item)) \"\(note.title)\" · \(link(item))\n")
            }
        }

        private func show(_ topic: Topic) -> String {
            let note = notes[topic.id]
            var out = "# \(note?.title ?? topic.title)\n"
            out += "T\(topic.id) · \(NotesCLI.span(topic.firstLineAt, topic.lastLineAt))\(topic.isClosed ? "" : " · still going")\n"
            out += "People: \(names(in: topic.id))\n"
            out += "Link: \(link(.topic(topic)))\n"
            if let earlier = topic.continues.flatMap({ id in topics.first { $0.id == id } }) {
                out += "Continues: T\(earlier.id) \"\(title(earlier))\" (\(day(earlier.firstLineAt)))\n"
            }
            for later in topics where later.continues == topic.id {
                out += "Continued by: T\(later.id) \"\(title(later))\" (\(day(later.firstLineAt)))\n"
            }
            let count = lines[topic.id]?.count ?? 0
            out += "Transcript: \(count) line\(count == 1 ? "" : "s"), hobola transcript T\(topic.id)\n\n"
            if let note {
                out += resolve(note.body)
            } else {
                out += "No note yet\(topic.isClosed ? "" : ", because the conversation is still going"). What it's about:\n\(topic.description)"
            }
            return out
        }

        private func transcript(_ topic: Topic, lines range: String?) throws -> String {
            let rows = (lines[topic.id] ?? []).map { line in
                TranscriptText.Row(
                    label: line.label, start: line.segment.start, end: line.segment.end,
                    text: (line.isAside ? "(aside) " : "") + speakers.render(line.segment))
            }
            let item = Item.topic(topic)
            return try render(rows, range: range, header: "# Transcript of T\(topic.id) \"\(title(topic))\" · \(link(item))\n")
        }

        private func render(_ rows: [TranscriptText.Row], range: String?, header: String) throws -> String {
            var rows = rows
            if let range {
                guard let match = range.uppercased().wholeMatch(of: #/L?(\d+)(?:-L?(\d+))?/#), let from = Int(match.1) else {
                    throw RunState.Failure("--lines takes a range like L10-L40.")
                }
                let to = match.2.flatMap { Int($0) } ?? from
                rows = Array(rows.dropFirst(max(from - 1, 0)).prefix(max(to - from + 1, 0)))
            }
            guard !rows.isEmpty else { return header + "No lines\(range == nil ? "" : " in \(range!)")." }
            return header + TranscriptText.render(rows)
        }

        func people() -> String {
            var notesBySpeaker: [String: Int] = [:]
            for topic in topics {
                for person in people(in: topic.id) { notesBySpeaker[person.handle ?? "", default: 0] += 1 }
            }
            let named = speakers.profiles.values
                .filter { $0.mergedInto == nil && $0.number != nil && !$0.discarded }
                .sorted { $0.lastSeen > $1.lastSeen }
            guard !named.isEmpty else { return "Hobola hasn't named anyone yet." }
            let rows = named.map { profile in
                let speaker = speakers.speaker(for: profile.id)
                let count = notesBySpeaker[speaker.handle ?? ""] ?? 0
                return (
                    speaker.name + (speaker.isMe ? " (me)" : ""),
                    "last heard \(day(profile.lastSeen)), in \(count) note\(count == 1 ? "" : "s")")
            }
            let width = rows.map(\.0.count).max() ?? 0
            return rows.map { $0.0.padding(toLength: width + 3, withPad: " ", startingAt: 0) + $0.1 }.joined(separator: "\n")
        }

        // MARK: Lookup

        /// `T42`, `42` or `hobola://note/42` for a topic here. `W-1a2b3c4d`,
        /// a full server ID, or a `hobola://shared-note/` or website link for
        /// a workspace note.
        func item(_ text: String) throws -> Item {
            let lowered = text.lowercased()
            let shared = ["hobola://shared-note/", NotesServer.url("/notes/").absoluteString.lowercased(), "w-"]
            if let prefix = shared.first(where: { lowered.hasPrefix($0) }) {
                let key = lowered.dropFirst(prefix.count).replacingOccurrences(of: "-", with: "")
                if !key.isEmpty, let note = workspace.first(where: { $0.id.lowercased().replacingOccurrences(of: "-", with: "").hasPrefix(key) }) {
                    return .shared(note)
                }
            } else if let note = workspace.first(where: { $0.id.lowercased() == lowered }) {
                return .shared(note)
            }
            let digits = lowered.replacingOccurrences(of: "hobola://note/", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "t"))
            guard let id = Int(digits), let topic = topics.first(where: { $0.id == id }) else {
                throw RunState.Failure(
                    "There is no note \(text). Notes are IDs like T42 or W-1a2b3c4d, from hobola search or hobola recent.")
            }
            return .topic(topic)
        }

        /// A person by name, handle like `S2`, or `me`.
        func person(_ text: String) throws -> SpeakerDirectory.Speaker {
            let query = text.trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
            let everyone = speakers.profiles.values
                .filter { $0.mergedInto == nil && $0.number != nil && !$0.discarded }
                .map { speakers.speaker(for: $0.id) }
            if query == "me", let me = everyone.first(where: \.isMe) { return me }
            if let exact = everyone.first(where: { $0.name.lowercased() == query || $0.handle?.lowercased() == query }) {
                return exact
            }
            let partial = everyone.filter { person in
                person.name.lowercased().split(separator: " ").contains { $0.hasPrefix(query) }
            }
            if partial.count == 1 { return partial[0] }
            if partial.count > 1 {
                throw RunState.Failure("\"\(text)\" could be \(partial.map(\.name).sorted().joined(separator: " or ")). Use the full name.")
            }
            // Someone only in the workspace's notes, known by name.
            let named = workspace.flatMap(\.people).first { person in
                [person.name, person.fullName ?? person.name].contains { name in
                    name.lowercased() == query || name.lowercased().split(separator: " ").contains { $0.hasPrefix(query) }
                }
            }
            if let named { return SpeakerDirectory.Speaker(handle: nil, name: named.fullName ?? named.name, isMe: false) }
            throw RunState.Failure("Nobody is called \"\(text)\". hobola people lists everyone with a name.")
        }

        /// Who spoke in a topic, most lines first.
        func people(in topicId: Int) -> [SpeakerDirectory.Speaker] {
            var counts: [String: (speaker: SpeakerDirectory.Speaker, lines: Int)] = [:]
            for line in lines[topicId] ?? [] {
                for turn in line.segment.turns ?? [] {
                    let speaker = speakers.speaker(for: turn.speakerId)
                    guard let handle = speaker.handle else { continue }
                    counts[handle, default: (speaker, 0)].lines += 1
                }
            }
            return counts.values.sorted { $0.lines > $1.lines }.map(\.speaker)
        }

        // MARK: Formatting

        func id(_ item: Item) -> String {
            switch item {
            case .topic(let topic): "T\(topic.id)"
            case .shared(let note): "W-" + note.id.replacingOccurrences(of: "-", with: "").prefix(8).lowercased()
            }
        }

        func link(_ item: Item) -> String {
            switch item {
            case .topic(let topic): "hobola://note/\(topic.id)"
            case .shared(let note): "hobola://shared-note/\(note.id)"
            }
        }

        private func title(_ topic: Topic) -> String { notes[topic.id]?.title ?? topic.title }

        /// `T42 "Deck plan" · Tue, Oct 6, 14:02–14:48 · Jeffrey, Moulik (me)`, and
        /// for a workspace note whose it is and where.
        private func heading(_ item: Item) -> String {
            switch item {
            case .topic(let topic):
                var parts = ["T\(topic.id) \"\(title(topic))\"", NotesCLI.span(topic.firstLineAt, topic.lastLineAt), names(in: topic.id)]
                if !topic.isClosed {
                    parts.append("still going")
                } else if notes[topic.id] == nil {
                    parts.append("no note yet")
                }
                return parts.joined(separator: " · ")
            case .shared(let note):
                return ["\(id(item)) \"\(note.title)\"", NotesCLI.span(item.start, item.end), names(in: note), place(of: note)]
                    .joined(separator: " · ")
            }
        }

        /// A topic's description, or where a workspace note is.
        private func summary(_ item: Item) -> String {
            switch item {
            case .topic(let topic): topic.description
            case .shared(let note): flatten(String(resolve(note.body, in: note).prefix(200)))
            }
        }

        private func names(in topicId: Int) -> String {
            let people = people(in: topicId)
            let named = people.filter { $0.handle?.hasPrefix("S") == true }.map { $0.name + ($0.isMe ? " (me)" : "") }
            let unknown = people.count - named.count
            let parts = named + (unknown > 0 ? ["\(unknown) unknown voice\(unknown == 1 ? "" : "s")"] : [])
            return parts.isEmpty ? "nobody identified" : parts.joined(separator: ", ")
        }

        func day(_ date: Date) -> String {
            date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        }

        /// A note body with `@S2` written as the person's name now and
        /// `[[T42]]` as the linked note's title and ID.
        func resolve(_ body: String) -> String {
            var text = body.replacing(#/\[\[T(\d+)\]\]/#) { match in
                guard let id = Int(match.1), let topic = topics.first(where: { $0.id == id }) else { return String(match.0) }
                return "\"\(title(topic))\" (T\(id))"
            }
            text = text.replacing(#/@(S(\d+)|U-[0-9a-f]{4})/#) { match in
                guard let number = match.2.flatMap({ Int($0) }),
                    let profile = speakers.profiles.values.first(where: { $0.number == number })
                else { return "Unknown voice" }
                return speakers.speaker(for: profile.id).name
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// A snippet on one line, without Markdown headings and bullets.
        func flatten(_ text: String) -> String {
            text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces).replacing(#/^(#+|-)\s+/#, with: "") }
                .filter { !$0.isEmpty }.joined(separator: " / ")
        }
    }
}
