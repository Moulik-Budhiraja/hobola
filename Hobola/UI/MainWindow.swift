import AppKit
import SwiftUI

/// Opens the main window. Hobola lives in the menu bar, so it only shows in
/// the Dock and app switcher while this window is open.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()

    private(set) var window: NSWindow?
    private(set) var navigation: Navigation?
    /// Escape, swipes and the mouse's side buttons, for moving between pages.
    private var input: NavigationInput?

    /// Shows the window, opening `route` in it if given.
    func show(_ model: AppModel, route: Route? = nil) {
        let window = self.window ?? makeWindow(model)
        self.window = window
        if let route {
            if case .settings(let section) = route { navigation?.openSettings(section) } else { navigation?.push(route) }
        }
        #if DEBUG
            // Screenshot runs open the window behind everything, without taking focus.
            if let route = ProcessInfo.processInfo.environment["HOBOLA_ROUTE"] {
                if ProcessInfo.processInfo.environment["HOBOLA_LIGHT"] == "1" { NSApp.appearance = NSAppearance(named: .aqua) }
                // HOBOLA_MENUS=1 gives the test window its menu bar, so menu shortcuts can be tried.
                if ProcessInfo.processInfo.environment["HOBOLA_MENUS"] == "1" { NSApp.setActivationPolicy(.regular) }
                window.orderBack(nil)
                if route == "popover" { showPreview(model) }
                return
            }
        #endif
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // Don't start in the search field, which SwiftUI focuses once the window shows.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { window.makeFirstResponder(nil) }
    }

    #if DEBUG
        private var preview: NSWindow?

        /// The popover in a plain window, for screenshots.
        private func showPreview(_ model: AppModel) {
            let window = NSWindow(contentViewController: NSHostingController(rootView: MenuContentView(model: model)))
            window.title = "popover"
            window.orderBack(nil)
            preview = window
        }
    #endif

    private func makeWindow(_ model: AppModel) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1360, height: 880),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "Ebola"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 980, height: 560)
        window.delegate = self

        let navigation = Navigation()
        self.navigation = navigation
        input = NavigationInput(window: window, navigation: navigation, model: model)
        let hosting = NSHostingView(rootView: MainView(model: model, navigation: navigation))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setFrameAutosaveName("Main")
        if !window.setFrameUsingName("Main") { window.center() }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            // ⌘⌫ in any field with text deletes text, in a popover's field
            // too. Without this the menu bar's Discard Voice would take it.
            if event.keyCode == 51, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                let field = event.window?.firstResponder as? NSTextView, !field.string.isEmpty
            {
                field.deleteToBeginningOfLine(nil)
                return nil
            }
            guard let self, let window, event.window === window else { return event }
            return self.handleKey(event, in: window, model: model) ? nil : event
        }
        return window
    }

    private var keyMonitor: Any?
    private var audition: Task<Void, Never>?

    /// The keys a list answers to when no field is being typed in: arrows
    /// move the highlight, Return acts on it and Space plays it. For now
    /// that list is the People page.
    private func handleKey(_ event: NSEvent, in window: NSWindow, model: AppModel) -> Bool {
        guard let navigation, !model.palette.isOpen, navigation.query.isEmpty,
            !(window.firstResponder is NSText),
            event.modifierFlags.intersection([.command, .control, .option]).isEmpty
        else { return false }
        let focus = model.focus
        switch (navigation.current, event.keyCode) {
        case (.people, 125), (.people, 126), (.people, 123), (.people, 124):
            let step: (Int, Int) = [125: (0, 1), 126: (0, -1), 123: (-1, 0), 124: (1, 0)][event.keyCode]!
            focus.move(dx: step.0, dy: step.1)
            auditionRow(model)
            return true
        case (.people, 36):
            guard let id = focus.row, let speaker = model.speaker(for: id) else { return false }
            if speaker.name == nil && !speaker.isMe {
                model.palette.openNaming(at: id)
            } else {
                navigation.push(.person(id))
            }
            return true
        case (.people, 49):
            guard let id = focus.row else { return false }
            model.togglePlay(model.palette.sample(id))
            return true
        case (.people, 53):
            guard focus.row != nil else { return false }
            focus.row = nil
            model.clips.stop()
            return true
        case (.person(let id), 49):
            model.togglePlay(model.palette.sample(id))
            return true
        default:
            return false
        }
    }

    /// With Audition While Browsing on, the row the highlight rests on plays.
    private func auditionRow(_ model: AppModel) {
        audition?.cancel()
        guard UserDefaults.standard.bool(forKey: AppModel.auditionKey), let id = model.focus.row else { return }
        // The voice the highlight just left stops at once, whether or not the next one has anything to play.
        model.clips.stop()
        audition = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, model.focus.row == id, let line = model.palette.sample(id) else { return }
            model.play(line.segmentId, turnIndex: line.turnIndex, limit: Library.sampleSeconds)
        }
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }
}

enum Route: Hashable {
    /// Home with its Notes tab.
    case home
    /// Home with its People tab.
    case people
    /// The "My notes" space.
    case space
    /// A page of Settings, which takes over the sidebar.
    case settings(SettingsSection)
    case note(Int)
    case person(UUID)
    /// A space on the notes server, or one of its folders.
    case sharedSpace(String, folder: String?)
    /// Someone's note on the notes server.
    case sharedNote(String)
    /// Who is in a space.
    case spaceMembers(String)
    /// The search a result was opened from. Only ever under another page.
    case search

    /// Where a back link goes when there's nothing to go back to.
    var parent: Route {
        switch self {
        case .person: .people
        default: .home
        }
    }
}

@MainActor
@Observable
final class Navigation {
    /// One line of a transcript, for opening a note at what a search found.
    struct LineFocus: Hashable {
        let segmentId: UUID
        let turnIndex: Int
    }

    private(set) var path: [Route] = [.home]
    var query = ""
    /// The transcript line the note on screen was opened at.
    private(set) var focus: LineFocus?

    /// The search to go back to after opening one of its results.
    private var savedQuery = ""
    /// Pages Back has left, nearest last, for Forward to return to.
    var ahead: [Route] = []
    /// Goes up each time the search field should take the keyboard.
    private(set) var searchRequests = 0
    /// Find in the transcript of the note on screen, which Escape closes first.
    @ObservationIgnored weak var find: TranscriptFind?

    var current: Route { path.last ?? .home }
    var previous: Route { path.count > 1 ? path[path.count - 2] : current.parent }

    /// From the sidebar: starts over.
    func select(_ route: Route) {
        path = [route]
        query = ""
        focus = nil
        ahead = []
    }

    /// Opens a page. From search results, Back returns to the search.
    func push(_ route: Route, focus: LineFocus? = nil) {
        if !query.isEmpty {
            savedQuery = query
            if path.last != .search { path.append(.search) }
        }
        if path.last != route { path.append(route) }
        self.focus = focus
        query = ""
        ahead = []
    }

    /// Opens Settings on top of the page being shown, or changes its section.
    func openSettings(_ section: SettingsSection = .general) {
        if case .settings = current { path.removeLast() }
        path.append(.settings(section))
        query = ""
        ahead = []
    }

    /// Jumps to the search field, out of Settings first, which has none.
    func focusSearch() {
        if case .settings = current { back() }
        searchRequests += 1
    }

    func back() {
        focus = nil
        let left = current
        defer { if current != left || !query.isEmpty { ahead.append(left) } }
        if path.count > 1 {
            path.removeLast()
        } else {
            path = [current.parent]
        }
        if path.last == .search {
            path.removeLast()
            if path.isEmpty { path = [.home] }
            query = savedQuery
        }
    }
}

struct MainView: View {
    let model: AppModel
    let navigation: Navigation

    @State private var search = SearchModel()

    var body: some View {
        let library = model.library
        HStack(spacing: 0) {
            Sidebar(model: model, library: library)
                .frame(width: 240)
            detail(library)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.windowBackground)
        }
        .overlay {
            if model.palette.isOpen { PaletteOverlay(model: model, library: library, sidebarWidth: 240) }
        }
        .ignoresSafeArea()
        .importsDroppedRecordings(model, navigation: navigation)
        .environment(navigation)
        .environment(model)
        .environment(search)
        .onChange(of: navigation.query) { _, query in search.update(query, model: model) }
        // A search on screen follows what it searches: new and forgotten
        // lines, new notes, and notes shared or taken away.
        // The library's version goes up whenever it's rebuilt, which covers
        // lines corrected or relabelled without any count changing.
        .onChange(of: [model.libraryVersion, model.sharing.copiesVersion]) {
            if !navigation.query.isEmpty { search.update(navigation.query, model: model) }
        }
        #if DEBUG
            // HOBOLA_ROUTE=people, settings:<section>, note:<id>, person:<uuid>, shared-space:<id> or
            // shared-note:<id> opens that page, for screenshots.
            .onAppear {
                let route = ProcessInfo.processInfo.environment["HOBOLA_ROUTE"]?.split(separator: ":").map(String.init)
                switch route?.first {
                case "people": navigation.select(.people)
                case "space": navigation.select(.space)
                case "settings":
                    navigation.openSettings(route.flatMap { $0.count > 1 ? SettingsSection(rawValue: $0[1]) : nil } ?? .general)
                case "note": route.flatMap { Int($0.last ?? "") }.map { navigation.select(.note($0)) }
                case "person": route.flatMap { UUID(uuidString: $0.last ?? "") }.map { navigation.select(.person($0)) }
                case "shared-space":
                    if let route, route.count > 1 {
                        navigation.select(.sharedSpace(route[1], folder: route.count > 2 ? route[2] : nil))
                    }
                case "shared-note": route?.last.map { navigation.select(.sharedNote($0)) }
                case "members": route?.last.map { navigation.select(.spaceMembers($0)) }
                default: break
                }
                // HOBOLA_QUERY=<words> shows the search results for them.
                if let query = ProcessInfo.processInfo.environment["HOBOLA_QUERY"] {
                    Task {
                        while model.segments.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                        navigation.query = query
                    }
                }
            }
            .task {
                guard DebugRun.isTour else { return }
                // Waits for the saved data to load.
                while model.segments.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .seconds(2))
                let threads = model.library.threads
                let started = Date()
                let stamps = SyncStamp(model: model, publishedIds: [:], ownerMemberId: nil)
                for thread in threads { _ = stamps.stamp(thread) }
                DebugRun.log("sync stamps: \(Int(Date().timeIntervalSince(started) * 1000)) ms")
                let longest = threads.max { $0.lines.count < $1.lines.count }
                var stops: [(String, Route)] = [("home", .home), ("my notes", .space), ("people", .people)]
                if let first = threads.first { stops.append(("note \(first.lines.count) lines", .note(first.id))) }
                stops.append(("home again", .home))
                if let longest { stops.append(("note \(longest.lines.count) lines", .note(longest.id))) }
                if let person = model.activeSpeakers.first { stops.append(("person", .person(person.id))) }
                if let space = model.sharing.me?.spaces.first { stops.append(("space", .sharedSpace(space.id, folder: nil))) }
                stops.append(("home last", .home))
                for (name, route) in stops {
                    DebugRun.step = name
                    let started = Date()
                    navigation.select(route)
                    // The next turn of the run loop comes after the page has been drawn.
                    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                    try? await Task.sleep(for: .milliseconds(50))
                    DebugRun.log("\(name): \(Int(Date().timeIntervalSince(started) * 1000) - 50) ms")
                    try? await Task.sleep(for: .seconds(1))
                }
                DebugRun.step = "search"
                for query in ["d", "de", "dec", "deck"] {
                    let started = Date()
                    navigation.query = query
                    await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } }
                    try? await Task.sleep(for: .milliseconds(50))
                    DebugRun.log("search \(query): \(Int(Date().timeIntervalSince(started) * 1000) - 50) ms")
                }
                NSApp.terminate(nil)
            }
        #endif
        .environment(\.openURL, OpenURLAction { url in
            // [[T42]] links in notes.
            if url.scheme == "hobola", url.host == "note", let id = Int(url.lastPathComponent) {
                navigation.push(.note(id))
                return .handled
            }
            // Links between notes on the server.
            if url.scheme == "hobola", url.host == "shared-note" {
                navigation.push(.sharedNote(url.lastPathComponent))
                return .handled
            }
            return .systemAction
        })
    }

    @ViewBuilder
    private func detail(_ library: Library) -> some View {
        if !navigation.query.isEmpty {
            SearchView(model: model, search: search)
        } else {
            switch navigation.current {
            case .home, .people:
                HomeView(model: model, library: library)
            case .space:
                SpaceView(model: model, library: library)
            case .settings(let section):
                SettingsView(model: model, section: section)
            case .note(let id):
                if let thread = library.thread(id) {
                    NoteView(model: model, library: library, thread: thread)
                        .id(id)
                } else {
                    HomeView(model: model, library: library)
                }
            case .person(let id):
                if let speaker = model.speaker(for: id) {
                    PersonView(model: model, library: library, speaker: speaker)
                } else {
                    HomeView(model: model, library: library)
                }
            case .sharedSpace(let id, let folder):
                SharedSpaceView(model: model, spaceId: id, folderId: folder)
                    .id("\(id)/\(folder ?? "")")
            case .sharedNote(let id):
                SharedNoteView(model: model, noteId: id)
                    .id(id)
            case .spaceMembers(let id):
                MembersView(model: model, spaceId: id)
                    .id(id)
            case .search:
                HomeView(model: model, library: library)
            }
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    let model: AppModel
    let library: Library

    @Environment(Navigation.self) private var navigation
    @Environment(SearchModel.self) private var search
    @FocusState private var isSearching: Bool
    @State private var isAddingSpace = false
    @State private var newSpaceName = ""
    @FocusState private var isNamingSpace: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 52)
            if case .settings(let section) = navigation.current, navigation.query.isEmpty {
                settingsRows(section)
                Spacer(minLength: 12)
                status
            } else {
                notesRows
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 12)
        .frame(maxHeight: .infinity)
        .background(Theme.sidebarBackground)
        .overlay(alignment: .trailing) {
            Theme.separator.frame(width: 1)
        }
        .background {
            // ⌘K jumps to search, and ⌘, opens Settings.
            Group {
                Button("") {
                    if case .settings = navigation.current { navigation.back() }
                    // After the search field is back in the sidebar.
                    DispatchQueue.main.async { isSearching = true }
                }
                .keyboardShortcut("k", modifiers: .command)
                Button("") { navigation.openSettings() }
                    .keyboardShortcut(",", modifiers: .command)
            }
            .hidden()
        }
        // Search from the Go menu.
        .onChange(of: navigation.searchRequests) { DispatchQueue.main.async { isSearching = true } }
    }

    /// Settings in place of the notes sidebar: a way back, then its pages.
    private func settingsRows(_ current: SettingsSection) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            SidebarRow(title: "Back", selected: false, isQuiet: true) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            } action: {
                navigation.back()
            }
            Text("Settings")
                .font(Theme.captionBold)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 8)
                .padding(.top, 18)
                .padding(.bottom, 4)
            ForEach(SettingsSection.allCases, id: \.self) { section in
                SidebarRow(title: section.title, selected: section == current) {
                    icon(section.symbol, selected: section == current)
                } action: {
                    navigation.openSettings(section)
                }
            }
        }
    }

    @ViewBuilder
    private var notesRows: some View {
            searchField
            SidebarRow(title: "Home", selected: isSelected(.home)) {
                icon("house", selected: isSelected(.home))
            } action: {
                navigation.select(.home)
            }
            .padding(.top, 16)

            HStack {
                Text("Spaces")
                Spacer()
                if model.sharing.isSignedIn {
                    Button {
                        newSpaceName = ""
                        isAddingSpace = true
                        isNamingSpace = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .semibold))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("New Space")
                }
            }
            .font(Theme.captionBold)
            .foregroundStyle(.tertiary)
            .padding(.horizontal, 8)
            .padding(.top, 24)
            .padding(.bottom, 4)
            ScrollView {
            VStack(spacing: 2) {
                SidebarRow(title: "My notes", trailing: "\(library.threads.count)", selected: isSelected(.space)) {
                    icon("lock", selected: isSelected(.space))
                } action: {
                    navigation.select(.space)
                }
                if let spaces = model.sharing.me?.spaces {
                    ForEach(spaces) { space in
                        let selected =
                            isSelected(.sharedSpace(space.id, folder: nil)) || isSelected(.spaceMembers(space.id))
                        SidebarRow(title: space.name, selected: selected) {
                            icon("person.2", selected: selected)
                        } action: {
                            navigation.select(.sharedSpace(space.id, folder: nil))
                        }
                        folderRows(space, parentId: nil, depth: 1)
                    }
                    if isAddingSpace { newSpaceRow }
                } else if !model.sharing.isSignedIn {
                    SidebarRow(title: "Sign In…", selected: false) {
                        icon("person.crop.circle.badge.plus", selected: false)
                    } action: {
                        model.sharing.signIn()
                    }
                }
            }
            }
            .scrollIndicators(.never)

            Spacer(minLength: 12)
            status
            Theme.separator.frame(height: 1)
                .padding(.vertical, 8)
            account
    }

    private func isSelected(_ route: Route) -> Bool {
        guard navigation.query.isEmpty else { return false }
        switch (navigation.current, route) {
        case (.people, .home), (.person, .home): return true
        default: return navigation.current == route
        }
    }

    /// A space's folders, indented under it.
    private func folderRows(_ space: ServerSpace, parentId: String?, depth: Int) -> AnyView {
        AnyView(
            ForEach(space.children(of: parentId)) { folder in
                let route = Route.sharedSpace(space.id, folder: folder.id)
                SidebarRow(title: folder.name, selected: isSelected(route)) {
                    FolderSymbol(restricted: folder.restricted == true)
                        .foregroundStyle(isSelected(route) ? .primary : .secondary)
                } action: {
                    navigation.select(route)
                }
                .padding(.leading, CGFloat(depth) * 12)
                folderRows(space, parentId: folder.id, depth: depth + 1)
            })
    }

    /// Names a new space, which opens once it's made.
    private var newSpaceRow: some View {
        HStack(spacing: 8) {
            icon("person.2", selected: false).frame(width: 18)
            TextField("Space name", text: $newSpaceName)
                .textFieldStyle(.plain)
                .font(Theme.body)
                .focused($isNamingSpace)
                .onSubmit {
                    let name = newSpaceName.trimmingCharacters(in: .whitespaces)
                    isAddingSpace = false
                    guard !name.isEmpty else { return }
                    Task {
                        if let id = try? await model.sharing.createSpace(named: name) {
                            navigation.select(.sharedSpace(id, folder: nil))
                        }
                    }
                }
                .onExitCommand { isAddingSpace = false }
                .onChange(of: isNamingSpace) { _, focused in
                    if !focused && newSpaceName.isEmpty { isAddingSpace = false }
                }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(Theme.selection, in: RoundedRectangle(cornerRadius: 6))
    }

    private func icon(_ name: String, selected: Bool) -> some View {
        Image(systemName: name)
            .font(.system(size: 13))
            .foregroundStyle(selected ? .primary : .secondary)
    }

    private var searchField: some View {
        @Bindable var navigation = navigation
        return HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            TextField("Search", text: $navigation.query)
                .textFieldStyle(.plain)
                .font(Theme.body)
                .focused($isSearching)
                // The panel's field is the one being typed in while it is open.
                .disabled(model.palette.isOpen)
                .onExitCommand {
                    navigation.query = ""
                    isSearching = false
                }
                // The arrow keys move through the results, and Return opens one.
                .onKeyPress(.downArrow) {
                    search.move(1)
                    return .handled
                }
                .onKeyPress(.upArrow) {
                    search.move(-1)
                    return .handled
                }
                .onSubmit {
                    let rows = search.rows
                    guard rows.indices.contains(search.selection) else { return }
                    let row = rows[search.selection]
                    navigation.open(row.target, focus: row.focus)
                }
            if navigation.query.isEmpty {
                Text("⌘K")
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 7))
    }

    /// Whose notes these are. Clicking it opens Settings. When a newer
    /// release is out, a blue button beside the gear installs it.
    private var account: some View {
        HStack(spacing: 0) {
            Button {
                navigation.openSettings()
            } label: {
                HStack(spacing: 8) {
                    Text(String(model.owner?.initial ?? "M"))
                        .font(Theme.captionBold)
                        .frame(width: 22, height: 22)
                        .background(Theme.windowBackground, in: RoundedRectangle(cornerRadius: 6))
                    Text(model.owner?.name ?? "Me")
                        .font(Theme.headline)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 8)
                .frame(height: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings")
            if AppUpdater.shared.isUpdateAvailable {
                Button {
                    AppUpdater.shared.checkForUpdates()
                } label: {
                    Image(systemName: "square.and.arrow.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .offset(y: -1)
                        .frame(width: 22, height: 22)
                        .background(Theme.live, in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help("Update Ebola")
                .padding(.leading, 6)
            }
        }
    }

    private var status: AnyView {
        // Why it's paused goes where today's total is, as the menu bar's second
        // line. So does the way to stop recording a call, and a status too
        // long to share the row has it to itself.
        let paused = model.status == .paused ? model.pausedStatus : nil
        let (text, isLive): (String, Bool) =
            switch model.status {
            case .listening, .hearingSpeech: ("Listening", true)
            case .onCall(let title): ("Recording \(title) call", true)
            case .paused: (paused?.title ?? "Paused", false)
            case .loadingModels: ("Loading models", false)
            case .needsMicrophoneAccess: ("No microphone access", false)
            case .failed: ("Couldn't start", false)
            }
        // What was just changed by hand, with its undo, once the panel has closed.
        if let line = model.undoLine, !model.palette.isOpen {
            return AnyView(
                Button {
                    model.undo()
                } label: {
                    HStack(spacing: 8) {
                        // The sidebar is narrow, so a long line takes two rows and the key stands for Undo.
                        Text(line.text)
                            .font(Theme.subheadline)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Text("⌘Z").font(Theme.caption).foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 8)
                    .frame(minHeight: 28)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Undo"))
        }
        return AnyView(statusRow(text, isLive, paused))
    }

    private func statusRow(_ text: String, _ isLive: Bool, _ paused: (title: String, detail: String?)?) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(isLive ? AnyShapeStyle(Theme.live) : AnyShapeStyle(.tertiary))
                .frame(width: 8, height: 8)
                .frame(width: 18)
            Text(text)
                .font(Theme.body)
                .lineLimit(1)
            Spacer()
            if model.canStopRecordingCall {
                CallStopMenu(model: model)
            } else if let detail = paused?.detail {
                Text(detail)
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            } else if library.todaySeconds > 0, paused.map({ $0.title == "Paused" }) ?? true {
                Text("\(Format.duration(library.todaySeconds)) today")
                    .font(Theme.caption)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
    }
}

private struct SidebarRow<Leading: View>: View {
    let title: String
    var trailing: String?
    let selected: Bool
    /// Grey text, for a row that leaves rather than opens something.
    var isQuiet = false
    @ViewBuilder let leading: () -> Leading
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                ZStack { leading() }
                    .frame(width: 18)
                Text(title)
                    .font(Theme.body)
                    .foregroundStyle(isQuiet ? .secondary : .primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let trailing {
                    Text(trailing)
                        .font(Theme.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(selected ? Theme.selection : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Page layout

/// A scrolling page in the main column: a 52 pt title bar row that holds the
/// back link on detail pages, then the content.
struct Page<Content: View>: View {
    var showsBack = false
    var backTitle = ""
    /// A centred reading column, for Home, spaces and notes.
    var centered = false
    var width: CGFloat = 720
    @ViewBuilder let content: () -> Content

    @Environment(Navigation.self) private var navigation

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    if showsBack {
                        BackLink(title: backTitle) { navigation.back() }
                    }
                }
                .frame(height: 52)
                content()
                    .frame(maxWidth: centered ? width : .infinity, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
            }
            .padding(.horizontal, 48)
            .padding(.bottom, 48)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OverlayScrollers())
        }
    }
}

/// Keeps the enclosing scroll view's scroll bar overlaid, so it only shows
/// while scrolling and never takes width from the page, even when the system
/// shows scroll bars always, as it does with a mouse plugged in.
struct OverlayScrollers: NSViewRepresentable {
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}

    final class Probe: NSView {
        private var observation: NSKeyValueObservation?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observation = nil
            guard window != nil, let scrollView = enclosingScrollView else { return }
            scrollView.scrollerStyle = .overlay
            // The scroll view goes back to the system's style when that changes.
            observation = scrollView.observe(\.scrollerStyle) { scrollView, _ in
                if scrollView.scrollerStyle != .overlay { scrollView.scrollerStyle = .overlay }
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

struct BackLink: View {
    let title: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 13, weight: .medium))
                Text(title)
                    .font(Theme.body)
                    .lineLimit(1)
            }
            .foregroundStyle(.secondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension Navigation {
    /// The back link's label: where it goes.
    func backTitle(_ library: Library, _ model: AppModel) -> String {
        switch previous {
        case .home, .people: "Home"
        case .space: "My notes"
        case .settings: "Settings"
        case .note(let id): library.thread(id)?.title ?? "All notes"
        case .person(let id): model.speaker(for: id)?.displayName ?? "People"
        case .sharedSpace(let id, let folder):
            model.sharing.space(id).map { space in folder.flatMap { f in space.folders.first { $0.id == f }?.name } ?? space.name }
                ?? "Space"
        case .sharedNote: "Note"
        case .spaceMembers: "Members"
        case .search: "Search"
        }
    }
}

/// Lays children out in rows, wrapping when a row is full.
struct FlowLayout: Layout {
    var spacing: CGFloat = 24
    var lineSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(subviews, width: proposal.width ?? .infinity)
        let height = rows.reduce(0) { $0 + $1.height } + CGFloat(max(rows.count - 1, 0)) * lineSpacing
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(
                    at: CGPoint(x: x, y: y + (row.height - size.height) / 2), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + lineSpacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let added = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if added > width && !row.indices.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
