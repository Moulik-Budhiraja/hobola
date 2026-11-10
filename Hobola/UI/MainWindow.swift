import AppKit
import SwiftUI

/// Opens the main window. Hobola lives in the menu bar, so it only shows in
/// the Dock and app switcher while this window is open.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    static let shared = MainWindowController()

    private var window: NSWindow?
    private var navigation: Navigation?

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
        window.title = "Hobola"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.titlebarSeparatorStyle = .none
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 980, height: 560)
        window.delegate = self

        let navigation = Navigation()
        self.navigation = navigation
        let hosting = NSHostingView(rootView: MainView(model: model, navigation: navigation))
        hosting.sizingOptions = []
        window.contentView = hosting
        window.setFrameAutosaveName("Main")
        if !window.setFrameUsingName("Main") { window.center() }
        return window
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
    private(set) var path: [Route] = [.home]
    var query = ""

    var current: Route { path.last ?? .home }
    var previous: Route { path.count > 1 ? path[path.count - 2] : current.parent }

    /// From the sidebar: starts over.
    func select(_ route: Route) {
        path = [route]
        query = ""
    }

    func push(_ route: Route) {
        if path.last != route { path.append(route) }
        query = ""
    }

    /// Opens Settings on top of the page being shown, or changes its section.
    func openSettings(_ section: SettingsSection = .general) {
        if case .settings = current { path.removeLast() }
        path.append(.settings(section))
        query = ""
    }

    func back() {
        if path.count > 1 {
            path.removeLast()
        } else {
            path = [current.parent]
        }
    }
}

struct MainView: View {
    let model: AppModel
    let navigation: Navigation

    var body: some View {
        let library = model.library
        HStack(spacing: 0) {
            Sidebar(model: model, library: library)
                .frame(width: 240)
            detail(library)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.windowBackground)
        }
        .ignoresSafeArea()
        .environment(navigation)
        .environment(model)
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
            Page(centered: true) {
                NoteList(threads: search(library, navigation.query))
                    .padding(.top, 48)
            }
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
            }
        }
    }

    private func search(_ library: Library, _ query: String) -> [Library.Thread] {
        let words = query.lowercased().split(separator: " ")
        return library.threads.filter { thread in
            var text = thread.title
            for part in thread.parts {
                text += " \(part.topic.title) \(part.topic.description) \(part.note?.title ?? "") \(part.note?.body ?? "")"
            }
            text += thread.talk.map { $0.speaker?.displayName ?? "" }.joined(separator: " ")
            text = text.lowercased()
            return words.allSatisfy { text.contains($0) }
        }
    }
}

// MARK: - Sidebar

private struct Sidebar: View {
    let model: AppModel
    let library: Library

    @Environment(Navigation.self) private var navigation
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
                .onExitCommand {
                    navigation.query = ""
                    isSearching = false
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
                .help("Update Hobola")
                .padding(.leading, 6)
            }
        }
    }

    private var status: some View {
        let (text, isLive): (String, Bool) =
            switch model.status {
            case .listening, .hearingSpeech: ("Listening", true)
            case .paused: ("Paused", false)
            case .loadingModels: ("Loading models", false)
            case .needsMicrophoneAccess: ("No microphone access", false)
            case .failed: ("Couldn't start", false)
            }
        return HStack(spacing: 8) {
            Circle()
                .fill(isLive ? AnyShapeStyle(Theme.live) : AnyShapeStyle(.tertiary))
                .frame(width: 8, height: 8)
                .frame(width: 18)
            Text(text)
                .font(Theme.body)
            Spacer()
            if library.todaySeconds > 0 {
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
