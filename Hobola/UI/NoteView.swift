import SwiftUI

struct NoteView: View {
    let model: AppModel
    let library: Library
    let thread: Library.Thread

    @Environment(Navigation.self) private var navigation
    @AppStorage("showsTranscript") private var showsTranscript = true

    var body: some View {
        let part = thread.parts.last
        HStack(spacing: 0) {
            Page(showsBack: true, backTitle: navigation.backTitle(library, model), centered: true) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(thread.title)
                        .font(Theme.pageTitle)
                        .tracking(-0.68)
                        .textSelection(.enabled)
                    MetaLine(
                        date: span, people: thread.people,
                        continues: part?.topic.continues.flatMap { id in
                            library.thread(id).map { earlier in (earlier.title, { navigation.push(.note(id)) }) }
                        },
                        status: part.flatMap(status(of:)))
                }
                .padding(.top, 12)

                if let note = part?.note {
                    NoteMarkdown(markdown: Self.withoutLeadLink(note.body)) { text in
                        // [[T42]] → a link to that note.
                        model.resolvingHandles(text) { id, title in
                            "[\(title)](hobola://note/\(library.threadIdByTopic[id] ?? id))"
                        }
                    }
                        .padding(.top, 40)
                }
            }
            .frame(minWidth: 360)

            .overlay(alignment: .topTrailing) {
                HStack(spacing: 16) {
                    ShareMenu(model: model, thread: thread)
                    if !showsTranscript {
                        TranscriptToggle(isShown: $showsTranscript)
                    }
                }
                .frame(height: 52)
                .padding(.trailing, 24)
            }

            if showsTranscript {
                TranscriptPane(model: model, library: library, thread: thread, isShown: $showsTranscript)
                    .frame(width: 380)
            }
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

/// Copies, saves or shares the note as Markdown.
private struct ShareMenu: View {
    let model: AppModel
    let thread: Library.Thread

    @AppStorage("sharesTranscript") private var includesTranscript = true
    @State private var anchor = Anchor()

    var body: some View {
        Menu {
            if !thread.isUnsorted {
                spaceItems
                Divider()
            }
            Button("Copy as Markdown") { document.copy() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Export…") { document.export(from: anchor.view?.window) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            Button("Share…") { if let view = anchor.view { document.share(from: view) } }
            Toggle("Include Transcript", isOn: $includesTranscript)
        } label: {
            HStack(spacing: 8) {
                if let location = sharing.location(of: thread) {
                    Text(location)
                        .font(Theme.body)
                        .lineLimit(1)
                }
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 13))
            }
            .foregroundStyle(.secondary)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Share")
        .background(AnchorView(anchor: anchor))
        .background {
            // The shortcuts work while the menu is closed too.
            Group {
                Button("") { document.copy() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("") { document.export(from: anchor.view?.window) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            .hidden()
        }
    }

    private var sharing: Sharing { model.sharing }

    /// Links and spaces for the note's copy on the server.
    @ViewBuilder
    private var spaceItems: some View {
        if !sharing.isSignedIn {
            Button("Sign In to Share Links…") { sharing.signIn() }
        } else {
            let entry = sharing.published[thread.id]
            Menu("Copy Link") {
                ForEach(Sharing.LinkAccess.allCases.filter { entry?.spaceId != nil || $0 != .space }, id: \.self) {
                    access in
                    Button(access.title) {
                        Task { await sharing.copyLink(thread, access: access, transcript: includesTranscript) }
                    }
                }
            }
            Button("Open in Browser") { Task { await sharing.openInBrowser(thread) } }
            if let spaces = sharing.me?.spaces, !spaces.isEmpty {
                Menu(entry?.spaceId == nil ? "Add to Space" : "Move To") {
                    SpaceMenu(spaces: spaces) { move(to: $0, folderId: $1) }
                }
            }
            if entry?.spaceId != nil {
                Button("Remove from Space") { move(to: nil, folderId: nil) }
            }
        }
    }

    private func move(to spaceId: String?, folderId: String?) {
        let thread = thread
        Task { await sharing.move(thread, to: spaceId, folderId: folderId) }
    }

    /// Built when used, since the transcript can be long.
    private var document: NoteDocument {
        NoteDocument(thread: thread, model: model, includesTranscript: includesTranscript)
    }

    /// The menu's view, for placing the share sheet and the save sheet.
    final class Anchor {
        weak var view: NSView?
    }

    private struct AnchorView: NSViewRepresentable {
        let anchor: Anchor

        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            anchor.view = view
            return view
        }

        func updateNSView(_ view: NSView, context: Context) {
            anchor.view = view
        }
    }
}

/// Every space, with its folders as submenus.
private struct SpaceMenu: View {
    let spaces: [ServerSpace]
    let choose: (_ spaceId: String, _ folderId: String?) -> Void

    var body: some View {
        ForEach(spaces) { space in
            if space.folders.isEmpty {
                Button(space.name) { choose(space.id, nil) }
            } else {
                Menu(space.name) {
                    Button(space.name) { choose(space.id, nil) }
                    Divider()
                    FolderItems(space: space, parentId: nil, choose: choose)
                }
            }
        }
    }

    private struct FolderItems: View {
        let space: ServerSpace
        let parentId: String?
        let choose: (_ spaceId: String, _ folderId: String?) -> Void

        var body: some View {
            ForEach(space.children(of: parentId)) { folder in
                if space.children(of: folder.id).isEmpty {
                    Button(folder.name) { choose(space.id, folder.id) }
                } else {
                    Menu(folder.name) {
                        Button(folder.name) { choose(space.id, folder.id) }
                        Divider()
                        AnyView(FolderItems(space: space, parentId: folder.id, choose: choose))
                    }
                }
            }
        }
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
            if people.contains(where: { $0?.number != nil }) {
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
        let people = people.filter { $0?.number != nil }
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

/// A note's markdown: headings, `-` bullets (nested by indent) and
/// paragraphs. `resolve` writes out handles like `@S2` and `[[T42]]` before
/// each line's inline Markdown is parsed. It is one text view, so a selection
/// can run across the whole note.
struct NoteMarkdown: View {
    let markdown: String
    let resolve: (String) -> String

    @Environment(\.openURL) private var openURL

    var body: some View {
        NoteTextView(text: attributed, openLink: { openURL($0) })
    }

    private static let bodyFont = NSFont.systemFont(ofSize: 15)
    private static let indent: CGFloat = 20

    private var attributed: NSAttributedString {
        let result = NSMutableAttributedString()
        var paragraph: [String] = []
        var previous: String?

        func append(_ text: NSAttributedString, kind: String) {
            if result.length > 0 { result.append(NSAttributedString(string: "\n")) }
            result.append(text)
            previous = kind
        }
        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            let style = Self.style(spacingBefore: previous == nil ? 0 : 12)
            append(inline(paragraph.joined(separator: " "), font: Self.bodyFont, style: style), kind: "paragraph")
            paragraph = []
        }

        for raw in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                flushParagraph()
            } else if trimmed.hasPrefix("#") {
                flushParagraph()
                let level = trimmed.prefix { $0 == "#" }.count
                let text = trimmed.drop { $0 == "#" }.trimmingCharacters(in: .whitespaces)
                let size: CGFloat = level <= 2 ? 20 : level == 3 ? 17 : 15
                let style = Self.style(spacingBefore: previous == nil ? 0 : 28, spacingAfter: 4)
                append(inline(text, font: .systemFont(ofSize: size, weight: .semibold), style: style), kind: "heading")
            } else if let marker = ["- ", "* ", "+ "].first(where: { trimmed.hasPrefix($0) }) {
                flushParagraph()
                let spaces = line.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                let level = min(spaces / 2, 3)
                let start = CGFloat(level) * Self.indent
                let style = Self.style(spacingBefore: previous == "heading" ? 4 : 6)
                style.tabStops = [NSTextTab(textAlignment: .left, location: start + Self.indent)]
                style.firstLineHeadIndent = start + 4
                style.headIndent = start + Self.indent
                let bullet = NSMutableAttributedString(
                    string: (level == 0 ? "•" : "◦") + "\t",
                    attributes: [
                        .font: Self.bodyFont, .foregroundColor: NSColor.tertiaryLabelColor, .paragraphStyle: style,
                    ])
                bullet.append(inline(String(trimmed.dropFirst(marker.count)), font: Self.bodyFont, style: style))
                append(bullet, kind: "bullet")
            } else {
                paragraph.append(trimmed)
            }
        }
        flushParagraph()
        return result
    }

    private static func style(spacingBefore: CGFloat, spacingAfter: CGFloat = 0) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 5
        style.paragraphSpacingBefore = spacingBefore
        style.paragraphSpacing = spacingAfter
        return style
    }

    /// Inline markdown (bold, italic, code, links) in the given font.
    private func inline(_ text: String, font: NSFont, style: NSParagraphStyle) -> NSAttributedString {
        let text = resolve(text)
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let parsed = (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)

        let result = NSMutableAttributedString()
        for run in parsed.runs {
            var runFont = font
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.stronglyEmphasized) {
                runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .boldFontMask)
            }
            if intent.contains(.emphasized) {
                runFont = NSFontManager.shared.convert(runFont, toHaveTrait: .italicFontMask)
            }
            if intent.contains(.code) {
                runFont = .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular)
            }
            var attributes: [NSAttributedString.Key: Any] = [
                .font: runFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: style,
            ]
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: String(parsed[run.range].characters), attributes: attributes))
        }
        return result
    }
}

/// Read-only rich text that sizes to its content, so it can sit in a SwiftUI scroll view.
private struct NoteTextView: NSViewRepresentable {
    let text: NSAttributedString
    let openLink: (URL) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextView {
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor, .cursor: NSCursor.pointingHand]
        textView.delegate = context.coordinator
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {
        context.coordinator.openLink = openLink
        if let storage = textView.textStorage, !storage.isEqual(to: text) {
            storage.setAttributedString(text)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView textView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, let container = textView.textContainer,
            let layout = textView.layoutManager
        else { return nil }
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var openLink: ((URL) -> Void)?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL else { return false }
            openLink?(url)
            return true
        }
    }
}

// MARK: - Transcript pane

/// The transcript as a reference beside the note. Conversations from earlier
/// days are collapsed; the last day's are open, separated by the gaps between them.
/// Shows or hides the transcript beside a note.
private struct TranscriptToggle: View {
    @Binding var isShown: Bool

    var body: some View {
        Button {
            isShown.toggle()
        } label: {
            Image(systemName: "sidebar.right")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isShown ? "Hide transcript" : "Show transcript")
    }
}

struct TranscriptPane: View {
    let model: AppModel
    let library: Library
    let thread: Library.Thread
    @Binding var isShown: Bool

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
                TranscriptToggle(isShown: $isShown)
                    .padding(.trailing, 12)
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
