import Foundation

/// The read-only `hobola` command coding agents use to look up the owner's
/// notes and transcripts. `~/.local/bin/hobola` links to the Hobola binary,
/// which runs this instead of the app when it's started under that name.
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

        <note> is an ID like T42. <when> is today, yesterday, 3d, 2w or 2026-10-01.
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
                print(library.show(try library.topic(options.positional(0, name: "note"))))
            case "transcript":
                let topic = try library.topic(options.positional(0, name: "note"))
                print(try library.transcript(topic, lines: options.value("lines")))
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

        func matches(_ topic: Topic, _ library: Library) -> Bool {
            if let since, topic.lastLineAt < since { return false }
            if let until, topic.firstLineAt > until { return false }
            if let person, !library.people(in: topic.id).contains(where: { $0.handle == person.handle }) { return false }
            return true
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

    /// Topics, notes, speakers and transcripts as saved on disk.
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

        static func load() throws -> Library {
            guard let raw = try? Data(contentsOf: TopicStore.fileURL) else {
                throw RunState.Failure("Hobola has no notes yet. It keeps them in \(TranscriptStore.dataURL.path).")
            }
            let stored = try TopicStore.decoder.decode(TopicStore.Stored.self, from: raw)
            let notes = (try? Data(contentsOf: NoteStore.fileURL))
                .flatMap { try? TopicStore.decoder.decode(NoteStore.Stored.self, from: $0) }?.notes ?? []

            // Numbered per topic in time order, the same way the note writer saw them.
            var lines: [Int: [Line]] = [:]
            for segment in TranscriptStore.allSegments() {
                guard let assignment = stored.assignments[segment.id.uuidString], let topic = assignment.topic,
                    assignment.kind != .noise
                else { continue }
                let label = "L\((lines[topic]?.count ?? 0) + 1)"
                lines[topic, default: []].append(Line(label: label, segment: segment, isAside: assignment.kind == .aside))
            }
            return Library(
                topics: stored.topics.sorted { $0.id < $1.id },
                notes: Dictionary(notes.map { ($0.topicId, $0) }, uniquingKeysWith: { _, last in last }),
                speakers: SpeakerDirectory.load(),
                lines: lines)
        }

        // MARK: Commands

        func searchNotes(_ query: String, filter: Filter, limit: Int) throws -> String {
            let index = try SearchIndex(columns: [("title", 5), ("description", 2), ("body", 1)])
            for topic in topics {
                let note = notes[topic.id]
                try index.insert(id: Int64(topic.id), [note?.title ?? topic.title, topic.description, note.map { resolve($0.body) } ?? ""])
            }
            let hits = try index.search(query).compactMap { hit in
                topics.first { $0.id == Int(hit.id) }.map { (topic: $0, snippet: hit.snippet) }
            }
            .filter { filter.matches($0.topic, self) }
            guard !hits.isEmpty else {
                return "No notes match \"\(query)\". Try other words, or search what was said with --transcripts."
            }
            return hits.prefix(limit).map { hit in
                "\(heading(hit.topic))\n  \(link(hit.topic.id))\n  \(flatten(hit.snippet))"
            }.joined(separator: "\n\n")
        }

        func searchTranscripts(_ query: String, filter: Filter, limit: Int) throws -> String {
            // One row per speaker turn, so each hit shows who said it.
            struct Entry {
                let topic: Topic
                let line: Line
                let speaker: UUID?
            }
            var entries: [Entry] = []
            let index = try SearchIndex(columns: [("text", 1)])
            for topic in topics where filter.matches(topic, self) {
                for line in lines[topic.id] ?? [] {
                    let turns = line.segment.turns ?? []
                    let parts = turns.isEmpty ? [(speaker: UUID?.none, text: line.segment.text)] : turns.map { (speaker: $0.speakerId, text: $0.text) }
                    for part in parts {
                        try index.insert(id: Int64(entries.count), [part.text])
                        entries.append(Entry(topic: topic, line: line, speaker: part.speaker))
                    }
                }
            }

            var order: [Int] = []
            var matches: [Int: [String]] = [:]
            for hit in try index.search(query) {
                let entry = entries[Int(hit.id)]
                if matches[entry.topic.id] == nil { order.append(entry.topic.id) }
                let time = TranscriptText.clock.string(from: entry.line.segment.start)
                let aside = entry.line.isAside ? "(aside) " : ""
                matches[entry.topic.id, default: []].append(
                    "\(entry.line.label) \(time) \(aside)\(speakers.tag(for: entry.speaker)) \(flatten(hit.snippet))")
            }
            guard !order.isEmpty else { return "Nobody said anything matching \"\(query)\"." }

            let shown = 5
            return order.prefix(limit).compactMap { id in
                guard let topic = topics.first(where: { $0.id == id }), let lines = matches[id] else { return nil }
                var out = "\(heading(topic))\n  \(link(id))\n" + lines.prefix(shown).map { "  \($0)" }.joined(separator: "\n")
                if lines.count > shown { out += "\n  (\(lines.count - shown) more)" }
                return out
            }.joined(separator: "\n\n")
        }

        func recent(filter: Filter, limit: Int) -> String {
            let recent = topics.filter { filter.matches($0, self) }.sorted { $0.lastLineAt > $1.lastLineAt }.prefix(limit)
            guard !recent.isEmpty else { return "No notes match." }
            return recent.map { topic in
                "\(heading(topic))\n  \(link(topic.id))\n  \(topic.description)"
            }.joined(separator: "\n\n")
        }

        func show(_ topic: Topic) -> String {
            let note = notes[topic.id]
            var out = "# \(note?.title ?? topic.title)\n"
            out += "T\(topic.id) · \(NotesCLI.span(topic.firstLineAt, topic.lastLineAt))\(topic.isClosed ? "" : " · still going")\n"
            out += "People: \(names(in: topic.id))\n"
            out += "Link: \(link(topic.id))\n"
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

        func transcript(_ topic: Topic, lines range: String?) throws -> String {
            var rows = (lines[topic.id] ?? []).map { line in
                TranscriptText.Row(
                    label: line.label, start: line.segment.start, end: line.segment.end,
                    text: (line.isAside ? "(aside) " : "") + speakers.render(line.segment))
            }
            if let range {
                guard let match = range.uppercased().wholeMatch(of: #/L?(\d+)(?:-L?(\d+))?/#), let from = Int(match.1) else {
                    throw RunState.Failure("--lines takes a range like L10-L40.")
                }
                let to = match.2.flatMap { Int($0) } ?? from
                rows = Array(rows.dropFirst(max(from - 1, 0)).prefix(max(to - from + 1, 0)))
            }
            let header = "# Transcript of T\(topic.id) \"\(title(topic))\" · \(link(topic.id))\n"
            guard !rows.isEmpty else { return header + "No lines\(range == nil ? "" : " in \(range!)")." }
            return header + TranscriptText.render(rows)
        }

        func people() -> String {
            var notesBySpeaker: [String: Int] = [:]
            for topic in topics {
                for person in people(in: topic.id) { notesBySpeaker[person.handle ?? "", default: 0] += 1 }
            }
            let named = speakers.profiles.values
                .filter { $0.mergedInto == nil && $0.number != nil }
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

        /// `T42`, `42` or `hobola://note/42`.
        func topic(_ text: String) throws -> Topic {
            let digits = text.lowercased().replacingOccurrences(of: "hobola://note/", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "t"))
            guard let id = Int(digits), let topic = topics.first(where: { $0.id == id }) else {
                throw RunState.Failure("There is no note \(text). Notes are IDs like T42, from hobola search or hobola recent.")
            }
            return topic
        }

        /// A person by name, handle like `S2`, or `me`.
        func person(_ text: String) throws -> SpeakerDirectory.Speaker {
            let query = text.trimmingCharacters(in: CharacterSet(charactersIn: "@")).lowercased()
            let everyone = speakers.profiles.values
                .filter { $0.mergedInto == nil && $0.number != nil }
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

        func link(_ topicId: Int) -> String { "hobola://note/\(topicId)" }

        private func title(_ topic: Topic) -> String { notes[topic.id]?.title ?? topic.title }

        /// `T42 "Deck plan" · Tue, Oct 6, 14:02–14:48 · Jeffrey, Moulik (me)`.
        private func heading(_ topic: Topic) -> String {
            var parts = ["T\(topic.id) \"\(title(topic))\"", NotesCLI.span(topic.firstLineAt, topic.lastLineAt), names(in: topic.id)]
            if !topic.isClosed {
                parts.append("still going")
            } else if notes[topic.id] == nil {
                parts.append("no note yet")
            }
            return parts.joined(separator: " · ")
        }

        private func names(in topicId: Int) -> String {
            let people = people(in: topicId)
            let named = people.filter { $0.handle?.hasPrefix("S") == true }.map { $0.name + ($0.isMe ? " (me)" : "") }
            let unknown = people.count - named.count
            let parts = named + (unknown > 0 ? ["\(unknown) unknown voice\(unknown == 1 ? "" : "s")"] : [])
            return parts.isEmpty ? "nobody identified" : parts.joined(separator: ", ")
        }

        private func day(_ date: Date) -> String {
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
        private func flatten(_ text: String) -> String {
            text.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces).replacing(#/^(#+|-)\s+/#, with: "") }
                .filter { !$0.isEmpty }.joined(separator: " / ")
        }
    }
}
