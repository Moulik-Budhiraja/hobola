#if DEBUG
    import AppKit
    import Foundation

    /// `HOBOLA_KEYS=<file>`: plays the key presses and clicks written to that
    /// file, a line at a time as lines are added, through the app's own event
    /// queue. For driving a test run when nothing outside the app can send it
    /// keys. A line is a key with its modifiers ("cmd+k", "shift+cmd+l",
    /// "down", "return", "esc", "space", "delete", "tab"), "text:<words>" to
    /// type, or "click:<x>,<y>" / "rclick:<x>,<y>" in the window's points
    /// from its top left. The menu bar's shortcuts (⌘Y, ⇧⌘L, ⌘⌫, ⌘Z, ⇧⌘Z,
    /// ⌘L) run their actions directly: see `menu`.
    @MainActor
    enum DebugKeys {
        private static let codes: [String: UInt16] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
            "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26,
            "8": 28, "0": 29, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
            "return": 36, "tab": 48, "space": 49, "delete": 51, "esc": 53, "left": 123, "right": 124, "down": 125, "up": 126,
            ".": 47, ",": 43, "'": 39, "-": 27,
        ]
        private static let specials: [String: String] = [
            "return": "\r", "tab": "\t", "space": " ", "delete": "\u{7F}", "esc": "\u{1B}",
            "left": "\u{F702}", "right": "\u{F703}", "down": "\u{F701}", "up": "\u{F700}",
        ]

        static func runIfAsked(_ model: AppModel) async {
            guard let path = ProcessInfo.processInfo.environment["HOBOLA_KEYS"] else { return }
            self.model = model
            var done = 0
            while true {
                try? await Task.sleep(for: .milliseconds(100))
                guard let main = MainWindowController.shared.window,
                    let lines = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n").map(String.init),
                    lines.count > done
                else { continue }
                for line in lines[done...] {
                    // "window:popover" sends what follows to the window with that title.
                    if line.hasPrefix("window:") {
                        target = String(line.dropFirst(7))
                        continue
                    }
                    let window = target.isEmpty ? main : NSApp.windows.first { $0.title == target } ?? main
                    // The window takes the keys without the app coming to the front.
                    if !window.isKeyWindow { window.makeKey() }
                    play(line, in: window)
                    try? await Task.sleep(for: .milliseconds(250))
                }
                done = lines.count
                try? await Task.sleep(for: .milliseconds(300))
                DebugRun.log(state(main, model))
                DebugRun.log("keys done \(done)")
            }
        }

        /// What the palette and the window are showing, for checking a run without a screenshot.
        private static func state(_ window: NSWindow, _ model: AppModel) -> String {
            let palette = model.palette
            let rows = palette.step == .root
                ? palette.rootRows.map { "\($0.section):\($0.title(model).prefix(28))" }
                : (palette.rows() + palette.footRows()).map { $0.id }
            let selected = palette.step == .root
                ? palette.list.selectedIndex.map(String.init) ?? "-" : palette.highlight.map(String.init) ?? "-"
            let responder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            return """
                state: step=\(palette.step.map { String(describing: $0).prefix(40) } ?? "closed") text="\(palette.text)" \
                selected=\(selected) verb=\(palette.verb ?? "-") notice=\(palette.notice?.text ?? "-") \
                undo=\(model.undoLine?.text ?? "-") route=\(MainWindowController.shared.currentRoute.map { String(describing: $0) } ?? "-") \
                responder=\(responder) playing=\(model.clips.clip != nil) status=\(model.statusLine.text)
                rows(\(rows.count)): \(rows.prefix(24).joined(separator: " | "))
                """
        }

        private static func play(_ line: String, in window: NSWindow) {
            if line == "menus" {
                // What the menu bar holds, with each item's shortcut.
                for menu in NSApp.mainMenu?.items ?? [] {
                    let items = (menu.submenu?.items ?? []).filter { !$0.isSeparatorItem }.map { item in
                        let shift = item.keyEquivalentModifierMask.contains(.shift) ? "⇧" : ""
                        let option = item.keyEquivalentModifierMask.contains(.option) ? "⌥" : ""
                        return item.title + (item.keyEquivalent.isEmpty ? "" : " [\(option)\(shift)⌘\(item.keyEquivalent)]")
                    }
                    DebugRun.log("menu \(menu.title): \(items.joined(separator: " · "))")
                }
            } else if line.hasPrefix("text:") {
                for character in line.dropFirst(5) { key(String(character), [], in: window) }
            } else if line.hasPrefix("click:") || line.hasPrefix("rclick:") {
                let parts = line.split(separator: ":")[1].split(separator: ",").compactMap { Double($0) }
                guard parts.count == 2 else { return }
                let isRight = line.hasPrefix("r")
                let point = NSPoint(x: parts[0], y: Double(window.frame.height) - parts[1])
                for type: NSEvent.EventType in isRight ? [.rightMouseDown, .rightMouseUp] : [.leftMouseDown, .leftMouseUp] {
                    if let event = NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
                    {
                        NSApp.postEvent(event, atStart: false)
                    }
                }
            } else {
                var parts = line.lowercased().split(separator: "+").map(String.init)
                guard let name = parts.popLast() else { return }
                var flags: NSEvent.ModifierFlags = []
                for part in parts {
                    switch part {
                    case "cmd": flags.insert(.command)
                    case "shift": flags.insert(.shift)
                    case "ctrl": flags.insert(.control)
                    case "option": flags.insert(.option)
                    default: break
                    }
                }
                key(name, flags, in: window)
            }
        }

        private static weak var model: AppModel?
        private static var target = ""

        /// SwiftUI leaves the menu bar's items as they were while the app isn't in front, so a
        /// posted shortcut finds them disabled. These do what the items in AppMenus.swift do,
        /// under the same conditions. True when the shortcut is one of the menu bar's.
        private static func menu(_ shortcut: String, _ model: AppModel) -> Bool {
            let palette = model.palette
            let person = model.focusedSpeaker
            let row = palette.selectedItem
            let inStep = palette.isOpen && row == nil
            let field = MainWindowController.shared.window?.firstResponder as? NSTextView
            var ran = true
            switch shortcut {
            case "cmd+y":
                if palette.isOpen ? palette.canPlay : person != nil {
                    if palette.isOpen { palette.playOrFlip() } else if let person { model.togglePlay(palette.sample(person.id)) }
                } else { ran = false }
            case "shift+cmd+l":
                if let person, !inStep {
                    if let row { palette.perform(.merge, on: row) } else { palette.openMerge(person.id) }
                } else { ran = false }
            case "cmd+delete":
                // With text in the field the window's monitor deletes text, as for a real key.
                if let field, !field.string.isEmpty { return false }
                if let person, !person.isMe, !model.focus.fieldHasText {
                    if case .naming = palette.step {
                        palette.discard()
                    } else if let row {
                        palette.perform(.discard, on: row)
                    } else {
                        model.setDiscarded(person.id, true)
                    }
                } else { ran = false }
            case "cmd+z":
                UndoMenuItems.undo(model)
            case "shift+cmd+z":
                UndoMenuItems.redo(model)
            case "cmd+l":
                if let live = model.library.live { MainWindowController.shared.show(model, route: .note(live.id)) } else { ran = false }
            case "cmd+a":
                field?.selectAll(nil)
            default:
                return false
            }
            DebugRun.log("menu \(shortcut) \(ran ? "ran" : "disabled")")
            return true
        }

        private static func line(_ flags: NSEvent.ModifierFlags, _ name: String) -> String {
            (flags.contains(.shift) ? "shift+" : "") + (flags.contains(.command) ? "cmd+" : "") + name
        }

        private static func key(_ name: String, _ flags: NSEvent.ModifierFlags, in window: NSWindow) {
            let lower = name.lowercased()
            var flags = flags
            if name != lower, name.count == 1 { flags.insert(.shift) }
            if ["left", "right", "down", "up"].contains(lower) { flags.insert([.numericPad, .function]) }
            let characters = specials[lower] ?? (flags.contains(.shift) ? name.uppercased() : name)
            let plain = specials[lower] ?? lower
            for type: NSEvent.EventType in [.keyDown, .keyUp] {
                // The window's own monitor takes these; every other shortcut is a menu's, which
                // an app that isn't in front doesn't look up for a posted event.
                let isMonitored = ["k", "j", "up", "down", "return"].contains(lower) || Int(lower) != nil
                if let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: flags.contains(.control) ? plain : characters,
                    charactersIgnoringModifiers: flags.contains(.shift) ? characters : plain, isARepeat: false,
                    keyCode: codes[lower] ?? (name == " " ? 49 : 0))
                {
                    if type == .keyDown, flags.contains(.command), !isMonitored, let model, menu(line(flags, lower), model) {
                        return
                    }
                    NSApp.postEvent(event, atStart: false)
                }
            }
        }
    }
#endif
