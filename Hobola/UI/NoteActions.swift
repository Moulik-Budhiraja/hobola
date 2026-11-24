import AppKit
import SwiftUI

// What the owner can do to a note by hand: rename or delete it, from its
// page or its row.

/// A note's title. Clicking it edits it in place: Return saves, Escape puts
/// it back.
struct NoteTitle: View {
    let model: AppModel
    let thread: Library.Thread
    @Binding var isEditing: Bool

    @State private var draft = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        if isEditing {
            // Wraps like the title it replaces.
            TextField("Title", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(Theme.pageTitle)
                .tracking(-0.68)
                .focused($isFocused)
                .onKeyPress(.return) {
                    save()
                    return .handled
                }
                .onSubmit(save)
                .onExitCommand { isEditing = false }
                .onAppear {
                    draft = thread.title
                    // After the menu that started it has closed.
                    DispatchQueue.main.async { isFocused = true }
                }
                // Clicking away keeps what was typed, as in Finder.
                .onChange(of: isFocused) { _, focused in if !focused { save() } }
                .onClickAway(save)
        } else {
            Text(thread.title)
                .font(Theme.pageTitle)
                .tracking(-0.68)
                .contentShape(Rectangle())
                .onTapGesture { if !thread.isUnsorted { isEditing = true } }
        }
    }

    private func save() {
        guard isEditing else { return }
        isEditing = false
        model.renameNote(thread.id, to: draft)
    }
}

/// The "…" on a note's page.
struct NoteMoreMenu: View {
    let model: AppModel
    let thread: Library.Thread
    let rename: () -> Void

    @Environment(Navigation.self) private var navigation

    var body: some View {
        ThemedMenu(width: 200, debugName: "note-more") { close in
            VStack(spacing: 0) {
                MenuRow(title: "Rename…", symbol: "pencil") {
                    close()
                    rename()
                }
                if thread.parts.last?.topic.isClosed == false && model.canCutNow {
                    MenuRow(title: "Cut Here", symbol: "scissors") {
                        close()
                        Task { await model.cut() }
                    }
                }
                MenuDivider()
                MenuRow(title: "Delete…", symbol: "trash", isDestructive: true) {
                    close()
                    if model.confirmDeletingNote(thread) { navigation.leave(.note(thread.id)) }
                }
            }
        } label: { isOpen in
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isOpen ? .primary : .secondary)
                .frame(width: 26, height: 26)
                .background(isOpen ? Theme.fill : .clear, in: Circle())
                .contentShape(Circle())
        }
        .help("More")
    }
}

/// Right-clicking a note's row: open it, rename it, copy it or a link to it,
/// or delete it. Links for other people stay in the row's "…".
struct NoteRowMenu: View {
    let model: AppModel
    let navigation: Navigation
    let thread: Library.Thread

    @AppStorage("sharesTranscript") private var includesTranscript = true

    var body: some View {
        Button("Open") { navigation.push(.note(thread.id)) }
        if !thread.isUnsorted {
            Button("Rename…") {
                // After the menu has closed.
                DispatchQueue.main.async {
                    if let title = promptForTitle(thread.title) { model.renameNote(thread.id, to: title) }
                }
            }
        }
        Divider()
        Button("Copy as Markdown") {
            NoteDocument(thread: thread, model: model, includesTranscript: includesTranscript).copy()
        }
        if !thread.isUnsorted {
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(AppModel.link(toNote: thread.id), forType: .string)
            }
            Divider()
            Button("Delete…") {
                DispatchQueue.main.async {
                    if model.confirmDeletingNote(thread) { navigation.leave(.note(thread.id)) }
                }
            }
        }
    }
}

extension View {
    /// Calls `action` when the window gets a click outside this view. A
    /// field edited in place uses it to end the edit wherever the owner
    /// clicks, as renaming in Finder does: a click on something that takes
    /// the keyboard already ends it, and this covers everything else.
    func onClickAway(_ action: @escaping () -> Void) -> some View {
        background(ClickAwayMonitor(action: action))
    }
}

private struct ClickAwayMonitor: NSViewRepresentable {
    let action: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) { view.action = action }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) { view.stopWatching() }

    final class MonitorView: NSView {
        var action: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopWatching()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window,
                    !self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                else { return event }
                // After the click has landed, so a button it was on still works.
                DispatchQueue.main.async { self.action?() }
                return event
            }
        }

        func stopWatching() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }

        // Clicks go to the field it sits behind.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// Asks for a note's new title, from a list where it can't be edited in
/// place. Nil when cancelled.
@MainActor
func promptForTitle(_ current: String) -> String? {
    let alert = NSAlert()
    alert.messageText = "Rename Note"
    let field = NSTextField(string: current)
    field.frame = NSRect(x: 0, y: 0, width: 280, height: 22)
    alert.accessoryView = field
    alert.addButton(withTitle: "Rename")
    alert.addButton(withTitle: "Cancel")
    alert.window.initialFirstResponder = field
    return alert.runModal() == .alertFirstButtonReturn ? field.stringValue : nil
}

extension AppModel {
    /// The link that opens a note here, as agents and other notes write it.
    nonisolated static func link(toNote id: Int) -> String { "hobola://note/\(id)" }

    /// Asks, then deletes the note with its transcript and audio. True when
    /// it was deleted.
    @discardableResult
    func confirmDeletingNote(_ thread: Library.Thread) -> Bool {
        guard confirmDelete("Delete “\(thread.title)”?", detail: "Its transcript and audio are deleted too.") else {
            return false
        }
        deleteNote(thread.id)
        return true
    }
}
