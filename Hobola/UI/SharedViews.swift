import SwiftUI

/// A space or folder on the notes server: its folders, then its notes by day.
struct SharedSpaceView: View {
    let model: AppModel
    let spaceId: String
    let folderId: String?

    @Environment(Navigation.self) private var navigation
    @State private var notes: [SharedNoteSummary]?
    @State private var error: String?

    var body: some View {
        let sharing = model.sharing
        let space = sharing.space(spaceId)
        Page(centered: true) {
            VStack(alignment: .leading, spacing: 8) {
                if let folderId, let space {
                    Text(space.path(to: space.folders.first { $0.id == folderId }?.parentId))
                        .font(Theme.body)
                        .foregroundStyle(.secondary)
                }
                Text(space.map { s in folderId.flatMap { id in s.folders.first { $0.id == id }?.name } ?? s.name } ?? "Space")
                    .font(Theme.pageTitle)
                    .tracking(-0.68)
            }
            .padding(.top, 12)

            if let space {
                let folders = space.children(of: folderId)
                if !folders.isEmpty {
                    FlowLayout(spacing: 8, lineSpacing: 8) {
                        ForEach(folders) { folder in
                            Button {
                                navigation.push(.sharedSpace(spaceId, folder: folder.id))
                            } label: {
                                Label(folder.name, systemImage: "folder")
                                    .font(Theme.body)
                                    .padding(.horizontal, 12)
                                    .frame(height: 32)
                                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 32)
                }
            }

            Group {
                if let notes {
                    SharedNoteList(model: model, notes: notes.filter { $0.folderId == folderId })
                } else if let error {
                    Text(error).font(Theme.body).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .padding(.top, 40)
        }
        .task(id: "\(spaceId)/\(folderId ?? "")") {
            do {
                notes = try await sharing.notes(inSpace: spaceId)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

private struct SharedNoteList: View {
    let model: AppModel
    let notes: [SharedNoteSummary]

    var body: some View {
        let days = Dictionary(grouping: notes) { Calendar.current.startOfDay(for: $0.startedAt) }
        VStack(alignment: .leading, spacing: 24) {
            if notes.isEmpty {
                Text("No notes yet")
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
            }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                VStack(alignment: .leading, spacing: 4) {
                    Text(Format.day(day))
                        .font(Theme.headline)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 4)
                    ForEach(days[day] ?? []) { note in
                        SharedNoteRow(model: model, note: note)
                    }
                }
            }
        }
    }
}

private struct SharedNoteRow: View {
    let model: AppModel
    let note: SharedNoteSummary

    @Environment(Navigation.self) private var navigation
    @State private var isHovering = false

    var body: some View {
        let mine = note.ownerId == model.sharing.me?.user.id
        Button {
            // Your own notes open as they are on this Mac, with their audio.
            if mine, let threadId = model.sharing.published.first(where: { $0.value.id == note.id })?.key,
                model.library.thread(threadId) != nil
            {
                navigation.push(.note(threadId))
            } else {
                navigation.push(.sharedNote(note.id))
            }
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(note.title)
                        .font(Theme.headline)
                    Text(([mine ? nil : note.ownerName] + [note.people.joined(separator: ", ")])
                        .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 16)
                Text("\(Format.time(note.startedAt)) · \(Format.duration(TimeInterval(note.durationSeconds)))")
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .frame(height: 52)
            .background(isHovering ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// Someone else's published note, read from the server. Like a local note,
/// with the transcript beside it but no audio.
struct SharedNoteView: View {
    let model: AppModel
    let noteId: String

    @Environment(Navigation.self) private var navigation
    @State private var note: SharedNote?
    @State private var error: String?

    var body: some View {
        HStack(spacing: 0) {
            Page(showsBack: true, backTitle: navigation.backTitle(model.library, model), centered: true) {
                if let note {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(note.title)
                            .font(Theme.pageTitle)
                            .tracking(-0.68)
                            .textSelection(.enabled)
                        Text(meta(note))
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                    NoteMarkdown(markdown: note.body) { Self.resolve($0, in: note) }
                        .padding(.top, 40)
                } else if let error {
                    Text(error).font(Theme.body).foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(minWidth: 360)
            .overlay(alignment: .topTrailing) {
                if note != nil {
                    Button {
                        NSWorkspace.shared.open(NotesServer.url("/notes/\(noteId)"))
                    } label: {
                        Image(systemName: "safari")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Open in Browser")
                    .frame(height: 52)
                    .padding(.trailing, 24)
                }
            }

            if let note, !note.transcript.isEmpty {
                SharedTranscript(note: note)
                    .frame(width: 380)
            }
        }
        .task(id: noteId) {
            do {
                note = try await model.sharing.note(noteId)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// "Mon 12 Oct, 1:14 AM · 46m · Jeffrey, Priya · Moulik's note".
    private func meta(_ note: SharedNote) -> String {
        let people = note.people.filter { $0.handle.hasPrefix("S") }.map(\.name)
        var parts = ["\(Format.dayAndTime(note.startedAt)) · \(Format.duration(TimeInterval(note.durationSeconds)))"]
        if !people.isEmpty { parts.append(people.joined(separator: ", ")) }
        parts.append(note.spaceName)
        return parts.joined(separator: " · ")
    }

    /// `@S2` as the person's name, and links to other published notes as links in the app.
    static func resolve(_ text: String, in note: SharedNote) -> String {
        var text = text.replacing(#/@(S\d+|U-[0-9a-f]{4})/#) { match in
            note.person(String(match.1))?.name ?? "someone"
        }
        text = text.replacing(#/\]\(/notes/([0-9a-f-]+)\)/#) { match in
            "](hobola://shared-note/\(match.1))"
        }
        return text
    }
}

private struct SharedTranscript: View {
    let note: SharedNote

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Transcript")
                .font(Theme.headline)
                .padding(.horizontal, 24)
                .frame(height: 52)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(note.transcript, id: \.start) { conversation in
                        VStack(alignment: .leading, spacing: 12) {
                            Text("\(Format.dayAndTime(conversation.start)) · \(Format.minutes(max(conversation.end.timeIntervalSince(conversation.start), 60)))")
                                .font(Theme.subheadlineBold)
                                .foregroundStyle(.secondary)
                            ForEach(Array(runs(conversation).enumerated()), id: \.offset) { _, run in
                                let person = note.person(run.speaker)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(person?.name ?? "Unknown")
                                        .font(Theme.subheadlineBold)
                                        .foregroundStyle(.secondary)
                                    ForEach(Array(run.lines.enumerated()), id: \.offset) { _, line in
                                        Text(line.text)
                                            .font(Theme.body)
                                            .lineSpacing(3)
                                            .foregroundStyle(line.aside ? .secondary : .primary)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.paneBackground)
        .overlay(alignment: .leading) { Theme.separator.frame(width: 1) }
    }

    private func runs(_ conversation: SharedNote.Conversation) -> [(speaker: String?, lines: [SharedNote.Line])] {
        var runs: [(speaker: String?, lines: [SharedNote.Line])] = []
        for line in conversation.lines {
            if let last = runs.last, last.speaker == line.speaker {
                runs[runs.count - 1].lines.append(line)
            } else {
                runs.append((line.speaker, [line]))
            }
        }
        return runs
    }
}
