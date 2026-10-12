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
        view.font = .systemFont(ofSize: 13)
        view.textColor = .labelColor
        return view
    }

    func updateNSView(_ view: LineTextView, context: Context) {
        if view.string != text {
            view.string = text
        }
        view.makeMenu = menu
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: LineTextView, context: Context) -> CGSize? {
        guard let container = view.textContainer, let layoutManager = view.layoutManager else { return nil }
        let width = proposal.width ?? 300
        container.containerSize = NSSize(width: width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        return CGSize(width: width, height: ceil(layoutManager.usedRect(for: container).height))
    }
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
