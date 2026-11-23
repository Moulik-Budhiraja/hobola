import AppKit
import SwiftUI

// The menu bar's Edit, View, Person and Controls items. Every action with a
// shortcut is here, so Help-menu search finds it and the shortcut is taught
// the way the Mac teaches shortcuts. The menu bar only exists while the
// main window is open.

/// Undo and Redo for changes made by hand. A field being typed in keeps its
/// own undo. The one exception is the panel's field: while it is empty, as it
/// is straight after a voice is named, or while the undo line is showing and
/// nothing has been typed since, ⌘Z takes back the change, not the typing.
struct UndoMenuItems: View {
    let model: AppModel

    var body: some View {
        Button(model.undoTitle) { Self.undo(model) }
            .keyboardShortcut("z", modifiers: .command)
        Button(model.redoTitle) { Self.redo(model) }
            .keyboardShortcut("z", modifiers: [.command, .shift])
    }

    private static var field: NSTextView? {
        (NSApp.keyWindow ?? MainWindowController.shared.window)?.firstResponder as? NSTextView
    }

    static func undo(_ model: AppModel) {
        let field = field
        let undoesChange = PanelUndo.undoesChange(
            fieldCanUndo: field?.undoManager?.canUndo == true, fieldIsEmpty: field?.string.isEmpty == true,
            isPanelOpen: model.palette.isOpen, hasChange: !model.undoStack.isEmpty,
            changeIsNewest: model.undoLine.map { $0.at > model.palette.typedAt } ?? false)
        if undoesChange { model.undo() } else { field?.undoManager?.undo() }
    }

    static func redo(_ model: AppModel) {
        let field = field
        let isEmptyPanelField = model.palette.isOpen && field?.string.isEmpty == true
        if let field, field.undoManager?.canRedo == true, !(isEmptyPanelField && !model.redoStack.isEmpty) {
            field.undoManager?.redo()
        } else {
            model.redo()
        }
    }
}

/// Edit › Search…, which is ⌘K.
struct SearchMenuItems: View {
    let model: AppModel

    var body: some View {
        Divider()
        Button("Search…") {
            if MainWindowController.shared.window?.isVisible != true { MainWindowController.shared.show(model) }
            model.palette.toggleRoot()
        }
            .keyboardShortcut("k", modifiers: .command)
    }
}

/// View: the sidebar's pages, and ⌘J for the actions of the row or page in hand.
struct ViewMenuItems: View {
    let model: AppModel

    var body: some View {
        let palette = model.palette
        Button("Home") { go(.home) }
        Button("People") { go(.people) }
        Button("My Notes") { go(.space) }
        Divider()
        Button("Actions…") { palette.openActions() }
            .keyboardShortcut("j", modifiers: .command)
            .disabled(!canAct)
        Divider()
    }

    private var canAct: Bool {
        let palette = model.palette
        guard let item = palette.step == .root ? palette.selectedItem : palette.isOpen ? nil : palette.pageItem else { return false }
        return !palette.actions(for: item).isEmpty
    }

    private func go(_ route: Route) {
        model.palette.close()
        MainWindowController.shared.select(route)
    }
}

/// Acts on the voice the keyboard is on: a step's voice, the row selected in
/// ⌘K, the highlighted row on People, or the person whose page is open.
struct PersonMenuItems: View {
    let model: AppModel

    var body: some View {
        let person = model.focusedSpeaker
        let palette = model.palette
        let isUnnamed = person.map { $0.name == nil && !$0.isMe } ?? false
        // From a row of ⌘K these go through the palette, which comes back to that row.
        let row = palette.selectedItem
        let inStep = palette.isOpen && row == nil
        Button(isUnnamed || person == nil ? "Name…" : "Rename…") {
            guard let person else { return }
            if let row {
                palette.perform(isUnnamed ? .name : .rename, on: row)
            } else if isUnnamed {
                palette.openNaming(at: person.id)
            } else {
                palette.openRename(person.id)
            }
        }
        .disabled(person == nil || inStep)
        Button("Merge Into…") {
            guard let person else { return }
            if let row { palette.perform(.merge, on: row) } else { palette.openMerge(person.id) }
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(person == nil || inStep)
        Button(person?.isMe == true ? "Not Me" : "Mark as Me") {
            guard let person else { return }
            if let row, !person.isMe { palette.perform(.markMe, on: row) } else { model.setMe(person.id, !person.isMe) }
        }
        .disabled(person == nil || inStep)
        // With text in the field, ⌘⌫ deletes text instead.
        Button("Discard Voice") {
            guard let person else { return }
            if case .naming = palette.step {
                palette.discard()
            } else if let row {
                palette.perform(.discard, on: row)
            } else {
                model.setDiscarded(person.id, true)
            }
        }
        .keyboardShortcut(.delete, modifiers: .command)
        .disabled(person == nil || person?.isMe == true || model.focus.fieldHasText)
        Divider()
        Button("Name Voices…") { palette.openNaming() }
            .disabled((palette.isOpen && palette.step != .root) || Palette.unnamed(model, model.library).isEmpty)
    }
}

struct ControlsMenuItems: View {
    let model: AppModel

    @AppStorage(AppModel.auditionKey) private var auditions = false

    var body: some View {
        Button("Play") {
            if model.palette.isOpen {
                model.palette.playOrFlip()
            } else if let person = model.focusedSpeaker {
                model.togglePlay(model.palette.sample(person.id))
            }
        }
        .keyboardShortcut("y", modifiers: .command)
        .disabled(model.palette.isOpen ? !model.palette.canPlay : model.focusedSpeaker == nil)
        Button("Skip Back") { model.clips.skip(-3) }
            .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            .disabled(model.clips.clip == nil)
        Button("Skip Forward") { model.clips.skip(3) }
            .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            .disabled(model.clips.clip == nil)
        Toggle("Audition While Browsing", isOn: $auditions)
        Divider()
        Button("Go to Current Conversation") {
            if let live = model.library.live { MainWindowController.shared.show(model, route: .note(live.id)) }
        }
        .keyboardShortcut("l", modifiers: .command)
        .disabled(model.library.live == nil)
        Button("Cut Here") { Task { await model.cut() } }
            .keyboardShortcut("x", modifiers: [.command, .option])
            .disabled(!model.canCutNow)
        Button(model.status == .paused ? "Resume Listening" : "Pause Listening") { model.togglePause() }
        Menu("Forget the Last") {
            Button("5 Minutes") { model.forget(last: 5 * 60) }
            Button("15 Minutes") { model.forget(last: 15 * 60) }
            Button("Hour") { model.forget(last: 60 * 60) }
        }
    }
}
