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
                    NoteList(threads: library.threads, isLoading: model.isLoadingLibrary)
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

            NoteList(threads: library.threads, isLoading: model.isLoadingLibrary)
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
/// Within a day, calls that ran straight on from one another sit together
/// under who was there (see `Library.Session`).
struct NoteList: View {
    let threads: [Library.Thread]
    var isLoading: Bool = false

    var body: some View {
        let days = Dictionary(grouping: threads) { Calendar.current.startOfDay(for: $0.lastStarted) }
        let newest = days.keys.max()
        let folds = SessionFolds.shared
        // Lazy, and one flat list, so only the rows on screen are built.
        // Building a row for every note took a third of a second each time
        // a page with this list opened or closed.
        LazyVStack(alignment: .leading, spacing: 4) {
            if threads.isEmpty && !isLoading {
                Text("No notes yet")
                    .font(Theme.body)
                    .foregroundStyle(.secondary)
            }
            ForEach(days.keys.sorted(by: >), id: \.self) { day in
                Text(Format.day(day))
                    .font(Theme.headline)
                    .foregroundStyle(.secondary)
                    .padding(.top, day == newest ? 0 : 20)
                    .padding(.bottom, 4)
                let sessions = Library.sessions((days[day] ?? []).sorted { $0.lastStarted > $1.lastStarted })
                ForEach(sessions) { session in
                    if session.threads.count == 1 {
                        NoteRow(thread: session.threads[0])
                    } else {
                        let isFolded = folds.isFolded(session)
                        SessionRow(session: session, isFolded: isFolded) { folds.toggle(session) }
                        if !isFolded {
                            let last = session.threads[session.threads.count - 1].id
                            ForEach(session.threads) { thread in
                                NoteRow(thread: thread, session: session, isLastInSession: thread.id == last)
                            }
                        }
                    }
                }
            }
        }
    }
}

/// The row a session's notes sit under: who was there, how many notes and
/// how long, and when. Clicking it folds the notes away.
private struct SessionRow: View {
    let session: Library.Session
    let isFolded: Bool
    let toggle: () -> Void

    @State private var isHovering = false

    var body: some View {
        let people = session.people
        Button(action: toggle) {
            HStack(spacing: 12) {
                NoteIcon(people: people)
                VStack(alignment: .leading, spacing: 2) {
                    Text(people.isEmpty ? "Conversation" : people.map(Names(people).name).joined(separator: ", "))
                        .font(Theme.headline)
                    HStack(spacing: 4) {
                        CallMark()
                        Text(session.summary)
                    }
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer(minLength: 16)
                HStack(spacing: 10) {
                    if session.isLive {
                        HStack(spacing: 6) {
                            Circle().fill(Theme.live).frame(width: 6, height: 6)
                            Text("Now")
                        }
                        .foregroundStyle(Theme.live)
                    } else {
                        Text("\(Format.time(session.start)) – \(Format.time(session.end))")
                            .foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isFolded ? 0 : 90))
                }
                .font(Theme.body)
            }
            .padding(.horizontal, 8)
            .frame(height: 52)
            .background(isHovering ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu { SessionMenu(session: session) }
        .padding(.horizontal, -8)
        .onHover { isHovering = $0 }
        .help(isFolded ? "Show Notes" : "Hide Notes")
    }
}

/// Right-clicking a session: one link to all of the call's notes.
private struct SessionMenu: View {
    let session: Library.Session

    @Environment(AppModel.self) private var model
    @AppStorage("sharesTranscript") private var includesTranscript = true

    var body: some View {
        let sharing = model.sharing
        if sharing.isSignedIn, let newest = session.threads.first {
            let call = model.callNotes(of: newest)
            let inSpace = call.allSatisfy { sharing.published[$0.id]?.spaceId != nil }
            Menu("Copy Link for Call") {
                ForEach(Sharing.LinkAccess.allCases.filter { inSpace || $0 != .space }, id: \.self) { access in
                    Button(access.title) {
                        let transcript = includesTranscript
                        Task { await sharing.copyCallLink(call, access: access, transcript: transcript) }
                    }
                }
            }
            .disabled(call.count < 2)
        }
    }
}

/// Marks a call's note in lists.
struct CallMark: View {
    var body: some View {
        Image(systemName: "phone.fill")
            .font(.system(size: 9))
            .help("Call")
            .accessibilityLabel("Call")
    }
}

/// A 52 pt row. Pointing at a sorted note shows where it's filed as a pill
/// that moves it, and a menu of links, in place of the time. Under a session
/// it's a shorter row with only the title, since the session's row says who
/// was there.
///
/// A folder suggested for the note shows as a dashed pill before the time.
/// It stays where it is when the pointer comes over the row, so it can be
/// clicked, and what replaces the time is then a way to dismiss it.
private struct NoteRow: View {
    let thread: Library.Thread
    var session: Library.Session? = nil
    /// The session's guide line turns in to its last note.
    var isLastInSession = false

    @Environment(Navigation.self) private var navigation
    @Environment(AppModel.self) private var model
    @State private var isHovering = false
    @State private var openMenus = 0

    /// The dismiss button and the "…" beside a suggestion.
    private static let suggestionControlsWidth: CGFloat = 26 + 4 + 26

    var body: some View {
        let people = thread.people
        let hasControls = !thread.isUnsorted && model.sharing.isSignedIn
        let showsControls = hasControls && (isHovering || openMenus > 0)
        let suggestion = hasControls ? model.sharing.suggestedPlace(for: thread) : nil
        Button {
            navigation.push(.note(thread.id))
        } label: {
            HStack(spacing: 12) {
                if session == nil {
                    NoteIcon(people: people)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(thread.title)
                            .font(Theme.headline)
                            .foregroundStyle(thread.isUnsorted ? .secondary : .primary)
                        HStack(spacing: 4) {
                            if thread.isCall { CallMark() }
                            Text(people.isEmpty ? Format.duration(thread.duration) : people.map(Names(people).name).joined(separator: ", "))
                        }
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                    }
                    .lineLimit(1)
                } else {
                    SessionGuide(turnsIn: isLastInSession)
                    Text(thread.title)
                        .font(Theme.body)
                        .lineLimit(1)
                }
                Spacer(minLength: 16)
                HStack(spacing: 16) {
                    if let suggestion {
                        // Holds the pill's place. The pill is in the overlay, where it can be clicked.
                        SuggestionPill.Title(title: suggestion.title).hidden()
                    } else if let place = model.sharing.filedPlace(of: thread) {
                        // Where it's filed, when it's in a space, as on the website.
                        HStack(spacing: 6) {
                            place.icon
                            Text(place.title).lineLimit(1)
                        }
                        .font(Theme.body)
                        .foregroundStyle(.secondary)
                        .opacity(showsControls ? 0 : 1)
                    }
                    ZStack(alignment: .trailing) {
                        if suggestion != nil { Color.clear.frame(width: Self.suggestionControlsWidth, height: 1) }
                        when.opacity(showsControls ? 0 : 1)
                    }
                }
            }
            .padding(.horizontal, 8)
            .frame(height: session == nil ? 52 : 32)
            .background {
                // Under a session the highlight starts past the guide line, so it never crosses it.
                RoundedRectangle(cornerRadius: 8)
                    .fill(isHovering || openMenus > 0 ? Theme.fill : .clear)
                    .padding(.leading, session == nil ? 0 : SessionGuide.width + 12)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // A menu on the row itself, so nothing is added to it or taken away.
        .contextMenu { NoteRowMenu(model: model, navigation: navigation, thread: thread) }
        .overlay(alignment: .trailing) {
            // Always there and only shown on hover: adding and removing the
            // controls while the pointer moves over the list crashed AppKit.
            if hasControls {
                HStack(spacing: 16) {
                    if let suggestion {
                        SuggestionPill(model: model, thread: thread, place: suggestion)
                    }
                    ZStack(alignment: .trailing) {
                        if suggestion != nil {
                            // As wide as the time it covers, so the pill is where the row left room for it.
                            when.hidden()
                            Color.clear.frame(width: Self.suggestionControlsWidth, height: 1)
                        }
                        HStack(spacing: 4) {
                            if suggestion != nil {
                                DismissSuggestionButton { model.sharing.dismissSuggestion(for: thread) }
                            } else {
                                LocationMenu(model: model, thread: thread, onOpenChange: track)
                            }
                            RowMoreMenu(model: model, thread: thread, onOpenChange: track)
                        }
                        .opacity(showsControls ? 1 : 0)
                        .allowsHitTesting(showsControls)
                    }
                }
                .padding(.trailing, 8)
            }
        }
        .padding(.horizontal, -8)
        .onHover { isHovering = $0 }
    }

    /// "Now" while it's being talked about, otherwise when it last was.
    @ViewBuilder
    private var when: some View {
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

    /// Keeps the row lit while one of its menus is open.
    private func track(_ isOpen: Bool) {
        openMenus = max(0, openMenus + (isOpen ? 1 : -1))
    }
}

/// In place of faces on a session's notes: a line down from the session's
/// row, under its first face, running through the gaps between rows. At the
/// last note it turns in toward the title and stops.
private struct SessionGuide: View {
    let turnsIn: Bool

    /// The faces' width, so titles line up with the session's.
    static let width = FaceStack.width

    var body: some View {
        Line(turnsIn: turnsIn)
            // Square ends: each row's piece meets the next exactly. Round ones overlap, and the
            // see-through colour shows darker where they do.
            .stroke(Theme.separator, style: StrokeStyle(lineWidth: 1.5, lineCap: .butt, lineJoin: .round))
            .frame(width: Self.width)
    }

    private struct Line: Shape {
        let turnsIn: Bool

        func path(in rect: CGRect) -> Path {
            // Under the middle of the first face, and 2 pt past the row at
            // each end, which is half the gap between rows.
            let x = rect.minX + 12
            var path = Path()
            path.move(to: CGPoint(x: x, y: rect.minY - 2))
            guard turnsIn else {
                path.addLine(to: CGPoint(x: x, y: rect.maxY + 2))
                return path
            }
            let radius: CGFloat = 8
            path.addLine(to: CGPoint(x: x, y: rect.midY - radius))
            path.addArc(
                tangent1End: CGPoint(x: x, y: rect.midY), tangent2End: CGPoint(x: x + radius, y: rect.midY),
                radius: radius)
            path.addLine(to: CGPoint(x: rect.maxX - 6, y: rect.midY))
            return path
        }
    }
}

/// Who was there, up to three faces, or a page for a note with nobody in it.
private struct NoteIcon: View {
    let people: [SpeakerProfile?]

    var body: some View {
        if people.isEmpty {
            Image(systemName: "text.alignleft")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Theme.fill, in: Circle())
                .frame(width: FaceStack.width, alignment: .leading)
        } else {
            FaceStack(faces: people.map(FaceStack.Face.init))
        }
    }
}
