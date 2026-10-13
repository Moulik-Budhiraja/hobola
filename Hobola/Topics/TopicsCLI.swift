import Foundation

/// The `./topics` command the segmenter agent runs in its working folder. It is
/// the Hobola binary started as `Hobola topics <command> ...`, and it reads and
/// writes `state.json` in the current directory.
enum TopicsCLI {
    static let usage = """
        Usage: ./topics <command> [options]

          status                         This run's regions, the open topic and recent topics.
          list [--recent N]              Topics with their line ranges and links.
          show <topic>                   One topic in full.
          extend --to <line>             Assign unassigned lines up to <line> to the open topic.
          new --from <line> --title "<title>" --description "<text>" [--continues <topic>]
                                         Start a new topic at <line> and close the open one.
          aside --from <line> --to <line> --note "<what it was about>"
                                         Mark lines inside the open topic as an aside.
          noise --from <line> --to <line> --reason "<what it was>"
                                         Mark lines as noise.
          update [<topic>] [--title "<title>"] [--description "<text>"]
                                         Change a topic's title or description.
          link <topic> --continues <earlier topic>
                                         Mark a topic as continuing an earlier one.
          check                          List anything that would stop this run from being saved.
        """

    static let stateFile = "state.json"

    static func run(_ arguments: [String]) -> Int32 {
        guard let command = arguments.first else {
            print(usage)
            return 1
        }
        let options = Options(Array(arguments.dropFirst()))
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(stateFile)

        do {
            guard let raw = try? Data(contentsOf: url) else {
                throw RunState.Failure("No \(stateFile) in this folder. Run ./topics from the run's working folder.")
            }
            var state = try TopicStore.decoder.decode(RunState.self, from: raw)
            let output: String
            var changed = true

            switch command {
            case "status":
                output = status(state)
                changed = false
            case "list":
                output = list(state, recent: Int(options.value("recent") ?? ""))
                changed = false
            case "show":
                output = try show(state, options.positional(0, name: "topic"))
                changed = false
            case "extend":
                output = try state.extend(to: options.required("to"))
            case "new":
                output = try state.newTopic(
                    from: options.required("from"), title: options.required("title"),
                    description: options.required("description"), continues: options.value("continues"))
            case "aside":
                output = try state.markAside(from: options.required("from"), to: options.required("to"), note: options.required("note"))
            case "noise":
                output = try state.markNoise(from: options.required("from"), to: options.required("to"), reason: options.required("reason"))
            case "update":
                output = try state.update(options.optionalPositional(0), title: options.value("title"), description: options.value("description"))
            case "link":
                output = try state.link(options.positional(0, name: "topic"), continues: options.required("continues"))
            case "check":
                let problems = state.problems()
                output = problems.isEmpty
                    ? "Everything in the decide region is assigned. This run can be saved."
                    : problems.map { "- \($0)" }.joined(separator: "\n")
                changed = false
                print(output)
                return problems.isEmpty ? 0 : 1
            case "help", "--help", "-h":
                print(usage)
                return 0
            default:
                throw RunState.Failure("Unknown command \"\(command)\".\n\n\(usage)")
            }

            if changed {
                try TopicStore.encoder.encode(state).write(to: url, options: .atomic)
            }
            print(output)
            return 0
        } catch let failure as RunState.Failure {
            FileHandle.standardError.write(Data("error: \(failure.description)\n".utf8))
            return 1
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            return 1
        }
    }

    // MARK: Output

    static func status(_ state: RunState) -> String {
        var out = "This run\n"
        let regions: [(RunLine.Region, String, String)] = [
            (.context, "Context", "earlier lines for reading. Lines of the open topic can still be split with ./topics new"),
            (.decide, "Decide", "assign every line"),
            (.lookahead, "Look-ahead", "read only, leave unassigned"),
        ]
        for (region, name, note) in regions {
            guard let range = state.range(region) else {
                out += "  \(name.padding(toLength: 11, withPad: " ", startingAt: 0)) none\n"
                continue
            }
            let first = state.lines[range.lowerBound]
            let last = state.lines[range.upperBound]
            out += "  \(name.padding(toLength: 11, withPad: " ", startingAt: 0)) \(first.label)–\(last.label)  "
                + "\(time(first.start, state))–\(time(last.start, state))  \(note)\n"
        }

        out += "\nOpen topic\n"
        if let open = state.openTopicId, let topic = state.topic(open) {
            out += "  " + describe(topic, state) + "\n"
            if state.openTopicHasEarlierLines {
                out += "  It also has lines from before this run's context.\n"
            }
        } else {
            out += "  none. Start the first topic with ./topics new.\n"
        }

        let closed = state.topics.filter { $0.isClosed }.suffix(8)
        if !closed.isEmpty {
            out += "\nRecent closed topics\n"
            for topic in closed { out += "  " + describe(topic, state) + "\n" }
        }

        if let decide = state.range(.decide) {
            let unassigned = decide.filter { state.lines[$0].assignment == nil }.map { state.lines[$0].label }
            out += "\nUnassigned in the decide region: \(unassigned.isEmpty ? "none" : RunState.compact(unassigned))\n"
        }
        return out
    }

    static func list(_ state: RunState, recent: Int?) -> String {
        let topics = recent.map { Array(state.topics.suffix($0)) } ?? state.topics
        guard !topics.isEmpty else { return "No topics yet." }
        return topics.map { describe($0, state) }.joined(separator: "\n")
    }

    static func show(_ state: RunState, _ text: String) throws -> String {
        let id = try state.topicId(from: text)
        guard let topic = state.topic(id) else { throw RunState.Failure("There is no topic \(text).") }
        var out = describe(topic, state) + "\n"
        out += state.editableTopicIds.contains(id) ? "Can be changed in this run.\n" : "Closed before this run, so it is final.\n"

        var groups: [(String, [String])] = []
        for line in state.lines where line.assignment?.topic == id {
            let key = line.assignment?.kind == .aside ? "aside: \(line.assignment?.note ?? "")" : "conversation"
            if let last = groups.last, last.0 == key {
                groups[groups.count - 1].1.append(line.label)
            } else {
                groups.append((key, [line.label]))
            }
        }
        if groups.isEmpty {
            out += "No lines in this run.\n"
        } else {
            out += "Lines in this run:\n"
            for (key, labels) in groups { out += "  \(RunState.compact(labels))  \(key)\n" }
        }
        return out
    }

    private static func describe(_ topic: Topic, _ state: RunState) -> String {
        var text = "\(topic.label) \(topic.isClosed ? "closed" : "open  ")  \(time(topic.firstLineAt, state))–\(time(topic.lastLineAt, state))  \"\(topic.title)\""
        if let continues = topic.continues { text += "  continues T\(continues)" }
        text += "\n      \(topic.description)"
        return text
    }

    private static func time(_ date: Date, _ state: RunState) -> String {
        let reference = state.range(.decide).map { state.lines[$0.lowerBound].start } ?? state.createdAt
        let sameDay = Calendar.current.isDate(date, inSameDayAs: reference)
        return date.formatted(sameDay ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day().hour().minute())
    }

    // MARK: Arguments

    struct Options {
        var positionals: [String] = []
        var flags: [String: String] = [:]

        /// `switches` are flags that take no value, like `--transcripts`.
        init(_ arguments: [String], switches: Set<String> = []) {
            var index = 0
            while index < arguments.count {
                let argument = arguments[index]
                if argument.hasPrefix("--") {
                    let name = String(argument.dropFirst(2))
                    if switches.contains(name) {
                        flags[name] = ""
                    } else if let equals = name.firstIndex(of: "=") {
                        flags[String(name[..<equals])] = String(name[name.index(after: equals)...])
                    } else if index + 1 < arguments.count {
                        flags[name] = arguments[index + 1]
                        index += 1
                    } else {
                        flags[name] = ""
                    }
                } else {
                    positionals.append(argument)
                }
                index += 1
            }
        }

        func value(_ name: String) -> String? { flags[name] }

        func has(_ name: String) -> Bool { flags[name] != nil }

        func required(_ name: String) throws -> String {
            guard let value = flags[name], !value.isEmpty else {
                throw RunState.Failure("Missing --\(name).")
            }
            return value
        }

        func positional(_ index: Int, name: String) throws -> String {
            guard index < positionals.count else { throw RunState.Failure("Missing <\(name)>.") }
            return positionals[index]
        }

        func optionalPositional(_ index: Int) -> String? {
            index < positionals.count ? positionals[index] : nil
        }
    }
}
