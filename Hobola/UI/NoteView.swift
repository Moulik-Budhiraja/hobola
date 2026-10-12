import SwiftUI

struct NoteView: View {
    let model: AppModel
    let library: Library
    let thread: Library.Thread

    @Environment(Navigation.self) private var navigation

    var body: some View {
        HStack(spacing: 0) {
            ScrollViewReader { proxy in
                Page(showsBack: true, backTitle: navigation.backTitle(library, model)) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(thread.title)
                            .font(Theme.pageTitle)
                            .tracking(-0.68)
                            .textSelection(.enabled)
                        MetaLine(
                            date: span, people: thread.talk.map(\.speaker),
                            status: thread.parts.count == 1 ? status(of: thread.parts[0]) : nil)
                    }
                    .padding(.top, 12)

                    VStack(alignment: .leading, spacing: 48) {
                        let parts = Array(thread.parts.reversed())
                        ForEach(Array(parts.enumerated()), id: \.element.id) { index, part in
                            VStack(alignment: .leading, spacing: 16) {
                                if parts.count > 1 {
                                    let earlier = index + 1 < parts.count ? parts[index + 1] : nil
                                    MetaLine(
                                        date: Format.dayAndTime(part.topic.firstLineAt), people: part.people,
                                        continues: earlier.map { earlier in
                                            (title(of: earlier), { withAnimation { proxy.scrollTo(earlier.id, anchor: .top) } })
                                        },
                                        status: status(of: part))
                                }
                                if let note = part.note {
                                    NoteMarkdown(model: model, library: library, markdown: Self.withoutLeadLink(note.body))
                                }
                            }
                            .id(part.id)
                        }
                    }
                    .padding(.top, 40)
                    .frame(maxWidth: 600, alignment: .leading)
                }
            }
            .frame(minWidth: 360)

            TranscriptPane(model: model, library: library, thread: thread)
                .frame(width: 380)
        }
    }

    /// "Today · 44m", or "Thu 8 Oct – Today · 1h 52m" across days.
    private var span: String {
        let duration = Format.duration(thread.duration)
        let start = Format.day(thread.start)
        let end = Format.day(thread.lastTalked)
        if start == end {
            return thread.conversations.count == 1
                ? "\(Format.dayAndTime(thread.start)) · \(duration)" : "\(start) · \(duration)"
        }
        return "\(start) – \(end) · \(duration)"
    }

    private func title(of part: Library.Part) -> String {
        part.note?.title ?? part.topic.title
    }

    /// For a topic with no note yet.
    private func status(of part: Library.Part) -> String? {
        guard part.note == nil else { return nil }
        return part.topic.isClosed ? "Note pending" : "In progress"
    }

    /// Notes that continue another open with a line like "Follows [[T12]]."
    /// The continuation icon shows that, so the line is dropped.
    static func withoutLeadLink(_ body: String) -> String {
        var lines = body.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return body }
        let line = lines[first].trimmingCharacters(in: .whitespaces)
        guard line.contains("[[T"), !line.hasPrefix("#"), !line.hasPrefix("-"),
            line.split(separator: " ").count <= 8
        else { return body }
        lines.remove(at: first)
        return lines.joined(separator: "\n")
    }
}

/// One quiet line under a title: when, who, and what it continues.
private struct MetaLine: View {
    let date: String
    let people: [SpeakerProfile?]
    var continues: (title: String, action: () -> Void)?
    var status: String?

    var body: some View {
        HStack(spacing: 12) {
            Text(date)
                .foregroundStyle(.secondary)
            if people.contains(where: { !($0?.isMe ?? false) }) {
                AvatarStack(people: people)
            }
            if let continues {
                Button(action: continues.action) {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 11, weight: .semibold))
                        Text(continues.title)
                            .lineLimit(1)
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Continues \(continues.title)")
            }
            if let status {
                Text(status)
                    .font(Theme.caption)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 1)
                    .padding(.horizontal, 6)
                    .background(Theme.fill, in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .font(Theme.body)
    }
}

/// Overlapping avatars. Each opens that person's page.
private struct AvatarStack: View {
    let people: [SpeakerProfile?]

    @Environment(Navigation.self) private var navigation

    var body: some View {
        let people = people.filter { !($0?.isMe ?? false) }
        HStack(spacing: -5) {
            ForEach(Array(people.prefix(5).enumerated()), id: \.offset) { index, speaker in
                Button {
                    if let id = speaker?.id { navigation.push(.person(id)) }
                } label: {
                    Avatar(speaker: speaker, ringed: true)
                }
                .buttonStyle(.plain)
                .help(speaker?.shortName ?? "Unknown")
                .zIndex(Double(-index))
            }
            if people.count > 5 {
                Text("+\(people.count - 5)")
                    .font(Theme.caption)
                    .foregroundStyle(.secondary)
                    .padding(.leading, 10)
            }
        }
    }
}

/// A note's markdown: `###` sections, `-` bullets (nested by indent) and
/// paragraphs. `@S2` handles show as the person's current name and `[[T42]]`
/// links as the linked note's title.
struct NoteMarkdown: View {
    let model: AppModel
    let library: Library
    let markdown: String

    private enum Block: Hashable {
        case heading(String)
        case bullet(level: Int, text: String)
        case paragraph(String)
    }

    private struct Section: Identifiable {
        let id: Int
        var heading: String?
        var blocks: [Block] = []
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 8) {
                    if let heading = section.heading {
                        Text(inline(heading))
                            .font(Theme.headline)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(section.blocks.enumerated()), id: \.offset) { _, block in
                            view(for: block)
                        }
                    }
                }
            }
        }
        .textSelection(.enabled)
    }

    @ViewBuilder
    private func view(for block: Block) -> some View {
        switch block {
        case .heading(let text):
            Text(inline(text)).font(Theme.headline)
        case .bullet(let level, let text):
            HStack(alignment: .top, spacing: 12) {
                Circle()
                    .fill(.tertiary)
                    .frame(width: 4, height: 4)
                    .padding(.top, 8)
                Text(inline(text))
                    .font(Theme.noteBody)
                    .lineSpacing(5)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(level) * 20)
        case .paragraph(let text):
            Text(inline(text))
                .font(Theme.noteBody)
                .lineSpacing(5)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sections: [Section] {
        var sections: [Section] = []
        var current = Section(id: 0)
        var paragraph: [String] = []

        func flushParagraph() {
            if !paragraph.isEmpty {
                current.blocks.append(.paragraph(paragraph.joined(separator: " ")))
                paragraph = []
            }
        }

        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
            } else if trimmed.hasPrefix("#") {
                flushParagraph()
                let text = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                if current.heading != nil || !current.blocks.isEmpty { sections.append(current) }
                current = Section(id: sections.count, heading: text)
            } else if let marker = ["- ", "* ", "+ "].first(where: { trimmed.hasPrefix($0) }) {
                flushParagraph()
                let indent = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                current.blocks.append(.bullet(level: min(indent / 2, 3), text: String(trimmed.dropFirst(marker.count))))
            } else {
                paragraph.append(trimmed)
            }
        }
        flushParagraph()
        if current.heading != nil || !current.blocks.isEmpty { sections.append(current) }
        return sections
    }

    private func inline(_ text: String) -> AttributedString {
        var text = text
        // [[T42]] → a link to that note.
        text = text.replacing(#/\[\[T(\d+)\]\]/#) { match in
            guard let id = Int(match.1) else { return String(match.0) }
            let title = model.notes[id]?.title ?? model.topics.first { $0.id == id }?.title ?? "T\(id)"
            let thread = library.threadIdByTopic[id] ?? id
            return "[\(title)](hobola://note/\(thread))"
        }
        // @S2 → the person's name now.
        text = text.replacing(#/@(S(\d+)|U-([0-9a-f]{4}))/#) { match in
            if let number = match.2.flatMap({ Int($0) }),
                let profile = model.speakers.values.first(where: { $0.number == number })
            {
                return model.speaker(for: profile.id)?.displayName ?? profile.displayName
            }
            return "someone"
        }
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }
}

// MARK: - Transcript pane

/// The transcript as a reference beside the note. Conversations from earlier
/// days are collapsed; the last day's are open, separated by the gaps between them.
struct TranscriptPane: View {
    let model: AppModel
    let library: Library
    let thread: Library.Thread

    @State private var expanded: Set<String> = []
    private static let end = "end"

    var body: some View {
        let lastDay = Calendar.current.startOfDay(for: thread.conversations.last?.start ?? Date())
        let earlier = thread.conversations.filter { $0.start < lastDay }
        let recent = thread.conversations.filter { $0.start >= lastDay }
        let reviews = Dictionary(
            library.reviews.filter { $0.threadId == thread.id }.map { ($0.flag.segmentId, $0) },
            uniquingKeysWith: { first, _ in first })

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transcript")
                    .font(Theme.headline)
                Spacer()
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(.quaternary)
            }
            .padding(.horizontal, 24)
            .frame(height: 52)

            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if !earlier.isEmpty {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(earlier) { conversation in
                                collapsedRow(conversation)
                                if expanded.contains(conversation.id) {
                                    ConversationBlock(model: model, conversation: conversation, reviews: reviews)
                                        .padding(.horizontal, 8)
                                        .padding(.bottom, 16)
                                }
                            }
                        }
                        .padding(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                    }

                    HStack(spacing: 8) {
                        Text(Format.day(lastDay))
                            .font(Theme.captionBold)
                            .foregroundStyle(.tertiary)
                        Theme.separator.frame(height: 1)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, earlier.isEmpty ? 4 : 16)

                    ForEach(Array(recent.enumerated()), id: \.element.id) { index, conversation in
                        if index > 0 {
                            GapDivider(seconds: conversation.start.timeIntervalSince(recent[index - 1].end))
                        }
                        ConversationBlock(
                            model: model, conversation: conversation, reviews: reviews,
                            partialText: conversation.isLive ? model.partialText : nil
                        )
                        .padding(.horizontal, 24)
                        .padding(.top, 12)
                    }
                }
                .padding(.bottom, 24)
                Color.clear.frame(height: 1).id(Self.end)
            }
            .defaultScrollAnchor(.bottom)
            .clipped()
            .onAppear {
                // After the first layout, or the offset is lost when text wraps.
                DispatchQueue.main.async { proxy.scrollTo(Self.end, anchor: .bottom) }
            }
            .onChange(of: thread.lines.count) { proxy.scrollTo(Self.end, anchor: .bottom) }
            }
        }
        .background(Theme.paneBackground)
        .overlay(alignment: .leading) { Theme.separator.frame(width: 1) }
    }

    private func collapsedRow(_ conversation: Library.Conversation) -> some View {
        let isOpen = expanded.contains(conversation.id)
        let names = Set(conversation.lines.compactMap { $0.speaker }.filter { !$0.isMe }).map(\.displayName).sorted()
        return Button {
            if isOpen { expanded.remove(conversation.id) } else { expanded.insert(conversation.id) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                Text(Format.dayAndTime(conversation.start))
                    .font(Theme.subheadlineBold)
                    .foregroundStyle(.primary.opacity(0.8))
                Spacer(minLength: 8)
                Text((names.isEmpty ? "" : names.joined(separator: ", ") + " · ") + Format.minutes(conversation.duration))
                    .font(Theme.subheadline)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct GapDivider: View {
    let seconds: TimeInterval

    var body: some View {
        HStack(spacing: 8) {
            Theme.separator.frame(height: 1)
            Text(Format.gap(seconds))
                .font(Theme.caption)
                .foregroundStyle(.tertiary)
                .fixedSize()
            Theme.separator.frame(height: 1)
        }
        .padding(24)
    }
}

private struct ConversationBlock: View {
    let model: AppModel
    let conversation: Library.Conversation
    let reviews: [UUID: Library.Review]
    var partialText: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if conversation.isLive {
                HStack(spacing: 6) {
                    Circle().fill(Theme.live).frame(width: 6, height: 6)
                    Text("\(Format.time(conversation.start)) · now")
                        .font(Theme.subheadlineBold)
                        .foregroundStyle(Theme.live)
                }
            } else {
                HStack {
                    Text("\(Format.time(conversation.start)) · \(Format.minutes(conversation.duration))")
                        .font(Theme.subheadlineBold)
                        .foregroundStyle(.secondary)
                    Spacer()
                    LinkButton("Move to…", font: Theme.subheadline) {}
                        .disabled(true)
                }
            }
            ForEach(groups, id: \.first!.id) { group in
                if let review = reviews[group[0].segmentId] {
                    ReviewCard(model: model, review: review, lines: group)
                } else {
                    UtteranceView(model: model, lines: group)
                }
            }
            if let partialText, !partialText.isEmpty {
                Text(partialText)
                    .font(Theme.body)
                    .lineSpacing(3)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Consecutive lines by the same speaker, split where a flagged utterance starts or ends.
    private var groups: [[Library.Line]] {
        var groups: [[Library.Line]] = []
        for line in conversation.lines {
            if let last = groups.last?.last, last.speaker?.id == line.speaker?.id,
                (reviews[last.segmentId] == nil) == (reviews[line.segmentId] == nil),
                reviews[line.segmentId] == nil || last.segmentId == line.segmentId
            {
                groups[groups.count - 1].append(line)
            } else {
                groups.append([line])
            }
        }
        return groups
    }
}

/// One person's run of lines: their name, then what they said.
struct UtteranceView: View {
    let model: AppModel
    let lines: [Library.Line]

    var body: some View {
        let speaker = lines[0].speaker
        VStack(alignment: .leading, spacing: 2) {
            Text(speaker?.shortName ?? "Unknown")
                .font(Theme.subheadlineBold)
                .foregroundStyle(Theme.nameColor(for: speaker))
            ForEach(lines) { line in
                Text(line.text)
                    .font(Theme.body)
                    .lineSpacing(3)
                    .foregroundStyle(line.isAside ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentShape(Rectangle())
                    .contextMenu { LineMenu(model: model, line: line) }
            }
        }
    }
}

/// A line the note writer thought had the wrong speaker.
struct ReviewCard: View {
    let model: AppModel
    let review: Library.Review
    var lines: [Library.Line]?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            UtteranceView(model: model, lines: lines ?? review.lines)
            Text(review.flag.reason)
                .font(Theme.subheadline)
                .foregroundStyle(Theme.reviewText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 16) {
                LinkButton("Split voice", font: Theme.subheadline) {}
                    .disabled(true)
                LinkButton("Play clip", font: Theme.subheadline) {
                    let line = review.lines[0]
                    model.play(line.segmentId, turnIndex: line.turnIndex)
                }
                LinkButton("Dismiss", font: Theme.subheadline, role: .secondary) {
                    model.dismiss(review)
                }
            }
        }
        .padding(.vertical, 10)
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.reviewFill, in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Right-click menu for a transcript line in the main window.
struct LineMenu: View {
    let model: AppModel
    let line: Library.Line

    var body: some View {
        let speakers = model.activeSpeakers.filter { !$0.isProvisional }
        Section("Assign line to") {
            ForEach(speakers) { target in
                Toggle(
                    target.displayName,
                    isOn: Binding(
                        get: { target.id == line.speaker?.id },
                        set: { _ in model.assign(segmentId: line.segmentId, turnIndex: line.turnIndex, to: target.id) }))
            }
            Button("New speaker") {
                model.assign(segmentId: line.segmentId, turnIndex: line.turnIndex, to: nil)
            }
        }
        if let speaker = line.speaker {
            Section(speaker.displayName) {
                Menu("Merge into") {
                    ForEach(speakers.filter { $0.id != speaker.id }) { target in
                        Button(target.displayName) { model.merge(speaker.id, into: target.id) }
                    }
                }
                Button(speaker.isMe ? "This isn't me" : "This is me") { model.setMe(speaker.id, !speaker.isMe) }
            }
        }
        Divider()
        Button("Play Clip") { model.play(line.segmentId, turnIndex: line.turnIndex) }
        Button("Copy Line") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(line.text, forType: .string)
        }
    }
}
