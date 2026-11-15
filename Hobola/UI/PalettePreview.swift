import SwiftUI

// ⌘K's list of rows, and the preview of the selected one.

/// The list: one top hit with no heading, then the sections in their fixed order.
struct PaletteRootList: View {
    let model: AppModel
    let palette: Palette
    /// Room at the bottom for the undo line.
    let inset: CGFloat

    private static let top = "top"

    var body: some View {
        let rows = palette.rootRows
        let selected = palette.list.selected?.id
        let topHit = palette.list.topHit?.id
        // Read so a flipped setting shows its new value.
        let _ = palette.settingsChanged
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 1) {
                    if rows.isEmpty, !palette.list.text.isEmpty,
                        palette.list.slowQuery == palette.list.text || palette.completion != nil
                    {
                        SectionLabel(title: "No results", isFirst: true)
                    }
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, item in
                        let previous = index > 0 ? rows[index - 1] : nil
                        let isTopHit = index == 0 && item.id == topHit
                        let followsTopHit = index == 1 && previous?.id == topHit
                        if !isTopHit, previous == nil || followsTopHit || previous?.section != item.section {
                            SectionLabel(title: item.section, isFirst: index == 0)
                        }
                        if let group = item.group, group.title != previous?.group?.title || previous?.section != item.section {
                            SaidHeading(title: group.title, date: group.date, more: group.more)
                        }
                        PaletteItemRow(model: model, palette: palette, item: item, selected: item.id == selected) {
                            palette.select(item)
                            palette.commit()
                        }
                        .contextMenu {
                            ForEach(palette.actions(for: item), id: \.self) { action in
                                Button(action.title) {
                                    palette.select(item)
                                    palette.perform(action, on: item)
                                }
                            }
                        }
                        .id(item.id)
                    }
                }
                .padding(8)
                // The whole list with its padding is the top to scroll to. A view with no
                // height there, as before, was never scrolled to.
                .id(Self.top)
            }
            .scrollIndicators(.never)
            .safeAreaInset(edge: .bottom, spacing: 0) { Color.clear.frame(height: inset) }
            .onChange(of: selected) { _, id in
                guard let id else { return }
                // The first row brings its heading with it.
                if id == rows.first?.id { proxy.scrollTo(Self.top, anchor: .top) } else { proxy.scrollTo(id) }
            }
            // Every keystroke starts the list from its top, also when the first row stays the same one
            // and the selection doesn't move, or when the list was scrolled with the trackpad.
            .onChange(of: palette.typedCount) { proxy.scrollTo(Self.top, anchor: .top) }
        }
    }
}

/// The note a run of said lines is from.
private struct SaidHeading: View {
    let title: String
    let date: Date
    let more: Int

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(Theme.subheadlineBold)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text(Format.lastTalked(date) + (more > 0 ? " · \(more) more" : ""))
                .font(Theme.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .layoutPriority(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 26, alignment: .bottomLeading)
        .padding(.bottom, 2)
    }
}

/// One row: a mark column as wide as a note's faces, one line of text, then data.
struct PaletteItemRow: View {
    let model: AppModel
    let palette: Palette
    let item: PaletteItem
    let selected: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                mark.frame(width: FaceStack.width, alignment: .leading)
                    .padding(.trailing, 10)
                Text(title)
                    .font(Theme.body)
                    .lineLimit(1)
                Spacer(minLength: 12)
                data
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .background(selected ? Theme.selection : isHovering ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var title: AttributedString {
        if let marked = item.marked { return marked }
        return PaletteRow.marked(item.title(model), palette.query)
    }

    @ViewBuilder
    private var mark: some View {
        switch item.kind {
        case .now(let thread), .note(let thread):
            faces(thread.people.map(FaceStack.Face.init))
        case .shared(let note):
            faces(note.faces)
        case .person(let person), .voice(let person):
            Avatar(speaker: person, size: 24)
        case .said(let line, _):
            Avatar(speaker: line.speaker, size: 24)
        case .setting(let setting):
            glyph(setting.symbol)
        case .command(let command):
            glyph(command.symbol)
        case .space(_, _, let symbol):
            glyph(symbol)
        case .filter:
            glyph("line.3.horizontal.decrease")
        }
    }

    /// A note's people, or a glyph when nobody in it has been told apart.
    @ViewBuilder
    private func faces(_ faces: [FaceStack.Face]) -> some View {
        if faces.isEmpty {
            Image(systemName: "text.alignleft")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Theme.fill, in: Circle())
        } else {
            FaceStack(faces: faces)
        }
    }

    private func glyph(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 24, height: 24)
    }

    @ViewBuilder
    private var data: some View {
        switch item.kind {
        case .now(let thread):
            HStack(spacing: 6) {
                Circle().fill(Theme.live).frame(width: 6, height: 6)
                Text(Format.duration(thread.conversations.last?.duration ?? 0))
            }
            .foregroundStyle(Theme.live)
        case .note(let thread):
            Text(Format.lastTalked(thread.lastStarted))
        case .shared(let note):
            Text(Format.lastTalked(note.date))
        case .person(let person):
            Text(Format.lastTalked(model.library.people[person.id]?.lastHeard ?? person.lastSeen))
        case .voice(let voice):
            let stats = model.library.people[voice.id]
            Text("\(Format.minutes(stats?.seconds ?? voice.speechSeconds)) · \(Format.day(stats?.lastHeard ?? voice.lastSeen))")
        case .said(let line, _):
            Text(Format.time(line.time))
        case .setting(let setting):
            if let isOn = setting.isOn(model) { Text(isOn ? "On" : "Off") }
        case .command(let command):
            if let shortcut = command.shortcut { Text(shortcut) }
        case .space:
            EmptyView()
        case .filter(let filter, _):
            Text(filter == .with ? "Their notes" : "Their lines")
        }
    }
}

// MARK: - Preview

/// What the selected row is, on the right of the list.
struct PalettePreview: View {
    let model: AppModel
    let library: Library
    let palette: Palette
    let item: PaletteItem

    var body: some View {
        switch item.kind {
        case .now(let thread):
            LivePreview(model: model, thread: library.thread(thread.id) ?? thread)
        case .note(let thread):
            NotePreview(model: model, thread: library.thread(thread.id) ?? thread, marks: palette.marks)
        case .shared(let note):
            SharedPreview(model: model, note: note, marks: palette.marks)
        case .person(let person), .voice(let person):
            let current = model.speaker(for: person.id) ?? person
            padded {
                VoiceCard(
                    model: model, library: library, voice: current, sample: palette.sample(current.id),
                    isPerson: current.name != nil || current.isMe)
            }
        case .said(let line, _):
            SaidPreview(model: model, palette: palette, line: line, group: item.group, marks: palette.marks)
        case .setting(let setting):
            SettingPreview(model: model, palette: palette, setting: setting)
        case .command:
            padded { StatusPreview(model: model, library: library) }
        case .filter(let filter, let title):
            padded {
                PreviewTitle(title: title, detail: nil)
                Text(filter == .with ? "Notes they were in, their lines first" : "Only what they said")
                    .foregroundStyle(.secondary)
            }
        case .space(let route, let name, _):
            padded {
                PreviewTitle(title: name, detail: nil)
                if route == .space {
                    let threads = Array(library.threads.filter { !$0.isUnsorted }.prefix(5))
                    if !threads.isEmpty { HeardList(title: "Latest notes", threads: threads) }
                }
            }
        }
    }

    private func padded<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 20) {
            content()
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// When, the title, then who.
private struct PreviewTitle: View {
    let title: String
    let detail: String?
    /// The conversation going on now: the line of when is blue, with the dot.
    var isLive = false
    var people: [String] = []
    var marks = SearchMarks()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let detail {
                HStack(spacing: 6) {
                    if isLive { Circle().fill(Theme.live).frame(width: 6, height: 6) }
                    Text(detail)
                        .font(Theme.subheadline)
                        .foregroundStyle(isLive ? AnyShapeStyle(Theme.live) : AnyShapeStyle(.secondary))
                        .lineLimit(1)
                }
            }
            Text(marks.mark(title))
                .font(.system(size: 26, design: .serif))
                .tracking(-0.5)
                .lineLimit(2)
            if !people.isEmpty {
                Text(marks.mark(people.joined(separator: ", ")))
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.top, 2)
            }
        }
    }
}

/// One transcript line: its time, who said it in their colour, and the words.
private struct PreviewLine: View {
    let time: Date
    let name: String
    let color: Color
    let text: AttributedString
    var isDim = false
    /// The line that was found, among the lines around it.
    var isFound = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(Format.time(time))
                .font(Theme.caption)
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 56, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(Theme.subheadlineBold)
                    .foregroundStyle(color)
                Text(text)
                    .font(Theme.body)
                    .lineSpacing(3)
                    .foregroundStyle(isDim ? .secondary : .primary)
                    .lineLimit(4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, isFound ? 8 : 0)
        .background(isFound ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, -10)
    }
}

/// The conversation going on now, as it is heard: the newest lines at the
/// bottom, and the line still being said in grey.
private struct LivePreview: View {
    let model: AppModel
    let thread: Library.Thread

    var body: some View {
        let conversation = thread.conversations.last
        let lines = Array((conversation?.lines ?? []).suffix(12))
        let names = model.names(for: thread)
        let people = thread.people.compactMap { $0.map(names.name) }
        VStack(alignment: .leading, spacing: 20) {
            PreviewTitle(
                title: thread.title, detail: "Now · started \(Format.time(conversation?.start ?? thread.lastStarted))", isLive: true,
                people: people)
            // The first lines sit under the title; once they fill the pane, the newest stay in view.
            GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(lines) { line in
                        PreviewLine(
                            time: line.start, name: names.name(line.speaker),
                            color: Theme.nameColor(for: line.speaker), text: AttributedString(line.text))
                    }
                    if let partial = model.partialText {
                        Text(partial)
                            .font(Theme.body)
                            .foregroundStyle(.tertiary)
                            .lineLimit(3)
                            .padding(.leading, 64)
                    }
                }
                .frame(minHeight: geometry.size.height, alignment: .top)
            }
            .scrollIndicators(.never)
            .defaultScrollAnchor(.bottom)
            }
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
    }
}

/// A note: its title, when, who, and how it opens.
private struct NotePreview: View {
    let model: AppModel
    let thread: Library.Thread
    var marks = SearchMarks()

    var body: some View {
        let people = thread.people.compactMap { $0 }
        let names = model.names(for: thread)
        VStack(alignment: .leading, spacing: 20) {
            PreviewTitle(
                title: thread.title, detail: "\(Format.dayAndTime(thread.lastStarted)) · \(Format.duration(thread.duration))",
                people: people.map(names.name), marks: marks)
            if let body = thread.parts.last?.note?.body, !body.isEmpty {
                // Earlier parts' notes, newest first, in case the match is in one of them.
                let earlier = marks.found.isEmpty
                    ? [] : thread.parts.dropLast().reversed().compactMap(\.note?.body).filter { !$0.isEmpty }
                Opening(
                    text: model.resolvingHandles(body, names: names) { _, title in title },
                    earlier: earlier.map { model.resolvingHandles($0, names: names) { _, title in title } }, marks: marks)
            } else {
                // A note not written yet: its first lines, or the ones the search found.
                let search = marks.found
                let found = search.isEmpty ? [] : Array(thread.lines.lazy.filter { search.contains($0.text) }.prefix(5))
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(found.isEmpty ? Array(thread.lines.prefix(5)) : found) { line in
                        PreviewLine(
                            time: line.start, name: names.name(line.speaker),
                            color: Theme.nameColor(for: line.speaker), text: marks.mark(line.text))
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SharedPreview: View {
    let model: AppModel
    let note: PaletteItem.Shared
    var marks = SearchMarks()

    var body: some View {
        let copy = model.sharing.copies[note.id]
        VStack(alignment: .leading, spacing: 16) {
            PreviewTitle(title: note.title, detail: Format.dayAndTime(note.date), marks: marks)
            if let copy {
                Opening(
                    text: copy.body.replacing(#/@(S\d+|U-[0-9a-f]{4})/#) { match in
                        copy.person(String(match.1))?.name ?? "someone"
                    }, marks: marks)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The start of a note's text, without Markdown's marks. While searching,
/// the part with the first match, with what was found marked.
private struct Opening: View {
    let text: String
    /// Other notes of the same thread, shown instead when only they have a match.
    var earlier: [String] = []
    var marks = SearchMarks()

    static func lines(_ text: String) -> [String] {
        text.split(whereSeparator: \.isNewline)
            .map { line in
                line.trimmingCharacters(in: .whitespaces)
                    .replacing(#/^#+\s+/#, with: "")
                    .replacing(#/^[-*+]\s+/#, with: "• ")
                    .replacingOccurrences(of: "**", with: "")
            }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        var lines = Self.lines(text)
        // Where to start is decided by the words searched for, not by the names in chips.
        let search = marks.found
        if !search.isEmpty, !lines.contains(where: search.contains),
            let other = earlier.lazy.map(Self.lines).first(where: { $0.contains(where: search.contains) })
        {
            lines = other
        }
        // A match further down than the first few lines comes up, with a line above it.
        let first = search.isEmpty ? nil : lines.firstIndex(where: search.contains)
        let start = first.map { $0 >= 5 ? $0 - 1 : 0 } ?? 0
        let shown = (start > 0 ? ["…"] : []) + lines[start...].prefix(14)
        return Text(marks.mark(shown.joined(separator: "\n")))
            .font(Theme.body)
            .lineSpacing(4)
            .foregroundStyle(.primary.opacity(0.8))
            .lineLimit(16)
    }
}

/// A line that was said, with the two before it and the two after.
private struct SaidPreview: View {
    let model: AppModel
    let palette: Palette
    let line: SearchResults.LineHit
    let group: (title: String, date: Date, more: Int)?
    var marks = SearchMarks()

    /// Where the line is now: lines heard since the search move everything after them.
    private func position(in lines: [SearchSource.Line]) -> Int? {
        let plain = String(line.full.characters)
        func isThisLine(_ index: Int) -> Bool {
            guard lines.indices.contains(index) else { return false }
            if let focus = line.focus { return lines[index].focus == focus }
            return lines[index].time == line.time && lines[index].text == plain
        }
        return isThisLine(line.id) ? line.id : lines.indices.first(where: isThisLine)
    }

    var body: some View {
        let lines = palette.search.source?.lines ?? []
        let at = position(in: lines)
        let around = at.map { at in (max(at - 2, 0)...min(at + 2, lines.count - 1)).filter { lines[$0].note == lines[at].note } } ?? []
        VStack(alignment: .leading, spacing: 20) {
            if let group { PreviewTitle(title: group.title, detail: Format.dayAndTime(line.time)) }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(around, id: \.self) { index in
                    let other = lines[index]
                    PreviewLine(
                        time: other.time, name: other.speakerName, color: other.color,
                        text: index == at ? line.full : marks.mark(other.text), isDim: index != at,
                        isFound: index == at)
                }
                if around.isEmpty {
                    PreviewLine(time: line.time, name: line.speakerName, color: line.color, text: line.full, isFound: true)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A setting's page of Settings: its switches as they are now.
private struct SettingPreview: View {
    let model: AppModel
    let palette: Palette
    let setting: PaletteSetting

    var body: some View {
        let _ = palette.settingsChanged
        let switches = PaletteSetting.all.filter { $0.toggle != nil && $0.section == setting.section }
        VStack(alignment: .leading, spacing: 16) {
            PreviewTitle(title: setting.section.title, detail: "Settings")
            VStack(spacing: 0) {
                ForEach(switches, id: \.id) { other in
                    HStack {
                        Text(other.title)
                            .font(Theme.body)
                            .fontWeight(other == setting ? .semibold : .regular)
                        Spacer(minLength: 8)
                        Text(other.isOn(model) == true ? "On" : "Off")
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                    }
                    .frame(height: 36)
                    .overlay(alignment: .top) { Theme.separator.frame(height: 1) }
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 28)
        .padding(.vertical, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Whether Ebola is listening, and how much it heard today.
private struct StatusPreview: View {
    let model: AppModel
    let library: Library

    var body: some View {
        let status = model.statusLine
        HStack(spacing: 10) {
            Circle()
                .fill(status.isLive ? AnyShapeStyle(Theme.live) : AnyShapeStyle(.tertiary))
                .frame(width: 8, height: 8)
            Text(status.text)
                .font(.system(size: 22, design: .serif))
                .tracking(-0.4)
        }
        if library.todaySeconds > 0 {
            Text("\(Format.duration(library.todaySeconds)) today")
                .font(Theme.subheadline)
                .foregroundStyle(.secondary)
        }
    }
}
