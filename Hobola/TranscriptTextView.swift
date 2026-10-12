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
/// instead. Text selects across lines with the left mouse button. A right-click
/// inside a selection shows the system menu; anywhere else it shows `menu` for
/// the line under the pointer. Clicking a speaker name calls `editSpeaker`.
struct TranscriptTextView: NSViewRepresentable {
    let lines: [TranscriptLine]
    let partialText: String?
    let menu: (_ line: TranscriptLine, _ editSpeaker: @escaping () -> Void) -> NSMenu
    let editor: (SpeakerProfile) -> AnyView

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = TranscriptNSTextView(usingTextLayoutManager: false)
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
        let coordinator = context.coordinator
        coordinator.lines = lines
        coordinator.menu = menu
        coordinator.editor = editor

        let content = Self.attributedTranscript(lines: lines, partialText: partialText)
        guard let textView = coordinator.textView, let storage = textView.textStorage,
            !storage.isEqual(to: content)
        else { return }

        let selection = textView.selectedRanges

        storage.setAttributedString(content)

        if selection.allSatisfy({ NSMaxRange($0.rangeValue) <= storage.length }) {
            textView.selectedRanges = selection
        }
        if coordinator.followsEnd {
            textView.scrollToEndOfDocument(nil)
        }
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

    static func attributedTranscript(lines: [TranscriptLine], partialText: String?) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let time: (Date?) -> String = { $0.map { $0.formatted(date: .omitted, time: .shortened) } ?? "now" }

        for (index, line) in lines.enumerated() {
            let showsSpeaker =
                index == 0 || lines[index - 1].speaker?.id != line.speaker?.id
                || line.time.timeIntervalSince(lines[index - 1].time) > 120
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
                result.append(NSAttributedString(string: (line.speaker?.shortName ?? "Unknown") + "\n", attributes: name))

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

        if let partialText {
            let style = paragraph(spacingBefore: 14)
            result.append(
                NSAttributedString(
                    string: time(nil) + "\t",
                    attributes: [.font: timeFont, .foregroundColor: timeColor, .paragraphStyle: style]))
            result.append(
                NSAttributedString(
                    string: partialText + "\n",
                    attributes: [.font: textFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: style]))
        }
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

        @objc func didScroll(_ notification: Notification) {
            guard let clipView = notification.object as? NSClipView, let textView else { return }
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
            guard let textView, let layoutManager = textView.layoutManager,
                let container = textView.textContainer, let editor
            else { return }
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: index, length: 1), actualCharacterRange: nil)
            var rect = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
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
            scrollToEndOfDocument(nil)
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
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
