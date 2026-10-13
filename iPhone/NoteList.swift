import SwiftUI

/// The newest notes from My notes and every space.
struct HomeView: View {
    @Environment(Library.self) private var library

    var body: some View {
        Feed(title: "Home") {
            NoteSections(scope: .recent)
        }
        .refreshable { await library.load(.recent) }
        .task { await library.load(.recent) }
    }
}

/// Every note this person's Macs have synced, wherever it's filed.
struct MyNotesView: View {
    @Environment(Library.self) private var library

    var body: some View {
        let notes = library.lists[.mine]
        Feed(title: "My notes", meta: notes.map(summary) ?? []) {
            NoteSections(scope: .mine)
        }
        .refreshable { await library.load(.mine) }
        .task { await library.load(.mine) }
    }

    private func summary(_ notes: [SharedNoteSummary]) -> [(icon: String, text: String)] {
        let people = Set(notes.flatMap(\.people)).count
        return [("note.text", plural(notes.count, "note")), ("person.2", plural(people, "person", "people"))]
    }
}

/// A page laid out like Granola's: a large serif title at the top left, then
/// rows with air between them. The type, colours and rows are the Mac app's.
struct Feed<Content: View>: View {
    let title: String
    /// Counts under the title, as the Mac app shows them: "3 notes", "2 people".
    var meta: [(icon: String, text: String)] = []
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(title)
                        .font(Theme.pageTitle)
                        .tracking(-0.68)
                        .lineLimit(2)
                    if !meta.isEmpty {
                        HStack(spacing: 12) {
                            ForEach(meta, id: \.text) { item in
                                Label(item.text, systemImage: item.icon)
                                    .labelStyle(MetaLabelStyle())
                            }
                        }
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 16)
                content
            }
            .padding(.horizontal, 20)
            // Room for the record button.
            .padding(.bottom, 120)
        }
        .background(Theme.background)
        // The title is on the page, so the bar only keeps it for the back button.
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) }
        }
    }
}

private struct MetaLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}

/// A day's or a group's name above its rows.
struct FeedHeader: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(Theme.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 24)
            .padding(.bottom, 4)
    }
}

/// Notes grouped by the day they started, newest first.
struct NoteSections: View {
    let scope: NoteScope
    /// The space or folder the list is in. Notes filed elsewhere, such as
    /// in a folder inside it, say where.
    var here: Place?

    @Environment(Library.self) private var library

    var body: some View {
        if let notes = library.lists[scope] {
            if notes.isEmpty {
                Text("No notes yet")
                    .foregroundStyle(.secondary)
                    .padding(.top, 12)
            }
            let days = Dictionary(grouping: notes) { Calendar.current.startOfDay(for: $0.startedAt) }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                FeedHeader(Format.day(day))
                ForEach(days[day] ?? []) { note in
                    NoteRow(note: note, here: here)
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
        }
    }
}

/// The Mac app's 52 pt row: who was there, the title, their names, and the
/// time, with where it's filed under the time when that isn't this list.
/// The owner can move it or copy a link from its menu.
struct NoteRow: View {
    let note: SharedNoteSummary
    var here: Place?

    @Environment(Library.self) private var library
    @State private var moving = false

    var body: some View {
        let mine = note.ownerId == library.me?.user.id
        NavigationLink(value: Route.note(note.id)) {
            HStack(spacing: 12) {
                FaceStack(faces: note.faces ?? [])
                VStack(alignment: .leading, spacing: 2) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(note.title)
                            .font(Theme.headline)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Text(Format.time(note.startedAt))
                            .font(Theme.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 8) {
                        Text(subtitle(mine: mine))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if let place = placeName {
                            HStack(spacing: 4) {
                                Image(systemName: place.icon).imageScale(.small)
                                Text(place.name)
                            }
                            .lineLimit(1)
                            .layoutPriority(-1)
                        }
                    }
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 52)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if mine {
                Button("Move…", systemImage: "folder") { moving = true }
                CopyLinkMenu(noteId: note.id, inSpace: note.spaceId != nil)
            }
        } preview: {
            NotePreview(note: note)
        }
        .sheet(isPresented: $moving) {
            MoveSheet(noteId: note.id, place: Place(spaceId: note.spaceId, folderId: note.folderId))
        }
    }

    private func subtitle(mine: Bool) -> String {
        if !note.people.isEmpty { return note.people.joined(separator: ", ") }
        return mine ? "Me" : note.ownerName ?? ""
    }

    /// Where the note is filed, when that isn't the list it's in.
    private var placeName: (name: String, icon: String)? {
        guard let spaceId = note.spaceId, let space = library.space(spaceId) else { return nil }
        if here?.spaceId == note.spaceId && here?.folderId == note.folderId { return nil }
        if let folderId = note.folderId, let folder = space.folders.first(where: { $0.id == folderId }) {
            return (folder.name, folder.restricted == true ? "lock" : "folder")
        }
        return (space.name, "person.2")
    }
}

/// A folder or place: its symbol in a soft circle, the name and a count, as
/// the Mac app's folder rows.
struct PlaceRow: View {
    let title: String
    let systemName: String
    var count: Int?

    var body: some View {
        HStack(spacing: 12) {
            IconCircle(systemName: systemName)
            Text(title)
                .font(Theme.headline)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let count, count > 0 {
                Text("\(count)")
                    .font(Theme.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }
}

/// What a long press shows before the menu.
private struct NotePreview: View {
    let note: SharedNoteSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(note.title)
                .font(Theme.noteTitle)
            Text("\(Format.dayAndTime(note.startedAt)) · \(Format.duration(TimeInterval(note.durationSeconds)))")
                .font(Theme.subheadline)
                .foregroundStyle(.secondary)
            if !note.people.isEmpty {
                Text(note.people.joined(separator: ", "))
                    .font(Theme.subheadline)
            }
        }
        .padding(20)
        .frame(width: 320, alignment: .leading)
    }
}
