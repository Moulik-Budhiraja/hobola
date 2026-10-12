import SwiftUI

struct NotesListView: View {
    let model: AppModel
    let threads: [Library.Thread]

    @Environment(Navigation.self) private var navigation

    var body: some View {
        Page {
            Text(navigation.query.isEmpty ? "Notes" : "Search")
                .font(Theme.pageTitle)
                .tracking(-0.68)
                .padding(.top, 12)
            NoteTable(threads: threads, ringed: true) {
                Text("Note")
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
            .padding(.top, 32)
        }
    }
}

/// Notes as rows: title, who was there, when they talked over the last two
/// weeks, and when they last talked.
struct NoteTable<Header: View>: View {
    let threads: [Library.Thread]
    var peopleTitle = "People"
    /// Left out of the people column, e.g. the person whose page this is.
    var excluding: UUID?
    var ringed = false
    @ViewBuilder let header: () -> Header

    @State private var width: CGFloat = 1000

    /// The timeline only shows when the column has room for it.
    private var showsTimeline: Bool { width >= 880 }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: 24) {
                header()
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(peopleTitle)
                    .frame(width: 200, alignment: .leading)
                if showsTimeline {
                    HStack {
                        Text(Timeline.axisStart().formatted(.dateTime.day().month(.abbreviated)))
                        Spacer()
                        Text("Today")
                    }
                    .frame(width: Timeline.width)
                }
                Text("Last talked")
                    .frame(width: 88, alignment: .trailing)
            }
            .font(Theme.caption)
            .foregroundStyle(.tertiary)
            .padding(.bottom, 6)
            .frame(height: 28, alignment: .bottom)
            .overlay(alignment: .bottom) { Theme.separator.frame(height: 1) }

            ForEach(threads) { thread in
                NoteRow(thread: thread, excluding: excluding, ringed: ringed, showsTimeline: showsTimeline)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct NoteRow: View {
    let thread: Library.Thread
    let excluding: UUID?
    let ringed: Bool
    let showsTimeline: Bool

    @Environment(Navigation.self) private var navigation

    var body: some View {
        let people = thread.others.filter { $0?.id != excluding || excluding == nil }
        Button {
            navigation.push(.note(thread.id))
        } label: {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(thread.title)
                        .font(Theme.headline)
                        .foregroundStyle(thread.isUnsorted ? .secondary : .primary)
                    Text(thread.summary)
                        .font(Theme.subheadline)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 8) {
                    HStack(spacing: 2) {
                        ForEach(Array(people.prefix(3).enumerated()), id: \.offset) { _, speaker in
                            Avatar(speaker: speaker, ringed: ringed)
                        }
                    }
                    Text(people.map { $0?.displayName ?? "Unknown" }.joined(separator: ", "))
                        .font(Theme.subheadline)
                        .foregroundStyle(.primary.opacity(0.8))
                        .lineLimit(1)
                }
                .frame(width: 200, alignment: .leading)

                if showsTimeline {
                    Timeline(conversations: thread.conversations)
                }

                Text(thread.isLive ? "Now" : Format.lastTalked(thread.lastTalked))
                    .font(Theme.body)
                    .foregroundStyle(thread.isLive ? AnyShapeStyle(Theme.live) : AnyShapeStyle(.primary.opacity(0.8)))
                    .frame(width: 88, alignment: .trailing)
            }
            .frame(height: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) { Theme.rowSeparator.frame(height: 1) }
    }
}

/// One dot per conversation over the last two weeks. Bigger dots are longer
/// conversations, and the live one is blue.
struct Timeline: View {
    let conversations: [Library.Conversation]

    static let width: CGFloat = 336
    private static let inset: CGFloat = 12
    private static let dot = Theme.dynamic(light: 0x48484A, dark: 0x98989D)

    static func axisStart(now: Date = Date()) -> Date {
        Calendar.current.date(byAdding: .day, value: -13, to: Calendar.current.startOfDay(for: now)) ?? now
    }

    var body: some View {
        let now = Date()
        let start = Self.axisStart(now: now)
        let span = now.timeIntervalSince(start)
        let track = Self.width - Self.inset * 2
        ZStack(alignment: .topLeading) {
            Rectangle()
                .fill(.primary.opacity(0.1))
                .frame(width: track, height: 1)
                .offset(x: Self.inset, y: 12)
            ForEach(conversations.filter { $0.start >= start }) { conversation in
                let size = Self.size(conversation)
                let x = Self.inset + track * min(conversation.start.timeIntervalSince(start) / span, 1)
                Circle()
                    .fill(conversation.isLive ? AnyShapeStyle(Theme.live) : AnyShapeStyle(Self.dot))
                    .frame(width: size, height: size)
                    .offset(x: x - size / 2, y: 12 - size / 2)
            }
        }
        .frame(width: Self.width, height: 24, alignment: .topLeading)
    }

    private static func size(_ conversation: Library.Conversation) -> CGFloat {
        if conversation.isLive { return 14 }
        switch conversation.duration {
        case ..<(10 * 60): return 6
        case ..<(40 * 60): return 10
        default: return 14
        }
    }
}
