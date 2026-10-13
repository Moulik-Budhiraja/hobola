import Foundation

/// The workspace's notes in the `hobola` command, read from the copy the app keeps.
extension HobolaCLI.Library {
    struct SharedLine {
        let label: String
        let start: Date
        let end: Date
        let isAside: Bool
        /// `[S2 Moulik]`, as transcripts on this Mac tag speakers.
        let tag: String
        let text: String
    }

    /// Every line of a workspace note's transcript, numbered L1 on in order.
    func sharedLines(_ note: SharedNote) -> [SharedLine] {
        var out: [SharedLine] = []
        for conversation in note.transcript {
            for (index, line) in conversation.lines.enumerated() {
                let next = conversation.lines.indices.contains(index + 1) ? conversation.lines[index + 1].start : conversation.end
                out.append(
                    SharedLine(
                        label: "L\(out.count + 1)", start: line.start, end: max(line.start, next), isAside: line.aside,
                        tag: tag(line.speaker, in: note), text: line.text))
            }
        }
        return out
    }

    func show(_ note: SharedNote) -> String {
        let item = HobolaCLI.Item.shared(note)
        let count = sharedLines(note).count
        var out = "# \(note.title)\n"
        out += "\(id(item)) · \(NotesCLI.span(item.start, item.end)) · \(place(of: note))\n"
        out += "People: \(names(in: note))\n"
        out += "Link: \(link(item))\n"
        out += "On the web: \(NotesServer.url("/notes/\(note.id)").absoluteString)\n"
        out += "Transcript: \(count) line\(count == 1 ? "" : "s"), hobola transcript \(id(item))\n\n"
        out += resolve(note.body, in: note)
        return out
    }

    /// Who was there, everyone else before the owner.
    func names(in note: SharedNote) -> String {
        let numbered = note.people.filter { $0.handle.hasPrefix("S") }
        let shown = numbered.filter { !$0.isOwner } + numbered.filter(\.isOwner)
        let named = shown.map { $0.name + (isMe($0) ? " (me)" : "") }
        return named.isEmpty ? "nobody identified" : named.joined(separator: ", ")
    }

    /// `Jeffrey's note in Proletic / Team meetings`, or `your note in My notes`.
    func place(of note: SharedNote) -> String {
        let whose = note.ownerId == myId ? "your note" : "\(note.ownerName.split(separator: " ").first ?? "")'s note"
        guard let spaceId = note.spaceId else { return "\(whose) in My notes" }
        let space = me?.spaces.first { $0.id == spaceId }
        return "\(whose) in \(space?.path(to: note.folderId) ?? note.spaceName ?? "a space")"
    }

    /// A workspace note's body with `@S2` written as the person's name, and
    /// links to other notes as their title and ID, like `"Deck plan" (W-1a2b3c4d)`.
    func resolve(_ body: String, in note: SharedNote) -> String {
        body.replacing(#/@(S\d+|U-[0-9a-f]{4})/#) { match in
            note.person(String(match.1))?.name ?? "Unknown voice"
        }
        .replacing(#/\[([^\]]*)\]\(/notes/([0-9a-f-]+)\)/#) { match in
            let target = String(match.2)
            if let linked = workspace.first(where: { $0.id == target }) {
                return "\"\(match.1)\" (\(id(.shared(linked))))"
            }
            // This Mac's own notes are topics here.
            return "\"\(match.1)\"" + (topicOfCopy[target].map { " (T\($0))" } ?? "")
        }
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func tag(_ handle: String?, in note: SharedNote) -> String {
        guard let handle, let person = note.person(handle) else { return "[?]" }
        guard handle.hasPrefix("S") else { return "[\(handle) Unknown voice]" }
        return "[\(handle) \(person.name)\(isMe(person) ? " (me)" : "")]"
    }

    private func isMe(_ person: SharedNote.Person) -> Bool {
        person.memberId != nil && person.memberId == myId
    }
}
