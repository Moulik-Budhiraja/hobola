import AppKit
import SwiftUI

extension Navigation {
    var canGoBack: Bool { !query.isEmpty || path.count > 1 || current.parent != current }
    var canGoForward: Bool { !ahead.isEmpty }

    /// Back from the keyboard, a swipe or the mouse: out of a search that's
    /// showing first, then to the page before.
    func goBack() {
        if !query.isEmpty {
            query = ""
        } else {
            back()
        }
    }

    /// Returns to the page Back last left.
    func forward() {
        guard let route = ahead.popLast() else { return }
        // Opening a page clears what's ahead, which is still ahead here.
        let rest = ahead
        if case .settings(let section) = route { openSettings(section) } else { push(route) }
        ahead = rest
    }

    /// Leaves a page that's gone, such as a deleted note, which Forward
    /// shouldn't return to.
    func leave(_ route: Route) {
        if current == route, query.isEmpty { back() }
        ahead.removeAll { $0 == route }
    }
}

/// Moves between the main window's pages: ⌘[ and ⌘], Escape on a note, a
/// two-finger swipe, and a mouse's back and forward buttons. Escape first
/// closes or stops whatever is in the way.
@MainActor
final class NavigationInput {
    private weak var window: NSWindow?
    private let navigation: Navigation
    private let model: AppModel
    private var monitor: Any?
    /// Whether the scroll gesture going on has been seen as a swipe or a scroll.
    private var gestureDecided = false

    init(window: NSWindow, navigation: Navigation, model: AppModel) {
        self.window = window
        self.navigation = navigation
        self.model = model
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .otherMouseDown, .swipe, .scrollWheel]) {
            [weak self] event in
            let handled = MainActor.assumeIsolated { self?.handle(event) ?? false }
            return handled ? nil : event
        }
    }

    private func handle(_ event: NSEvent) -> Bool {
        guard let window, event.window === window else { return false }
        switch event.type {
        case .keyDown:
            if event.keyCode == 53 { return escape(in: window, modifiers: event.modifierFlags) }
            // ⌘[ and ⌘], here as well as in the Go menu, so they work
            // whenever the window has the keyboard.
            guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return false }
            switch event.charactersIgnoringModifiers {
            case "[": navigation.goBack()
            case "]": navigation.forward()
            default: return false
            }
            return true
        case .otherMouseDown:
            // A mouse's side buttons.
            switch event.buttonNumber {
            case 3: navigation.goBack()
            case 4: navigation.forward()
            default: return false
            }
            return true
        case .swipe:
            // Three fingers, when the trackpad is set to change pages that way.
            if event.deltaX > 0 { navigation.goBack() } else if event.deltaX < 0 { navigation.forward() } else { return false }
            return true
        case .scrollWheel:
            return trackSwipe(event)
        default:
            return false
        }
    }

    /// Escape closes find, then stops a clip, then goes back from a note.
    /// A text field being typed in and an open menu keep their own Escape.
    private func escape(in window: NSWindow, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.intersection([.command, .option, .control, .shift]).isEmpty else { return false }
        if let text = window.firstResponder as? NSTextView, text.isEditable { return false }
        if !(window.childWindows ?? []).isEmpty { return false }
        guard navigation.query.isEmpty else { return false }
        // The panel and the People page's highlight have their own Escape.
        if model.palette.isOpen || navigation.current == .people { return false }
        if case .note = navigation.current, let find = navigation.find, find.isOpen {
            find.close()
            return true
        }
        if model.playingClip != nil {
            model.stopClip()
            return true
        }
        if case .note = navigation.current {
            navigation.back()
            return true
        }
        return false
    }

    /// Two fingers sideways on a trackpad, when the system is set to swipe
    /// between pages. Every page scrolls up and down only, so a gesture that
    /// starts sideways is a swipe. Fingers moving right go back, whichever
    /// way scrolling is set.
    private func trackSwipe(_ event: NSEvent) -> Bool {
        if event.phase == .began { gestureDecided = false }
        guard event.phase == .began || event.phase == .changed, !gestureDecided else { return false }
        let (dx, dy) = (event.scrollingDeltaX, event.scrollingDeltaY)
        guard dx != 0 || dy != 0 else { return false }
        gestureDecided = true
        guard NSEvent.isSwipeTrackingFromScrollEventsEnabled, abs(dx) > abs(dy) else { return false }
        let goesBack = event.isDirectionInvertedFromDevice ? dx > 0 : dx < 0
        guard goesBack ? navigation.canGoBack : navigation.canGoForward else { return false }
        event.trackSwipeEvent(options: [.lockDirection], dampenAmountThresholdMin: -1, max: 1) {
            [weak self] _, phase, _, _ in
            // Ended means the fingers lifted far enough across. Cancelled means they came back.
            guard phase == .ended else { return }
            MainActor.assumeIsolated {
                if goesBack { self?.navigation.goBack() } else { self?.navigation.forward() }
            }
        }
        return true
    }
}

extension MainWindowController {
    enum Destination {
        case back, forward, home, search
    }

    /// From the Go menu. Home and Search open the window if it's closed.
    func go(_ destination: Destination, _ model: AppModel) {
        switch destination {
        case .back: navigation?.goBack()
        case .forward: navigation?.forward()
        case .home:
            show(model)
            navigation?.select(.home)
        case .search:
            let wasKey = window?.isKeyWindow == true
            if !wasKey { show(model) }
            // Showing the window clears its focus a moment later.
            DispatchQueue.main.asyncAfter(deadline: .now() + (wasKey ? 0 : 0.3)) { [weak self] in
                self?.navigation?.focusSearch()
            }
        }
    }
}

/// The Go menu, which is where the shortcuts for moving between pages show.
struct GoCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandMenu("Go") {
            Button("Back") { MainWindowController.shared.go(.back, model) }
                .keyboardShortcut("[", modifiers: .command)
            Button("Forward") { MainWindowController.shared.go(.forward, model) }
                .keyboardShortcut("]", modifiers: .command)
            Divider()
            Button("Home") { MainWindowController.shared.go(.home, model) }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Search") { MainWindowController.shared.go(.search, model) }
                .keyboardShortcut("k", modifiers: .command)
        }
    }
}
