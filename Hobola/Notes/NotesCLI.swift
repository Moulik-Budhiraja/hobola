import Foundation

/// Everything one note writer run can look at. The app writes it into the run's
/// working folder as `context.json`. The agent reads it only through `./notes`.
struct NoteRunContext: Codable {
    struct Line: Codable {
        let label: String
        let segmentId: UUID
        let start: Date
        let isAside: Bool
    }

    struct Participant: Codable {
        let handle: String?
        let name: String
        let isMe: Bool
        let lineCount: Int
    }

    let topic: Topic
    let lines: [Line]
    let participants: [Participant]
    /// All topics, for links and continuation chains.
    let topics: [Topic]
    /// Every note written so far.
    let notes: [Note]
    /// Rendered transcripts of the topics in the chain and the most recent
    /// ones, keyed by topic ID.
    let transcripts: [String: String]
    /// Names and terms learned so far.
    let vocabulary: [VocabularyTerm]
}

/// The `./notes` command the note writer agent runs in its working folder. It
/// is the Hobola binary started as `Hobola notes <command> ...`.
enum NotesCLI {
    static let usage = """
        Usage: ./notes <command> [options]

          topic                          The topic you are writing.
          chain                          Notes of the topics this one continues, most recent first.
          show <topic>                   Another topic's note.
          transcript <topic>             Another topic's transcript lines.
          search "<query>" [--limit N]   Search earlier notes.
          flag-speaker <line> "<reason>" Report a speaker label that looks wrong.
          words                          Names and terms the transcriber gets wrong.
          word "<word>" ["<heard as>"...] Add a name or term, with how it was misheard.
          check                          Check note.md.
        """

    static let contextFile = "context.json"
    static let flagsFile = "flags.json"
    static let wordsFile = "words.json"
    static let noteFile = "note.md"

    struct Flag: Codable {
        let label: String
        let reason: String
    }

    static func run(_ arguments: [String]) -> Int32 {
        guard let command = arguments.first else {
            print(usage)
            return 1
        }
        let options = TopicsCLI.Options(Array(arguments.dropFirst()))
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)

        do {
            guard let raw = try? Data(contentsOf: folder.appendingPathComponent(contextFile)) else {
                throw RunState.Failure("No \(contextFile) in this folder. Run ./notes from the run's working folder.")
            }
            let context = try TopicStore.decoder.decode(NoteRunContext.self, from: raw)

            switch command {
            case "topic":
                print(topic(context))
            case "chain":
                print(chain(context))
            case "show":
                let id = try topicId(options.positional(0, name: "topic"), context)
                guard let note = context.notes.first(where: { $0.topicId == id }) else {
                    throw RunState.Failure("T\(id) has no note yet.")
                }
                print(render(note, context))
            case "transcript":
                let id = try topicId(options.positional(0, name: "topic"), context)
                guard let text = context.transcripts[String(id)] else {
                    throw RunState.Failure("T\(id)'s transcript isn't included in this run. Use ./notes show T\(id) for its note.")
                }
                print(text)
            case "search":
                print(search(context, query: try options.positional(0, name: "query"), limit: Int(options.value("limit") ?? "") ?? 10))
            case "flag-speaker":
                let label = try options.positional(0, name: "line").uppercased()
                let reason = try options.positional(1, name: "reason")
                guard context.lines.contains(where: { $0.label == label }) else {
                    throw RunState.Failure("There is no line \(label) in topic.txt.")
                }
                let url = folder.appendingPathComponent(flagsFile)
                var flags = (try? JSONDecoder().decode([Flag].self, from: Data(contentsOf: url))) ?? []
                flags.append(Flag(label: label, reason: reason))
                try JSONEncoder().encode(flags).write(to: url, options: .atomic)
                print("Flagged \(label).")
            case "words":
                let added = (try? TopicStore.decoder.decode(
                    [VocabularyTerm].self, from: Data(contentsOf: folder.appendingPathComponent(wordsFile)))) ?? []
                let listing = Vocabulary.listing(context.vocabulary + added)
                print(listing.isEmpty ? "No words yet." : listing)
            case "word":
                let term = try options.positional(0, name: "word")
                guard let cleaned = Vocabulary.clean(VocabularyTerm(term: term, heard: Array(options.positionals.dropFirst())))
                else {
                    throw RunState.Failure("\"\(term)\" is too long for a name or term. Add the word itself, not a phrase.")
                }
                let url = folder.appendingPathComponent(wordsFile)
                var words = (try? TopicStore.decoder.decode([VocabularyTerm].self, from: Data(contentsOf: url))) ?? []
                words.append(cleaned)
                try TopicStore.encoder.encode(words).write(to: url, options: .atomic)
                print("Added \(cleaned.term)\(cleaned.heard.isEmpty ? "" : ", heard as \(cleaned.heard.joined(separator: ", "))").")
            case "check":
                let problems = check(folder: folder, context: context)
                print(problems.isEmpty ? "note.md looks good." : problems.map { "- \($0)" }.joined(separator: "\n"))
                return problems.isEmpty ? 0 : 1
            case "help", "--help", "-h":
                print(usage)
            default:
                throw RunState.Failure("Unknown command \"\(command)\".\n\n\(usage)")
            }
            return 0
        } catch let failure as RunState.Failure {
            FileHandle.standardError.write(Data("error: \(failure.description)\n".utf8))
            return 1
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            return 1
        }
    }

    // MARK: Commands

    static func topic(_ context: NoteRunContext) -> String {
        let topic = context.topic
        var out = "T\(topic.id) \"\(topic.title)\"\n\(topic.description)\n\n"
        out += "When: \(span(topic.firstLineAt, topic.lastLineAt))\n"
        out += "People:\n"
        for person in context.participants {
            let handle = person.handle.map { "@\($0)" } ?? "?"
            out += "  \(handle)  \(person.name)\(person.isMe ? " (the owner)" : "")  \(person.lineCount) line\(person.lineCount == 1 ? "" : "s")\n"
        }
        if let continues = topic.continues {
            let earlier = context.topics.first { $0.id == continues }
            let hasNote = context.notes.contains { $0.topicId == continues }
            out += "Continues: T\(continues) \"\(earlier?.title ?? "")\"\(hasNote ? ". Read it with ./notes chain." : " (no note yet)")\n"
        }
        let asides = context.lines.filter(\.isAside).count
        out += "Transcript: topic.txt, \(context.lines.first?.label ?? "-")–\(context.lines.last?.label ?? "-")"
        out += asides > 0 ? ", \(asides) aside line\(asides == 1 ? "" : "s") marked (aside)\n" : "\n"
        return out
    }

    static func chain(_ context: NoteRunContext) -> String {
        var out: [String] = []
        var next = context.topic.continues
        var seen: Set<Int> = []
        while let id = next, !seen.contains(id) {
            seen.insert(id)
            let topic = context.topics.first { $0.id == id }
            if let note = context.notes.first(where: { $0.topicId == id }) {
                out.append(render(note, context))
            } else {
                out.append("T\(id) \"\(topic?.title ?? "")\" has no note yet.")
            }
            next = topic?.continues
        }
        return out.isEmpty ? "This topic doesn't continue an earlier one." : out.joined(separator: "\n\n")
    }

    static func search(_ context: NoteRunContext, query: String, limit: Int) -> String {
        let words = query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.isEmpty else { return "Give some words to search for." }
        var hits: [(score: Int, text: String)] = []
        for note in context.notes where note.topicId != context.topic.id {
            let lines = ([note.title] + note.body.split(separator: "\n").map(String.init))
            var score = 0
            var matching: [String] = []
            for line in lines {
                let lower = line.lowercased()
                let count = words.filter { lower.contains($0) }.count
                if count > 0 {
                    score += count
                    if matching.count < 3 { matching.append(line.trimmingCharacters(in: .whitespaces)) }
                }
            }
            guard score > 0 else { continue }
            let topic = context.topics.first { $0.id == note.topicId }
            let date = topic.map { $0.firstLineAt.formatted(.dateTime.month(.abbreviated).day()) } ?? ""
            hits.append((score, "T\(note.topicId) \"\(note.title)\" (\(date))\n" + matching.map { "    \($0)" }.joined(separator: "\n")))
        }
        guard !hits.isEmpty else { return "No notes match \"\(query)\"." }
        return hits.sorted { $0.score > $1.score }.prefix(limit).map(\.text).joined(separator: "\n")
    }

    /// Problems that stop the app from saving the note.
    static func check(folder: URL, context: NoteRunContext) -> [String] {
        guard let text = try? String(contentsOf: folder.appendingPathComponent(noteFile), encoding: .utf8) else {
            return ["There is no note.md. Write the note there."]
        }
        guard let parsed = parse(text) else {
            return ["note.md must start with the title as a level 1 heading, like \"# How Hobola should split notes\"."]
        }
        var problems: [String] = []
        if parsed.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            problems.append("The note has a title but no body.")
        }
        let handles = Set(context.participants.compactMap(\.handle))
        for match in parsed.body.matches(of: #/@(S\d+|U-[0-9a-f]{4})/#) where !handles.contains(String(match.1)) {
            problems.append("@\(match.1) isn't a speaker in this topic. Speakers: \(handles.sorted().map { "@\($0)" }.joined(separator: ", ")).")
        }
        let topicIds = Set(context.topics.map(\.id))
        for match in parsed.body.matches(of: #/\[\[T(\d+)\]\]/#) {
            let id = Int(match.1) ?? -1
            if id == context.topic.id {
                problems.append("[[T\(id)]] links the note to itself.")
            } else if !topicIds.contains(id) {
                problems.append("[[T\(id)]] isn't a topic.")
            }
        }
        // Names go through handles so a rename fixes every note.
        for person in context.participants {
            guard let handle = person.handle, person.name.count >= 3,
                person.name != "Me", person.name != "Unknown voice", !person.name.hasPrefix("Speaker ")
            else { continue }
            let name = NSRegularExpression.escapedPattern(for: person.name)
            if parsed.body.range(of: "\\b\(name)\\b", options: [.regularExpression, .caseInsensitive]) != nil {
                problems.append("Write @\(handle) instead of the name \"\(person.name)\".")
            }
        }
        return problems
    }

    // MARK: Helpers

    /// Title and body from note.md, or nil when it doesn't start with `# Title`.
    static func parse(_ text: String) -> (title: String, body: String)? {
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        while let first = lines.first, first.trimmingCharacters(in: .whitespaces).isEmpty { lines.removeFirst() }
        guard let first = lines.first, first.hasPrefix("# ") else { return nil }
        let title = first.dropFirst(2).trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return nil }
        return (title, lines.dropFirst().joined(separator: "\n").trimmingCharacters(in: .newlines))
    }

    private static func render(_ note: Note, _ context: NoteRunContext) -> String {
        let topic = context.topics.first { $0.id == note.topicId }
        let when = topic.map { span($0.firstLineAt, $0.lastLineAt) } ?? ""
        return "== T\(note.topicId) \"\(note.title)\" (\(when)) ==\n\(note.body)"
    }

    private static func topicId(_ text: String, _ context: NoteRunContext) throws -> Int {
        let digits = text.uppercased().hasPrefix("T") ? String(text.dropFirst()) : text
        guard let id = Int(digits), context.topics.contains(where: { $0.id == id }) else {
            throw RunState.Failure("There is no topic \(text).")
        }
        return id
    }

    static func span(_ start: Date, _ end: Date) -> String {
        let day = start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
        let from = start.formatted(.dateTime.hour().minute())
        if Calendar.current.isDate(start, inSameDayAs: end) {
            return "\(day), \(from)–\(end.formatted(.dateTime.hour().minute()))"
        }
        return "\(day), \(from) – \(end.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))"
    }
}
