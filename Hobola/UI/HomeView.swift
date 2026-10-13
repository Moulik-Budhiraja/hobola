import SwiftUI

/// Where notes start: notes or people.
struct HomeView: View {
    let model: AppModel
    let library: Library

    @Environment(Navigation.self) private var navigation

    var body: some View {
        let showsPeople = navigation.current == .people
        Page(centered: true) {
            HStack(spacing: 8) {
                TabPill(title: "Notes", symbol: "note.text", selected: !showsPeople) { navigation.select(.home) }
                TabPill(title: "People", symbol: "person.2", selected: showsPeople) { navigation.select(.people) }
            }
            .padding(.top, 48)

            Group {
                if showsPeople {
                    PeopleContent(model: model, library: library)
                } else {
                    NoteList(threads: library.threads)
                }
            }
            .padding(.top, 24)
        }
    }
}

/// A space's page. There's one space for now, which holds every note.
struct SpaceView: View {
    let model: AppModel
    let library: Library

    var body: some View {
        let people = Set(library.threads.flatMap(\.people).compactMap { $0?.isMe == false ? $0?.id : nil }).count
        Page(centered: true) {
            VStack(spacing: 8) {
                Text(String(model.owner?.initial ?? "M"))
                    .font(Theme.headline)
                    .frame(width: 32, height: 32)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 8))
                Text("My notes")
                    .font(Theme.pageTitle)
                    .tracking(-0.68)
                    .padding(.top, 8)
                HStack(spacing: 12) {
                    Label("\(library.threads.count) notes", systemImage: "note.text")
                    Label("\(people) \(people == 1 ? "person" : "people")", systemImage: "person.2")
                    Label("No folders", systemImage: "folder")
                }
                .font(Theme.body)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 48)

            NoteList(threads: library.threads)
                .padding(.top, 48)
        }
    }
}

private struct TabPill: View {
    let title: String
    let symbol: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(Theme.body)
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .background(selected ? Theme.selection : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.separator))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// Notes grouped by the day they were last talked about, newest first.
struct NoteList: View {
    let threads: [Library.Thread]
    /// Left out of each note's people, e.g. the person whose page this is.
    var excluding: UUID?

    var body: some View {
        let days = Dictionary(grouping: threads) { Calendar.current.startOfDay(for: $0.lastStarted) }
        VStack(alignment: .leading, spacing: 24) {
            if threads.isEmpty {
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
                    ForEach((days[day] ?? []).sorted { $0.lastStarted > $1.lastStarted }) { thread in
                        NoteRow(thread: thread, excluding: excluding)
                    }
                }
            }
        }
    }
}

/// A 52 pt row. Pointing at a sorted note shows where it's filed as a pill
/// that moves it, and a menu of links, in place of the time.
private struct NoteRow: View {
    let thread: Library.Thread
    let excluding: UUID?

    @Environment(Navigation.self) private var navigation
    @Environment(AppModel.self) private var model
    @State private var isHovering = false
    @State private var openMenus = 0

    var body: some View {
        let people = thread.people.filter { excluding == nil || $0?.id != excluding }
        let hasControls = !thread.isUnsorted && model.sharing.isSignedIn
        let showsControls = hasControls && (isHovering || openMenus > 0)
        Button {
            navigation.push(.note(thread.id))
        } label: {
            HStack(spacing: 12) {
                NoteIcon(people: people)
                VStack(alignment: .leading, spacing: 2) {
                    Text(thread.title)
                        .font(Theme.headline)
                        .foregroundStyle(thread.isUnsorted ? .secondary : .primary)
                    Text(people.isEmpty ? Format.duration(thread.duration) : people.map { $0?.displayName ?? "Unknown" }.joined(separator: ", "))
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 16)
                HStack(spacing: 16) {
                    // Where it's filed, when it's in a space, as on the website.
                    if let place = model.sharing.filedPlace(of: thread) {
                        HStack(spacing: 6) {
                            place.icon
                            Text(place.title).lineLimit(1)
                        }
                        .font(Theme.body)
                        .foregroundStyle(.secondary)
                    }
                    if thread.isLive {
                        HStack(spacing: 6) {
                            Circle().fill(Theme.live).frame(width: 6, height: 6)
                            Text("Now")
                        }
                        .font(Theme.body)
                        .foregroundStyle(Theme.live)
                    } else {
                        Text(Format.time(thread.lastStarted))
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                    }
                }
                .opacity(showsControls ? 0 : 1)
            }
            .padding(.horizontal, 8)
            .frame(height: 52)
            .background(isHovering || openMenus > 0 ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .trailing) {
            // Always there and only shown on hover: adding and removing the
            // controls while the pointer moves over the list crashed AppKit.
            if hasControls {
                HStack(spacing: 4) {
                    LocationMenu(model: model, thread: thread, onOpenChange: track)
                    RowMoreMenu(model: model, thread: thread, onOpenChange: track)
                }
                .padding(.trailing, 8)
                .opacity(showsControls ? 1 : 0)
                .allowsHitTesting(showsControls)
            }
        }
        .padding(.horizontal, -8)
        .onHover { isHovering = $0 }
    }

    /// Keeps the row lit while one of its menus is open.
    private func track(_ isOpen: Bool) {
        openMenus = max(0, openMenus + (isOpen ? 1 : -1))
    }
}

/// The main other person in a note, with a count when there are more.
private struct NoteIcon: View {
    let people: [SpeakerProfile?]

    var body: some View {
        if let first = people.first {
            Avatar(speaker: first, size: 32)
                .overlay(alignment: .bottomTrailing) {
                    if people.count > 1 {
                        Text("+\(people.count - 1)")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 3)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Theme.windowBackground, in: Capsule())
                            .offset(x: 6, y: 4)
                    }
                }
        } else {
            Image(systemName: "text.alignleft")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .frame(width: 32, height: 32)
                .background(Theme.fill, in: Circle())
        }
    }
}
