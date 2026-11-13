import Foundation

/// A note as Markdown for someone else to read, laid out as the Mac app's
/// export is (`NoteDocument`): the title, a line of when, how long and who,
/// the note with names written out, and the transcript if asked for.
enum NoteExport {
    static func markdown(_ note: SharedNote, includesTranscript: Bool) -> String {
        var sections = ["# \(note.title)", meta(note)]
        let body = links(NoteScreen.resolve(note.body, in: note)).trimmingCharacters(in: .whitespacesAndNewlines)
        if !body.isEmpty { sections.append(body) }
        if includesTranscript, !note.transcript.isEmpty {
            sections.append("## Transcript")
            sections += note.transcript.map { conversation($0, in: note) }
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    /// "Mon 12 Oct 2026, 2:05 PM · 44m · Jeffrey, Priya, Moulik".
    private static func meta(_ note: SharedNote) -> String {
        var parts = [span(note), Format.duration(TimeInterval(note.durationSeconds))]
        var names: [String] = []
        let people = note.people
            .filter { $0.isOwner || $0.handle.hasPrefix("S") }
            .sorted { !$0.isOwner && $1.isOwner }
        for person in people where !names.contains(person.name) { names.append(person.name) }
        if !names.isEmpty { parts.append(names.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    /// One day with its time, or the first day to the last for a note that carried on.
    private static func span(_ note: SharedNote) -> String {
        let start = note.startedAt
        let last = note.transcript.map(\.start).max() ?? start
        let calendar = Calendar.current
        if calendar.isDate(start, inSameDayAs: last) {
            return "\(day(start)), \(Format.time(start))"
        }
        let sameYear = calendar.component(.year, from: start) == calendar.component(.year, from: last)
        return "\(sameYear ? Format.shortDay(start) : day(start)) – \(day(last))"
    }

    /// "Mon 12 Oct 2026".
    private static func day(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
    }

    /// Links to other notes are written from the website's root, which only
    /// works on the website, so they get its address.
    private static func links(_ text: String) -> String {
        text.replacing(#/\]\((/notes/[^)\s]+)\)/#) { match in
            "](\(NotesServer.url(String(match.1)).absoluteString))"
        }
    }

    /// A heading with when it started, then each person's run of lines.
    /// Asides are in italics.
    private static func conversation(_ conversation: SharedNote.Conversation, in note: SharedNote) -> String {
        var runs: [[SharedNote.Line]] = []
        for line in conversation.lines {
            if let last = runs.last?.last, last.speaker == line.speaker {
                runs[runs.count - 1].append(line)
            } else {
                runs.append([line])
            }
        }
        let length = max(conversation.end.timeIntervalSince(conversation.start), 60)
        let heading = "### \(day(conversation.start)), \(Format.time(conversation.start)) · \(Format.minutes(length))"
        let paragraphs = runs.map { run in
            let name = note.person(run[0].speaker)?.name ?? "Unknown"
            let text = run.map { $0.aside ? "*\($0.text)*" : $0.text }.joined(separator: " ")
            return "**\(name)** · \(Format.time(run[0].start))\n\(text)"
        }
        return ([heading] + paragraphs).joined(separator: "\n\n")
    }
}
