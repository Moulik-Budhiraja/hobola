import SwiftUI

struct NoteView: View {
    let model: AppModel
    let library: Library
    let thread: Library.Thread

    @Environment(Navigation.self) private var navigation
    @AppStorage("showsTranscript") private var showsTranscript = true
    @State private var isRenaming = false
    @State private var find = TranscriptFind()
    /// What the call was on, for a call's note.
    @State private var callApp: String?

    var body: some View {
        let part = thread.parts.last
        let names = model.names(for: thread)
        HStack(spacing: 0) {
            Page(showsBack: true, backTitle: navigation.backTitle(library, model), centered: true) {
                VStack(alignment: .leading, spacing: 8) {
                    NoteTitle(model: model, thread: thread, isEditing: $isRenaming)
                    MetaLine(
                        date: span, people: thread.people, call: thread.isCall ? (callApp ?? "Call") : nil,
                        continues: part?.topic.continues.flatMap { id in
                            library.thread(id).map { earlier in (earlier.title, { navigation.push(.note(id)) }) }
                        },
                        status: part.flatMap(status(of:)))
                }
                .padding(.top, 12)

                if let note = part?.note {
                    NoteMarkdown(markdown: Self.withoutLeadLink(note.body)) { text in
                        // [[T42]] → a link to that note.
                        model.resolvingHandles(text, names: names) { id, title in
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
                    if !thread.isUnsorted {
                        NoteMoreMenu(model: model, thread: thread, rename: { isRenaming = true })
                    }
                    if !showsTranscript {
                        TranscriptToggle(isShown: $showsTranscript)
                    }
                }
                .frame(height: 52)
                .padding(.trailing, 24)
            }

            if showsTranscript {
                TranscriptPane(model: model, library: library, thread: thread, find: find, isShown: $showsTranscript)
                    .frame(width: 380)
            }
        }
        .background {
            // ⌘F finds in the transcript, showing it first if it was hidden.
            Button("") {
                showsTranscript = true
                find.open()
            }
            .keyboardShortcut("f", modifiers: .command)
            .hidden()
        }
        // A line opened from search shows the transcript even if it was hidden.
        .onAppear {
            if navigation.focus != nil { showsTranscript = true }
            navigation.find = find
        }
        #if DEBUG
            // HOBOLA_FIND=<words> opens find in the transcript with them, for screenshots.
            .task {
                guard let words = ProcessInfo.processInfo.environment["HOBOLA_FIND"] else { return }
                try? await Task.sleep(for: .seconds(2))
                showsTranscript = true
                find.open()
                find.query = words
            }
        #endif
        .onChange(of: navigation.focus) { _, focus in if focus != nil { showsTranscript = true } }
        .task(id: thread.parts.last?.topic.callId) {
            callApp = nil
            guard let id = thread.parts.last?.topic.callId else { return }
            callApp = await model.callApp(id)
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
        if part.topic.isClosed { return "Note pending" }
        return model.pendingCuts.isEmpty ? "In progress" : "Sorting"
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

/// Where the note is filed, as a pill that moves it, and Share for links,
/// Markdown, export and the share sheet.
private struct ShareMenu: View {
    let model: AppModel
    let thread: Library.Thread

    @AppStorage("sharesTranscript") private var includesTranscript = true
    @State private var anchor = PanelAnchor()

    var body: some View {
        HStack(spacing: 8) {
            if model.sharing.isSignedIn && !thread.isUnsorted {
                if let place = model.sharing.suggestedPlace(for: thread) {
                    SuggestionPill(model: model, thread: thread, place: place, dismisses: true)
                }
                LocationMenu(model: model, thread: thread)
            }
            ThemedMenu(width: 260, debugName: "share") { close in
                ShareItems(model: model, thread: thread, close: close, document: { document }, anchor: anchor)
            } label: { isOpen in
                HStack(spacing: 5) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 11, weight: .semibold))
                        .offset(y: -1)
                    Text("Share")
                        .font(Theme.headline)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(Theme.live.opacity(isOpen ? 0.85 : 1), in: Capsule())
                .contentShape(Capsule())
            }
            .background(PanelAnchorView(anchor: anchor))
        }
        .background {
            // The shortcuts work while the menu is closed.
            Group {
                Button("") { document.copy() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("") { document.export(from: anchor.view?.window) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            .hidden()
        }
    }

    /// Built when used, since the transcript can be long.
    private var document: NoteDocument {
        NoteDocument(thread: thread, model: model, includesTranscript: includesTranscript)
    }
}

/// One quiet line under a title: when, who, and what it continues.
private struct MetaLine: View {
    let date: String
    let people: [SpeakerProfile?]
    /// What the call was on, for a call's note.
    var call: String?
    var continues: (title: String, action: () -> Void)?
    var status: String?

    var body: some View {
        HStack(spacing: 12) {
            Text(date)
                .foregroundStyle(.secondary)
            if let call {
                HStack(spacing: 4) {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 10))
                    Text(call)
                        .lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .help(call == "Call" ? "Call" : "\(call) call")
            }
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
        NoteTextView(text: Self.attributed(resolve(markdown)), openLink: { openURL($0) })
    }

    private static let bodyFont = NSFont.systemFont(ofSize: 15)
    private static let indent: CGFloat = 20

    /// Notes already laid out as text, by their markdown with names and
    /// links filled in. A note page is drawn again whenever a new line is
    /// heard anywhere, and parsing a long note's markdown each time took a
    /// noticeable pause. Main thread only, like the views that use it.
    @MainActor private static var laidOut: [String: NSAttributedString] = [:]

    @MainActor
    private static func attributed(_ markdown: String) -> NSAttributedString {
        if let known = laidOut[markdown] { return known }
        let built = build(markdown)
        if laidOut.count >= 32 { laidOut.removeAll() }
        laidOut[markdown] = built
        return built
    }

    private static func build(_ markdown: String) -> NSAttributedString {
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
            append(Self.inline(paragraph.joined(separator: " "), font: Self.bodyFont, style: style), kind: "paragraph")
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
                append(Self.inline(text, font: .systemFont(ofSize: size, weight: .semibold), style: style), kind: "heading")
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
                bullet.append(Self.inline(String(trimmed.dropFirst(marker.count)), font: Self.bodyFont, style: style))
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
    private static func inline(_ text: String, font: NSFont, style: NSParagraphStyle) -> NSAttributedString {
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
        // SwiftUI sets the frame from sizeThatFits.
        textView.isVerticallyResizable = false
        textView.linkTextAttributes = [.foregroundColor: NSColor.controlAccentColor, .cursor: NSCursor.pointingHand]
        textView.delegate = context.coordinator
        return textView
    }

    func updateNSView(_ textView: NSTextView, context: Context) {
        context.coordinator.openLink = openLink
        // The same note is the very same text, which is quicker to tell than comparing it.
        guard context.coordinator.shown !== text else { return }
        context.coordinator.shown = text
        if let storage = textView.textStorage, !storage.isEqual(to: text) {
            storage.setAttributedString(text)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView textView: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0 else { return nil }
        return CGSize(width: width, height: context.coordinator.height(of: text, width: width))
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var openLink: ((URL) -> Void)?
        /// The text the view shows, and the last one measured with its width and height.
        var shown: NSAttributedString?
        private var measured: (text: NSAttributedString, width: CGFloat, height: CGFloat)?

        // Measured apart from the text view. Its own layout is mid-resize when
        // SwiftUI asks, and came back short, so the text ran past the frame
        // and the page didn't scroll.
        private let storage = NSTextStorage()
        private let layout = NSLayoutManager()
        private let container = NSTextContainer()

        override init() {
            container.lineFragmentPadding = 0
            layout.addTextContainer(container)
            storage.addLayoutManager(layout)
        }

        func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
            if let measured, measured.text === text, measured.width == width { return measured.height }
            if !storage.isEqual(to: text) { storage.setAttributedString(text) }
            container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
            layout.ensureLayout(for: container)
            let height = ceil(layout.usedRect(for: container).height)
            measured = (text, width, height)
            return height
        }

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
    let find: TranscriptFind
    @Binding var isShown: Bool

    @Environment(Navigation.self) private var navigation
    @State private var expanded: Set<String> = []
    private static let end = "end"

    var body: some View {
        let lastDay = Calendar.current.startOfDay(for: thread.conversations.last?.start ?? Date())
        let earlier = thread.conversations.filter { $0.start < lastDay }
        let recent = thread.conversations.filter { $0.start >= lastDay }
        let focus = navigation.focus
        let names = model.names(for: thread)

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if find.isOpen {
                    TranscriptFindField(find: find)
                } else {
                    Text("Transcript")
                        .font(Theme.headline)
                    Spacer()
                    TranscriptToggle(isShown: $isShown)
                        .padding(.trailing, 12)
                    Button {
                        find.open()
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Find")
                }
            }
            .padding(.horizontal, 24)
            .frame(height: 52)
            .background {
                // ⌘G and ⇧⌘G step through what was found.
                Group {
                    Button("") { find.step(1) }
                        .keyboardShortcut("g", modifiers: .command)
                    Button("") { find.step(-1) }
                        .keyboardShortcut("g", modifiers: [.command, .shift])
                }
                .hidden()
                .disabled(!find.isOpen)
            }

            ScrollViewReader { proxy in
            ScrollView {
                // Lazy, so a long conversation opens as fast as a short one:
                // only the lines on screen are built.
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(earlier) { conversation in
                        collapsedRow(conversation, names: names)
                            .padding(.horizontal, 16)
                        if expanded.contains(conversation.id) {
                            ConversationRows(
                                model: model, thread: thread, conversation: conversation, names: names, focus: focus,
                                find: find)
                            Color.clear.frame(height: 16)
                        }
                    }

                    HStack(spacing: 8) {
                        Text(Format.day(lastDay))
                            .font(Theme.captionBold)
                            .foregroundStyle(.tertiary)
                        Theme.separator.frame(height: 1)
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, earlier.isEmpty ? 4 : 24)

                    ForEach(Array(recent.enumerated()), id: \.element.id) { index, conversation in
                        if index > 0 {
                            GapDivider(seconds: conversation.start.timeIntervalSince(recent[index - 1].end))
                        }
                        ConversationRows(
                            model: model, thread: thread, conversation: conversation, names: names, focus: focus,
                            find: find, showsPartial: conversation.isLive)
                    }
                    Color.clear.frame(height: 24).id(Self.end)
                }
                .padding(.top, 4)
            }
            .defaultScrollAnchor(.bottom)
            .clipped()
            .onAppear {
                // After the first layout, or the offset is lost when text wraps.
                if focus == nil { DispatchQueue.main.async { proxy.scrollTo(Self.end, anchor: .bottom) } }
            }
            .onChange(of: thread.lines.count) { if !find.isOpen { proxy.scrollTo(Self.end, anchor: .bottom) } }
            // What's being looked for is found again as it's typed, and when
            // lines are added or corrected.
            .onChange(of: find.query) { find.search(thread.conversations) }
            .onChange(of: model.libraryVersion) { if find.isActive { find.search(thread.conversations) } }
            // Earlier conversations with a match open.
            .onChange(of: find.matchedConversations) { _, matched in
                expanded.formUnion(matched.intersection(earlier.map(\.id)))
            }
            .task(id: find.current) {
                guard let match = find.current else { return }
                // Not for every letter typed: only once the match has settled.
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                proxy.scrollTo(match.rowId, anchor: .center)
                // Then the line itself, which is only there once its row is built.
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                proxy.scrollTo(TranscriptFind.anchor(match.lineId), anchor: .center)
            }
            // A line opened from search: open its conversation and bring it into view.
            .task(id: focus) {
                guard let focus,
                    let conversation = thread.conversations.first(where: { conversation in
                        conversation.lines.contains { $0.segmentId == focus.segmentId }
                    }),
                    let group = ConversationRows.groups(conversation).first(where: { group in
                        group.contains { $0.segmentId == focus.segmentId && $0.turnIndex == focus.turnIndex }
                    }) ?? ConversationRows.groups(conversation).first(where: { group in
                        group.contains { $0.segmentId == focus.segmentId }
                    })
                else { return }
                if conversation.start < lastDay { expanded.insert(conversation.id) }
                try? await Task.sleep(for: .milliseconds(80))
                proxy.scrollTo(group[0].id, anchor: .center)
            }
            }
        }
        .background(Theme.paneBackground)
        .overlay(alignment: .leading) { Theme.separator.frame(width: 1) }
    }

    private func collapsedRow(_ conversation: Library.Conversation, names: Names) -> some View {
        let isOpen = expanded.contains(conversation.id)
        let names = Set(conversation.lines.compactMap { $0.speaker }.filter { !$0.isMe }.map(names.name)).sorted()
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
        .padding(.horizontal, 24)
        .padding(.top, 24)
        .padding(.bottom, 12)
    }
}

/// One conversation as rows of a lazy stack: when it was, then each person's
/// run of lines.
struct ConversationRows: View {
    let model: AppModel
    let thread: Library.Thread
    let conversation: Library.Conversation
    let names: Names
    var focus: Navigation.LineFocus?
    var find: TranscriptFind?
    var showsPartial = false

    var body: some View {
        Group {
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
                    MoveConversationMenu(model: model, thread: thread, conversation: conversation)
                }
            }
            ForEach(Self.groups(conversation), id: \.first!.id) { group in
                UtteranceView(model: model, lines: group, names: names, focus: focus, find: find)
            }
            if showsPartial {
                LivePartial(model: model)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 24)
        .padding(.top, 12)
    }

    /// Consecutive lines by the same speaker.
    static func groups(_ conversation: Library.Conversation) -> [[Library.Line]] {
        var groups: [[Library.Line]] = []
        for line in conversation.lines {
            if let last = groups.last?.last, last.speaker?.id == line.speaker?.id,
                // Long runs are split so a lazy row never holds a whole monologue.
                groups[groups.count - 1].count < 12
            {
                groups[groups.count - 1].append(line)
            } else {
                groups.append([line])
            }
        }
        return groups
    }
}

/// The words being heard now. Its own view, so the words changing several
/// times a second only redraws them, not the transcript around them.
private struct LivePartial: View {
    let model: AppModel

    var body: some View {
        if let partialText = model.partialText, !partialText.isEmpty {
            Text(partialText)
                .font(Theme.body)
                .lineSpacing(3)
                .foregroundStyle(.secondary)
        }
    }
}

/// One person's run of lines: their name and when they started, then what
/// they said.
struct UtteranceView: View {
    let model: AppModel
    let lines: [Library.Line]
    let names: Names
    /// The line a search result opened, which is marked.
    var focus: Navigation.LineFocus?
    /// Words being looked for in the transcript, which are marked.
    var find: TranscriptFind?

    /// The line being corrected.
    @State private var editing: String?

    var body: some View {
        let speaker = lines[0].speaker
        let finding = find?.isActive == true ? find : nil
        let playing = model.playingClip
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(names.shortName(speaker))
                    .font(Theme.subheadlineBold)
                    .foregroundStyle(Theme.nameColor(for: speaker))
                Spacer(minLength: 8)
                if let playing, lines.contains(where: { $0.segmentId == playing.segmentId && $0.turnIndex == playing.turnIndex }) {
                    Button {
                        model.stopClip()
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(Theme.live)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Stop Clip")
                }
                Text(Format.time(lines[0].start))
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            ForEach(lines) { line in
                if editing == line.id {
                    LineEditor(
                        text: line.text,
                        save: { model.correctLine(line.segmentId, turnIndex: line.turnIndex, to: $0) },
                        done: { editing = nil })
                } else {
                    (finding.map { Text($0.marked(line)) } ?? Text(line.text))
                        .font(Theme.body)
                        .lineSpacing(3)
                        .foregroundStyle(line.isAside ? .secondary : .primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .background(
                            focus?.segmentId == line.segmentId ? Theme.highlight : .clear,
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .padding(.horizontal, -4)
                        .contentShape(Rectangle())
                        .contextMenu {
                            LineMenu(model: model, line: line, edit: { editing = line.id })
                        }
                        .id(TranscriptFind.anchor(line.id))
                }
            }
        }
    }
}

/// Right-click menu for a transcript line in the main window.
struct LineMenu: View {
    let model: AppModel
    let line: Library.Line
    /// Starts correcting the line where it's shown.
    var edit: (() -> Void)?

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
                if !speaker.isMe {
                    Button("Discard Voice") { model.setDiscarded(speaker.id, true) }
                }
            }
        }
        Divider()
        if model.isPlaying(line.segmentId, turnIndex: line.turnIndex) {
            Button("Stop Clip") { model.stopClip() }
        } else {
            Button("Play Clip") { model.play(line.segmentId, turnIndex: line.turnIndex) }
        }
        if let edit {
            Button("Edit Line…", action: edit)
        }
        Button("Copy Line") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(line.text, forType: .string)
        }
        if model.mayCut(after: line.segmentId) {
            Divider()
            Button("Cut After This Line") {
                Task { if !(await model.cut(after: line.segmentId)) { NSSound.beep() } }
            }
        }
    }
}
