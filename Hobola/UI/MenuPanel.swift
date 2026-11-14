import AppKit
import SwiftUI

// Dropdowns drawn like the website's: a rounded panel under the button with
// 28 pt rows, icons, counts and checkmarks, and a search field where there
// are many choices. Right-click menus stay native.

/// A button that opens a themed panel under itself. The panel closes on a
/// click outside it, Escape, or when `content` calls the close action.
struct ThemedMenu<Label: View, Content: View>: View {
    var width: CGFloat = 260
    var alignment: HorizontalAlignment = .trailing
    var onOpenChange: ((Bool) -> Void)?
    /// For menus that start with a search field.
    var takesKeyboard = false
    /// HOBOLA_OPEN_MENU=<name> opens it at launch in a debug build, for screenshots.
    var debugName: String?
    @ViewBuilder let content: (_ close: @escaping () -> Void) -> Content
    @ViewBuilder let label: (_ isOpen: Bool) -> Label

    @State private var presenter = MenuPanelPresenter()
    @State private var frame = ButtonFrame()

    var body: some View {
        Button {
            if presenter.isOpen {
                presenter.close()
            } else {
                open()
            }
        } label: {
            label(presenter.isOpen)
        }
        .buttonStyle(.plain)
        // Where the button is, from SwiftUI rather than an AppKit view: rows
        // show these buttons on hover, and AppKit views coming and going
        // during hover handling crash.
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.rect = $0 }
        .onDisappear { presenter.close() }
        #if DEBUG
            .task {
                guard let debugName, ProcessInfo.processInfo.environment["HOBOLA_OPEN_MENU"] == debugName else { return }
                try? await Task.sleep(for: .seconds(2))
                open()
            }
        #endif
    }

    private func open() {
        // The window that was clicked, or the frontmost one when opened at launch.
        guard let window = NSApp.currentEvent?.window ?? NSApp.keyWindow ?? NSApp.mainWindow,
            let root = window.contentView
        else { return }
        // SwiftUI's global space is the window's hosting view, which is flipped.
        let rect = root.convert(frame.rect, to: nil)
        presenter.open(
            in: window, under: rect, width: width, alignment: alignment, takesKeyboard: takesKeyboard,
            content: { close in AnyView(content(close)) },
            onChange: onOpenChange)
    }
}

/// The button's frame, kept outside SwiftUI's state so moving doesn't redraw it.
final class ButtonFrame {
    var rect: CGRect = .zero
}

/// The view a panel opens under.
final class PanelAnchor {
    weak var view: NSView?
}

struct PanelAnchorView: NSViewRepresentable {
    let anchor: PanelAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

/// Opens and closes one panel, and watches for the clicks and keys that close it.
@MainActor
@Observable
final class MenuPanelPresenter {
    private(set) var isOpen = false
    @ObservationIgnored private var panel: MenuPanel?
    @ObservationIgnored private var monitors: [Any] = []
    @ObservationIgnored private var resizeObserver: NSObjectProtocol?
    @ObservationIgnored private var parentObserver: NSObjectProtocol?
    @ObservationIgnored private var onChange: ((Bool) -> Void)?

    func open(
        in window: NSWindow, under rect: NSRect, width: CGFloat, alignment: HorizontalAlignment,
        takesKeyboard: Bool, content: (@escaping () -> Void) -> AnyView, onChange: ((Bool) -> Void)?
    ) {
        close()
        self.onChange = onChange
        let root = content { [weak self] in self?.close() }
            .frame(width: width)
            .padding(4)
            .background(Theme.menuBackground, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.separator))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        // The panel follows its content's size, as when a search narrows the list.
        let host = NSHostingController(rootView: root)
        host.sizingOptions = [.preferredContentSize]
        let size = host.view.fittingSize

        let panel = MenuPanel(
            contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
            backing: .buffered, defer: false)
        panel.contentViewController = host
        panel.setContentSize(size)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.isReleasedWhenClosed = false
        panel.appearance = window.effectiveAppearance
        // Opened above the button when there's no room under it, and kept
        // there as it resizes: a search narrowing the list would otherwise
        // flip it under the button while the owner types.
        let above = Self.place(panel, in: window, under: rect, alignment: alignment, above: nil)
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification, object: panel, queue: .main
        ) { [weak panel, weak window] _ in
            MainActor.assumeIsolated {
                guard let panel, let window else { return }
                Self.place(panel, in: window, under: rect, alignment: alignment, above: above)
            }
        }
        window.addChildWindow(panel, ordered: .above)
        // Only a menu with a text field takes the keyboard. Taking it from
        // the menu bar's window would make that window close underneath.
        if takesKeyboard {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.becomesKeyOnlyIfNeeded = true
            panel.orderFront(nil)
        }
        // The panel goes with the window it opened from.
        parentObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.close() }
        }

        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
                [weak self, weak window] event in
                if event.window !== self?.panel {
                    self?.close()
                    // A click on the button that opened it only closes it.
                    if event.window === window, rect.contains(event.locationInWindow) {
                        return nil
                    }
                }
                return event
            },
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                if event.keyCode == 53 {  // Escape
                    self?.close()
                    return nil
                }
                return event
            },
            NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
                self?.close()
            },
        ].compactMap { $0 }
        self.panel = panel
        isOpen = true
        onChange?(true)
    }

    func close() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        resizeObserver = nil
        if let parentObserver { NotificationCenter.default.removeObserver(parentObserver) }
        parentObserver = nil
        guard let panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        self.panel = nil
        isOpen = false
        onChange?(false)
    }

    /// Under the view, lined up with its leading or trailing edge, kept on
    /// screen: above it when there's no room under it, unless `above` has
    /// already decided. Returns whether it went above.
    @discardableResult
    private static func place(
        _ panel: NSPanel, in window: NSWindow, under button: NSRect, alignment: HorizontalAlignment, above: Bool?
    ) -> Bool {
        let rect = window.convertToScreen(button)
        let size = panel.frame.size
        var x = alignment == .leading ? rect.minX : rect.maxX - size.width
        let screen = window.screen?.visibleFrame
        let goesAbove = above ?? (screen.map { rect.minY - 4 - size.height < $0.minY + 8 } ?? false)
        let y = goesAbove ? rect.maxY + 4 : rect.minY - 4 - size.height
        if let screen { x = min(max(x, screen.minX + 8), screen.maxX - size.width - 8) }
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        return goesAbove
    }
}

/// A borderless panel that can take typing, for menus with a search field.
final class MenuPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Rows

/// One choice: an icon, its title, a count or shortcut, and a checkmark.
struct MenuRow: View {
    let title: String
    var symbol: String?
    var icon: AnyView?
    var trailing: String?
    var checked = false
    var isDestructive = false
    var depth = 0
    var isActive = false
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if let icon {
                    icon.frame(width: 18).foregroundStyle(.secondary)
                } else if let symbol {
                    Image(systemName: symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .frame(width: 18)
                }
                Text(title)
                    .font(Theme.body)
                    .lineLimit(1)
                    .foregroundStyle(isDestructive ? AnyShapeStyle(.red) : AnyShapeStyle(.primary))
                Spacer(minLength: 8)
                if let trailing {
                    Text(trailing)
                        .font(Theme.caption)
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                if checked {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.live)
                }
            }
            .padding(.leading, 8 + CGFloat(depth) * 16)
            .padding(.trailing, 8)
            .frame(height: 28)
            .background(isHovering || isActive ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

struct MenuSectionLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(Theme.captionBold)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.top, 6)
            .padding(.bottom, 2)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct MenuDivider: View {
    var body: some View {
        Theme.separator.frame(height: 1).padding(.horizontal, 4).padding(.vertical, 4)
    }
}

/// The grey square or capsule a themed menu's button is drawn as.
struct PillLabel: View {
    let title: String
    var symbol: String?
    var icon: AnyView?
    let isOpen: Bool

    var body: some View {
        HStack(spacing: 6) {
            if let icon { icon } else if let symbol { Image(systemName: symbol).font(.system(size: 11)) }
            Text(title).font(Theme.body).lineLimit(1)
            Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(isOpen ? .primary : .secondary)
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(isOpen ? Theme.fill : Theme.windowBackground, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.separator))
        .contentShape(Capsule())
    }
}
