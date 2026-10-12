import AppKit
import SwiftUI

/// Wrapping text that can be selected with the left mouse button. A right-click
/// inside a selection shows the system menu (Copy, Look Up). A right-click
/// anywhere else shows `menu` without selecting the word under the pointer,
/// which SwiftUI's selectable `Text` always does.
struct SelectableLineText: NSViewRepresentable {
    let text: String
    let menu: () -> NSMenu

    func makeNSView(context: Context) -> LineTextView {
        let view = LineTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        // SwiftUI sets the frame. A text view that also resizes itself to fit
        // its text fights that layout.
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.font = Self.font
        view.textColor = .labelColor
        return view
    }

    func updateNSView(_ view: LineTextView, context: Context) {
        if view.string != text {
            view.string = text
        }
        view.makeMenu = menu
    }

    /// Measures the text without touching the view. Changing the view's text
    /// container here resizes it, which makes SwiftUI ask for the size again,
    /// and that loop pinned the main thread.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: LineTextView, context: Context) -> CGSize? {
        let proposedWidth = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let bounds = (text as NSString).boundingRect(
            with: NSSize(width: proposedWidth ?? .greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: Self.font])
        return CGSize(width: proposedWidth ?? ceil(bounds.width), height: ceil(bounds.height))
    }

    static let font = NSFont.systemFont(ofSize: 13)
}

final class LineTextView: NSTextView {
    var makeMenu: (() -> NSMenu)?

    override func rightMouseDown(with event: NSEvent) {
        let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
        let selection = selectedRange()
        if selection.length > 0 && NSLocationInRange(index, selection) {
            super.rightMouseDown(with: event)
            return
        }
        setSelectedRange(NSRange(location: 0, length: 0))
        if let menu = makeMenu?() {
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
