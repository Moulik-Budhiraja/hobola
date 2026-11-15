import AppKit
import UniformTypeIdentifiers

extension AppModel {
    /// Writes out a note's handles: `@S2` as the person's name now, as
    /// `names` calls them, and `[[T42]]` as whatever `link` makes of the
    /// linked note's title.
    func resolvingHandles(
        _ text: String, names: Names, link: (_ topicId: Int, _ title: String) -> String
    ) -> String {
        var text = text.replacing(#/\[\[T(\d+)\]\]/#) { match in
            guard let id = Int(match.1) else { return String(match.0) }
            return link(id, notes[id]?.title ?? topics.first { $0.id == id }?.title ?? "T\(id)")
        }
        text = text.replacing(#/@(S(\d+)|U-([0-9a-f]{4}))/#) { match in
            if let profile = profile(numbered: match.2) {
                return names.name(speaker(for: profile.id) ?? profile)
            }
            return "someone"
        }
        return text
    }

    /// What everyone in a thread is called in it: the people who talked and
    /// anyone its notes mention.
    func names(for thread: Library.Thread) -> Names {
        Self.names(for: thread, speakers: speakers)
    }

    /// The same from a copy of the speakers, for work off the main thread.
    nonisolated static func names(for thread: Library.Thread, speakers: [UUID: SpeakerProfile]) -> Names {
        var people = thread.people
        for body in thread.parts.compactMap({ $0.note?.body }) {
            for match in body.matches(of: #/@S(\d+)/#) {
                guard let number = Int(match.1), let profile = speakers.values.first(where: { $0.number == number })
                else { continue }
                people.append(speaker(for: profile.id, in: speakers) ?? profile)
            }
        }
        return Names(people)
    }

    private func profile(numbered number: Substring?) -> SpeakerProfile? {
        guard let number = number.flatMap({ Int($0) }) else { return nil }
        return speakers.values.first { $0.number == number }
    }
}

/// A note as Markdown for someone else to read: names and note titles
/// written out, dates in full, and the transcript if asked for.
struct NoteDocument {
    let title: String
    let markdown: String

    static let contentType = UTType("net.daringfireball.markdown") ?? .plainText

    @MainActor
    init(thread: Library.Thread, model: AppModel, includesTranscript: Bool) {
        title = thread.title
        let names = model.names(for: thread)
        var sections = ["# \(thread.title)", Self.meta(thread, names: names)]
        if let body = thread.parts.last?.note?.body {
            let resolved = model.resolvingHandles(body, names: names) { _, title in title }
            sections.append(resolved.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if includesTranscript, !thread.conversations.isEmpty {
            sections.append("## Transcript")
            sections += thread.conversations.map { Self.conversation($0, names: names) }
        }
        markdown = sections.joined(separator: "\n\n") + "\n"
    }

    /// "Mon 12 Oct 2026, 2:05 PM · 44m · Jeffrey, Priya, Moulik".
    private static func meta(_ thread: Library.Thread, names: Names) -> String {
        var parts = [Self.span(thread), Format.duration(thread.duration)]
        let names = thread.people.compactMap { $0.map(names.name) }
        if !names.isEmpty { parts.append(names.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }

    private static func span(_ thread: Library.Thread) -> String {
        let calendar = Calendar.current
        if calendar.isDate(thread.start, inSameDayAs: thread.lastTalked) {
            return "\(day(thread.start)), \(Format.time(thread.start))"
        }
        let sameYear = calendar.component(.year, from: thread.start) == calendar.component(.year, from: thread.lastTalked)
        let start = sameYear ? Format.shortDay(thread.start) : day(thread.start)
        return "\(start) – \(day(thread.lastTalked))"
    }

    /// "Mon 12 Oct 2026".
    private static func day(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).year())
    }

    /// A heading with when it started, then each person's run of lines.
    /// Asides are in italics.
    private static func conversation(_ conversation: Library.Conversation, names: Names) -> String {
        var runs: [[Library.Line]] = []
        for line in conversation.lines {
            if let last = runs.last?.last, last.speaker?.id == line.speaker?.id {
                runs[runs.count - 1].append(line)
            } else {
                runs.append([line])
            }
        }
        let heading = "### \(day(conversation.start)), \(Format.time(conversation.start)) · \(Format.minutes(conversation.duration))"
        let paragraphs = runs.map { run in
            let name = names.name(run[0].speaker)
            let text = run.map { $0.isAside ? "*\($0.text)*" : $0.text }.joined(separator: " ")
            return "**\(name)** · \(Format.time(run[0].start))\n\(text)"
        }
        return ([heading] + paragraphs).joined(separator: "\n\n")
    }

    /// The title, safe to use as a file name.
    var fileName: String {
        let cleaned = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return (cleaned.isEmpty ? "Note" : cleaned) + ".md"
    }

    func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
    }

    /// Asks where to save it, as a sheet on `window`.
    @MainActor
    func export(from window: NSWindow?) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.allowedContentTypes = [Self.contentType]
        panel.canCreateDirectories = true
        let save = { (response: NSApplication.ModalResponse) in
            guard response == .OK, let url = panel.url else { return }
            try? markdown.write(to: url, atomically: true, encoding: .utf8)
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: save) } else { save(panel.runModal()) }
    }

    /// Writes it to a fresh temporary folder, for the share sheet. Each share
    /// clears the files from the one before.
    func temporaryFile() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Shared notes", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        let url = folder.appendingPathComponent(UUID().uuidString, isDirectory: true).appendingPathComponent(fileName)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try markdown.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// Shows the share sheet below `view`, offering the Markdown file.
    func share(from view: NSView) {
        guard let url = try? temporaryFile() else { return }
        NSSharingServicePicker(items: [url]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }
}
