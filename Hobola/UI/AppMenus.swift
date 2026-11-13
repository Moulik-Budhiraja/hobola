import AppKit
import SwiftUI

// The menu bar's Edit, Person and Controls items. Every action with a
// shortcut is here, so Help-menu search finds it and the shortcut is taught
// the way the Mac teaches shortcuts. The menu bar only exists while the
// main window is open.

/// Undo and Redo for changes made by hand. A field being typed in keeps its
/// own undo. The one exception is the panel's field while it is empty, as it
/// is straight after a voice is named: there ⌘Z takes back the naming, not
/// the typing that led to it.
struct UndoMenuItems: View {
    let model: AppModel

    private var field: NSTextView? { NSApp.keyWindow?.firstResponder as? NSTextView }

    var body: some View {
        Button(model.undoTitle) {
            let isEmptyPanelField = model.palette.isOpen && field?.string.isEmpty == true
            if let field, field.undoManager?.canUndo == true, !(isEmptyPanelField && !model.undoStack.isEmpty) {
                field.undoManager?.undo()
            } else {
                model.undo()
            }
        }
        .keyboardShortcut("z", modifiers: .command)
        Button(model.redoTitle) {
            let isEmptyPanelField = model.palette.isOpen && field?.string.isEmpty == true
            if let field, field.undoManager?.canRedo == true, !(isEmptyPanelField && !model.redoStack.isEmpty) {
                field.undoManager?.redo()
            } else {
                model.redo()
            }
        }
        .keyboardShortcut("z", modifiers: [.command, .shift])
    }
}

/// Acts on the voice the keyboard is on: a step's voice, the highlighted row
/// on People, or the person whose page is open.
struct PersonMenuItems: View {
    let model: AppModel

    var body: some View {
        let person = model.focusedSpeaker
        let palette = model.palette
        let isUnnamed = person.map { $0.name == nil && !$0.isMe } ?? false
        Button(isUnnamed || person == nil ? "Name…" : "Rename…") {
            guard let person else { return }
            if isUnnamed { palette.openNaming(at: person.id) } else { palette.openRename(person.id) }
        }
        .disabled(person == nil || palette.isOpen)
        Button("Merge Into…") {
            if let person { palette.openMerge(person.id) }
        }
        .keyboardShortcut("l", modifiers: [.command, .shift])
        .disabled(person == nil || palette.isOpen)
        Button(person?.isMe == true ? "Not Me" : "Mark as Me") {
            if let person { model.setMe(person.id, !person.isMe) }
        }
        .disabled(person == nil || palette.isOpen)
        // With text in the field, ⌘⌫ deletes text instead.
        Button("Discard Voice") {
            guard let person else { return }
            if case .naming = palette.step { palette.discard() } else { model.setDiscarded(person.id, true) }
        }
        .keyboardShortcut(.delete, modifiers: .command)
        .disabled(person == nil || person?.isMe == true || model.focus.fieldHasText)
        Divider()
        Button("Name Voices…") { palette.openNaming() }
            .disabled(palette.isOpen || Palette.unnamed(model, model.library).isEmpty)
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
        .disabled(model.focusedSpeaker == nil)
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
        Button(model.status == .paused ? "Resume Listening" : "Pause Listening") { model.togglePause() }
        Menu("Forget the Last") {
            Button("5 Minutes") { model.forget(last: 5 * 60) }
            Button("15 Minutes") { model.forget(last: 15 * 60) }
            Button("Hour") { model.forget(last: 60 * 60) }
        }
    }
}
