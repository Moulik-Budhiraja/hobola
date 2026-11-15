import AppKit
import SwiftUI

/// One speaker's words within a saved segment, flattened for display.
struct TranscriptLine {
    let segmentId: UUID
    let turnIndex: Int
    let time: Date
    /// The speaker after following merges.
    let speaker: SpeakerProfile?
    let text: String
}

/// The whole transcript as one AppKit text view inside a scroll view.
///
/// A SwiftUI lazy stack of rows kept re-laying itself out while scrolling and
/// pinned the main thread, so the transcript is a single attributed string
/// instead. TextKit 2 lays out only what's on screen, and updates edit the
/// text from the first line that changed, which is usually just the live
/// line at the end. Resetting all of a day's 2,300 lines took about 70 ms on
/// every partial transcript; the edit takes about 1 ms.
///
/// Text selects across lines with the left mouse button. A right-click
/// inside a selection shows the system menu; anywhere else it shows `menu` for
/// the line under the pointer. Clicking a speaker name calls `editSpeaker`.
/// Nothing may touch the text view's `layoutManager`, which would switch it
/// back to TextKit 1 and lay out the whole transcript again.
struct TranscriptTextView: NSViewRepresentable {
    let lines: [TranscriptLine]
    let partialText: String?
    let menu: (_ line: TranscriptLine, _ editSpeaker: @escaping () -> Void) -> NSMenu
    let editor: (SpeakerProfile) -> AnyView

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = TranscriptNSTextView(usingTextLayoutManager: true)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 16, height: 14)
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        // Speaker names are links so they can be clicked. Keep their own colors.
        textView.linkTextAttributes = [.cursor: NSCursor.pointingHand]
        textView.delegate = context.coordinator
        textView.coordinator = context.coordinator
        context.coordinator.textView = textView

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator, selector: #selector(Coordinator.didScroll(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        #if DEBUG
            DebugCounters.panelTextUpdates += 1
        #endif
        let coordinator = context.coordinator
        coordinator.lines = lines
        coordinator.menu = menu
        coordinator.editor = editor
        coordinator.show(lines, partialText: partialText)
    }

    // MARK: Building the text

    static let lineKey = NSAttributedString.Key("hobolaTranscriptLine")
    private static let textFont = NSFont.systemFont(ofSize: 13)
    private static let speakerFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let timeFont = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
    private static let timeColor = NSColor.secondaryLabelColor.withAlphaComponent(0.75)
    /// A 58 pt time column and a 12 pt gap.
    private static let textColumn: CGFloat = 70

    private static func paragraph(spacingBefore: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .left, location: textColumn)]
        style.headIndent = textColumn
        style.paragraphSpacingBefore = spacingBefore
        style.lineSpacing = 3
        return style
    }

    private static func time(_ date: Date?) -> String {
        date.map { $0.formatted(date: .omitted, time: .shortened) } ?? "now"
    }

    /// Whether a line starts a new block with the time and speaker's name.
    static func showsSpeaker(_ lines: [TranscriptLine], at index: Int) -> Bool {
        index == 0 || lines[index - 1].speaker?.id != lines[index].speaker?.id
            || lines[index].time.timeIntervalSince(lines[index - 1].time) > 120
    }

    /// Everything that decides how one line looks, to find the first line that changed.
    struct Look: Equatable {
        let segmentId: UUID
        let turnIndex: Int
        let time: Date
        let text: String
        let showsSpeaker: Bool
        let speakerId: UUID?
        let speakerName: String?
        let speakerNumber: Int?
        let speakerIsMe: Bool

        init(_ lines: [TranscriptLine], at index: Int, names: Names) {
            let line = lines[index]
            segmentId = line.segmentId
            turnIndex = line.turnIndex
            time = line.time
            text = line.text
            showsSpeaker = TranscriptTextView.showsSpeaker(lines, at: index)
            speakerId = line.speaker?.id
            speakerName = line.speaker.map(names.shortName)
            speakerNumber = line.speaker?.number
            speakerIsMe = line.speaker?.isMe ?? false
        }
    }

    /// Lines `range` of the transcript, each tagged with its index for the line menu.
    static func attributedLines(_ lines: [TranscriptLine], _ range: Range<Int>, names: Names) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for index in range {
            let line = lines[index]
            let showsSpeaker = showsSpeaker(lines, at: index)
            let tag: [NSAttributedString.Key: Any] = [lineKey: index]

            if showsSpeaker {
                var label = tag
                label[.paragraphStyle] = paragraph(spacingBefore: index == 0 ? 0 : 14)
                result.append(
                    NSAttributedString(
                        string: time(line.time) + "\t",
                        attributes: label.merging([.font: timeFont, .foregroundColor: timeColor]) { $1 }))
                var name = label
                name[.font] = speakerFont
                if let speaker = line.speaker {
                    name[.foregroundColor] =
                        speaker.isMe || speaker.isProvisional
                        ? NSColor.secondaryLabelColor : NSColor(Theme.color(for: speaker))
                    name[.link] = URL(string: "hobola-speaker:\(speaker.id.uuidString)")
                } else {
                    name[.foregroundColor] = NSColor.tertiaryLabelColor
                }
                result.append(NSAttributedString(string: names.shortName(line.speaker) + "\n", attributes: name))

                var text = tag
                text[.paragraphStyle] = paragraph(spacingBefore: 2)
                text[.font] = textFont
                text[.foregroundColor] = NSColor.labelColor
                result.append(NSAttributedString(string: "\t" + line.text + "\n", attributes: text))
            } else {
                var row = tag
                row[.paragraphStyle] = paragraph(spacingBefore: 8)
                result.append(
                    NSAttributedString(
                        string: time(line.time) + "\t",
                        attributes: row.merging([.font: timeFont, .foregroundColor: timeColor]) { $1 }))
                result.append(
                    NSAttributedString(
                        string: line.text + "\n",
                        attributes: row.merging([.font: textFont, .foregroundColor: NSColor.labelColor]) { $1 }))
            }
        }
        return result
    }

    /// The words being heard right now, after the saved lines.
    static func attributedPartial(_ partialText: String?) -> NSAttributedString {
        guard let partialText else { return NSAttributedString() }
        let result = NSMutableAttributedString()
        let style = paragraph(spacingBefore: 14)
        result.append(
            NSAttributedString(
                string: time(nil) + "\t",
                attributes: [.font: timeFont, .foregroundColor: timeColor, .paragraphStyle: style]))
        result.append(
            NSAttributedString(
                string: partialText + "\n",
                attributes: [.font: textFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]))
        return result
    }

    // MARK: Coordinator

    final class Coordinator: NSObject, NSTextViewDelegate {
        weak var textView: TranscriptNSTextView?
        var lines: [TranscriptLine] = []
        var menu: ((TranscriptLine, @escaping () -> Void) -> NSMenu)?
        var editor: ((SpeakerProfile) -> AnyView)?
        /// True while the view is scrolled to the bottom. New lines and size
        /// changes then keep it there; scrolling up to read turns it off.
        var followsEnd = true
        private var popover: NSPopover?
        /// How each line on screen looks, and where each starts in the text.
        private var looks: [Look] = []
        private var starts: [Int] = []
        /// Where the saved lines end and the live line begins.
        private var linesEnd = 0
        private var partialText: String?

        /// Brings the text up to date by replacing everything from the first
        /// line that changed. New lines and the live line only touch the end;
        /// a relabelled speaker earlier in the day redraws from that line on.
        func show(_ lines: [TranscriptLine], partialText: String?) {
            guard let textView, let storage = textView.textStorage else { return }
            let names = Names(lines.map(\.speaker))
            let looks = lines.indices.map { Look(lines, at: $0, names: names) }
            let first = zip(self.looks, looks).prefix { $0 == $1 }.count
            let linesChanged = first < self.looks.count || first < looks.count
            guard linesChanged || partialText != self.partialText else { return }

            let from = linesChanged ? (first < starts.count ? starts[first] : linesEnd) : linesEnd
            let replacement = NSMutableAttributedString()
            var starts = Array(self.starts.prefix(first))
            if linesChanged {
                var offset = from
                for index in first..<lines.count {
                    starts.append(offset)
                    let line = TranscriptTextView.attributedLines(lines, index..<index + 1, names: names)
                    replacement.append(line)
                    offset += line.length
                }
            }
            let newLinesEnd = linesChanged ? from + replacement.length : linesEnd
            replacement.append(TranscriptTextView.attributedPartial(partialText))

            let selection = textView.selectedRanges
            storage.beginEditing()
            storage.replaceCharacters(in: NSRange(location: from, length: storage.length - from), with: replacement)
            storage.endEditing()
            if selection.allSatisfy({ NSMaxRange($0.rangeValue) <= min(from, storage.length) }) {
                textView.selectedRanges = selection
            }

            self.looks = looks
            self.starts = starts
            linesEnd = newLinesEnd
            self.partialText = partialText
            if followsEnd {
                textView.scrollToEnd()
            }
        }

        @objc func didScroll(_ notification: Notification) {
            guard let clipView = notification.object as? NSClipView, let textView, textView.hasWidth else { return }
            followsEnd = clipView.bounds.maxY >= textView.frame.height - 24
        }

        func menu(atCharacter index: Int) -> NSMenu? {
            guard let storage = textView?.textStorage, storage.length > 0 else { return nil }
            let clamped = min(index, storage.length - 1)
            guard let lineIndex = storage.attribute(TranscriptTextView.lineKey, at: clamped, effectiveRange: nil) as? Int,
                lines.indices.contains(lineIndex)
            else { return nil }
            let line = lines[lineIndex]
            return menu?(line) { [weak self] in
                if let speaker = line.speaker { self?.showEditor(for: speaker, atCharacter: clamped) }
            }
        }

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL, url.scheme == "hobola-speaker",
                let id = UUID(uuidString: url.absoluteString.replacingOccurrences(of: "hobola-speaker:", with: "")),
                let speaker = lines.first(where: { $0.speaker?.id == id })?.speaker
            else { return false }
            showEditor(for: speaker, atCharacter: charIndex)
            return true
        }

        private func showEditor(for speaker: SpeakerProfile, atCharacter index: Int) {
            guard let textView, let editor, var rect = textView.rect(forCharacter: index) else { return }
            rect.origin.x += textView.textContainerOrigin.x
            rect.origin.y += textView.textContainerOrigin.y

            popover?.close()
            let popover = NSPopover()
            popover.behavior = .transient
            popover.contentViewController = NSHostingController(rootView: editor(speaker))
            popover.show(relativeTo: rect, of: textView, preferredEdge: .maxX)
            self.popover = popover
        }
    }
}

final class TranscriptNSTextView: NSTextView {
    weak var coordinator: TranscriptTextView.Coordinator?

    /// The text re-wraps when the window gets its final width, which makes the
    /// view taller without scrolling. Stay at the bottom if we were there.
    override func setFrameSize(_ newSize: NSSize) {
        let follows = coordinator?.followsEnd ?? false
        super.setFrameSize(newSize)
        if follows {
            scrollToEnd()
        }
    }

    /// Whether SwiftUI has given the view its width yet. It starts with none.
    var hasWidth: Bool {
        frame.width > textContainerInset.width * 2 + 1
    }

    /// Scrolling to the end lays the text out up to there. Before the view
    /// has a width, that's one word per line for the whole day, which took
    /// over 100 ms each time the panel opened, so it waits for `setFrameSize`
    /// to bring the width.
    func scrollToEnd() {
        guard hasWidth else { return }
        scrollToEndOfDocument(nil)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let index = characterIndex(at: convert(event.locationInWindow, from: nil)) else {
            super.rightMouseDown(with: event)
            return
        }
        let selection = selectedRange()
        if selection.length > 0 && NSLocationInRange(index, selection) {
            super.rightMouseDown(with: event)
            return
        }
        setSelectedRange(NSRange(location: index, length: 0))
        if let menu = coordinator?.menu(atCharacter: index) {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
    }
}

extension TranscriptNSTextView {
    /// The character under a point in the view, found through TextKit 2.
    func characterIndex(at point: NSPoint) -> Int? {
        guard let layout = textLayoutManager, let content = layout.textContentManager else { return nil }
        let inContainer = NSPoint(x: point.x - textContainerOrigin.x, y: point.y - textContainerOrigin.y)
        guard let fragment = layout.textLayoutFragment(for: inContainer) else { return nil }
        let inFragment = NSPoint(
            x: inContainer.x - fragment.layoutFragmentFrame.minX, y: inContainer.y - fragment.layoutFragmentFrame.minY)
        guard
            let line = fragment.textLineFragments.first(where: { $0.typographicBounds.maxY >= inFragment.y })
                ?? fragment.textLineFragments.last
        else { return nil }
        let paragraphStart = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
        let inLine = NSPoint(x: inFragment.x - line.typographicBounds.minX, y: inFragment.y - line.typographicBounds.minY)
        return paragraphStart + min(line.characterIndex(for: inLine), max(line.characterRange.upperBound - 1, 0))
    }

    /// Where one character is drawn, in text container coordinates.
    func rect(forCharacter index: Int) -> NSRect? {
        guard let layout = textLayoutManager, let content = layout.textContentManager,
            let start = content.location(content.documentRange.location, offsetBy: index),
            let end = content.location(start, offsetBy: 1),
            let range = NSTextRange(location: start, end: end)
        else { return nil }
        layout.ensureLayout(for: range)
        var rect = NSRect.null
        layout.enumerateTextSegments(in: range, type: .standard, options: []) { _, frame, _, _ in
            rect = rect.union(frame)
            return true
        }
        return rect.isNull ? nil : rect
    }
}

/// An `NSMenuItem` that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, checked: Bool = false, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
        state = checked ? .on : .off
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func run() {
        handler()
    }
}
