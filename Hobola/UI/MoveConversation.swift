import SwiftUI

/// "Move to…" on a finished conversation: recent notes to move it to,
/// narrowed by a search, and a way to start a new note with it.
struct MoveConversationMenu: View {
    let model: AppModel
    let thread: Library.Thread
    let conversation: Library.Conversation

    @Environment(Navigation.self) private var navigation

    var body: some View {
        // Only the newest conversation's menu opens for a screenshot run.
        let isNewest = thread.conversations.last(where: { !$0.isLive })?.id == conversation.id
        ThemedMenu(width: 300, takesKeyboard: true, debugName: isNewest ? "move-conversation" : nil) { close in
            MoveConversationList(model: model, thread: thread, close: close, move: move)
        } label: { _ in
            MoveLabel()
        }
        .disabled(!canMove)
    }

    /// Only lines the segmenter has filed can move. One it hasn't reached
    /// would be skipped when it gets there, along with the lines before it.
    private var canMove: Bool {
        !thread.isUnsorted && conversation.lines.allSatisfy { model.topicAssignments[$0.segmentId] != nil }
    }

    private func move(to destination: Int?) {
        let ids = Set(conversation.lines.map(\.segmentId))
        let source = thread.id
        Task {
            await model.move(ids, to: destination)
            // Its last conversation went, so the note is gone.
            // The library is built off the main thread, so wait for one with the move in it.
            if await model.currentLibrary().thread(source) == nil { navigation.leave(.note(source)) }
        }
    }
}

/// The link's text, grey while the conversation can't be moved.
private struct MoveLabel: View {
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Text("Move to…")
            .font(Theme.subheadline)
            .foregroundStyle(isEnabled ? AnyShapeStyle(Theme.live) : AnyShapeStyle(.tertiary))
            .contentShape(Rectangle())
            .pointerOnHover(isEnabled)
    }
}

private struct MoveConversationList: View {
    let model: AppModel
    let thread: Library.Thread
    let close: () -> Void
    let move: (Int?) -> Void

    @State private var query = ""
    @FocusState private var isFocused: Bool

    /// Without a search, the notes talked about most recently.
    private static let shown = 30

    var body: some View {
        let notes = self.notes
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                TextField("Search", text: $query)
                    .textFieldStyle(.plain)
                    .font(Theme.body)
                    .focused($isFocused)
                    .onSubmit { if let first = notes.first { choose(first.id) } }
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            MenuDivider()
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(notes) { note in
                        MenuRow(title: note.title, symbol: "note.text", trailing: Format.lastTalked(note.lastStarted)) {
                            choose(note.id)
                        }
                    }
                    if notes.isEmpty {
                        Text("No matches")
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(height: min(CGFloat(max(notes.count, 1)) * 28 + 4, 320))
            MenuDivider()
            MenuRow(title: "New Note", symbol: "square.and.pencil") { choose(nil) }
        }
        .onAppear { isFocused = true }
    }

    /// Every other note, most recently talked about first.
    private var notes: [Library.Thread] {
        let others = model.library.threads.filter { !$0.isUnsorted && $0.id != thread.id }
        let words = query.lowercased().split(separator: " ")
        guard !words.isEmpty else { return Array(others.prefix(Self.shown)) }
        return Array(
            others.filter { note in words.allSatisfy { note.title.lowercased().contains($0) } }.prefix(Self.shown))
    }

    private func choose(_ destination: Int?) {
        close()
        move(destination)
    }
}
