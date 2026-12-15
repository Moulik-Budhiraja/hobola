import SwiftUI

/// The pages of Settings, listed in the sidebar while Settings is open.
enum SettingsSection: String, CaseIterable {
    case general, speakers, words, account, agents, advanced

    var title: String { rawValue.capitalized }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .speakers: "mic"
        case .words: "character.book.closed"
        case .account: "person.crop.circle"
        case .agents: "terminal"
        case .advanced: "text.alignleft"
        }
    }
}

/// One page of Settings in the main window. Rows Hobola can't act on yet are
/// shown but disabled.
struct SettingsView: View {
    let model: AppModel
    let section: SettingsSection

    var body: some View {
        Page(centered: true) {
            Text(section.title)
                .font(Theme.pageTitle)
                .tracking(-0.68)
                .padding(.top, 48)
            Group {
                switch section {
                case .general: GeneralSettings(model: model)
                case .speakers: SpeakerSettings(model: model)
                case .words: VocabularySettings()
                case .account: AccountSettings(model: model)
                case .agents: AgentSettings(model: model)
                case .advanced: AdvancedSettings(model: model)
                }
            }
            .padding(.top, 20)
        }
    }
}

// MARK: - Rows

/// A group of rows with hairlines between them, under an optional small label.
struct SettingsGroup<Content: View>: View {
    var title: String?
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(Theme.captionBold)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 28)
                    .padding(.bottom, 6)
            }
            // Every row draws a hairline above itself. The first row's is hidden.
            VStack(alignment: .leading, spacing: 0) { content() }
                .mask(Rectangle().padding(.top, 1))
        }
    }
}

/// A 40 pt row: what the setting is, then its control.
struct SettingsRow<Control: View>: View {
    let title: String
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(Theme.body)
                .lineLimit(1)
            Spacer(minLength: 12)
            control()
        }
        .frame(height: 40)
        .overlay(alignment: .top) { Theme.separator.frame(height: 1) }
    }
}

/// A row that is only a switch.
struct SettingsToggle: View {
    let title: String
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) {
            Text(title).font(Theme.body).lineLimit(1)
        }
        .toggleStyle(.hobola)
        .frame(height: 40)
        .overlay(alignment: .top) { Theme.separator.frame(height: 1) }
    }
}

/// Quiet text beside a control, such as progress or an error.
struct SettingsNote: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.body)
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }
}

private extension View {
    /// Greys out a row Hobola can't act on yet.
    func unavailable() -> some View {
        disabled(true).opacity(0.4)
    }
}

// MARK: - Pages

/// Recording calls, and the permissions it needs for the other side and for
/// calls in a browser.
private struct CallSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        SettingsGroup(title: "Calls") {
            SettingsToggle(title: "Record calls", isOn: $model.recordCalls)
            if model.recordCalls {
                SettingsRow(title: "Other side of calls") {
                    SettingsNote(text: accessText)
                    if model.systemAudioAccess != .authorized {
                        PillButton("Open Settings") { SystemAudioPermission.openSettings() }
                    }
                }
                SettingsRow(title: "Calls in a browser") {
                    // A browser plays every tab through one process, so a call
                    // in one tab records whatever the others play meanwhile.
                    SettingsNote(text: model.canSeeBrowserTabs ? "Records all the browser's audio" : "Needs Accessibility access")
                    if !model.canSeeBrowserTabs {
                        PillButton("Open Settings") { BrowserTabs.openSettings() }
                    }
                }
                NeverRecordApps(model: model)
            }
        }
        .onAppear { model.refreshSystemAudioAccess() }
    }

    private var accessText: String {
        switch model.systemAudioAccess {
        case .authorized: "Recording"
        case .denied: "Needs System Audio Recording access"
        case .unknown: "Asks for access on the first call"
        }
    }
}

private struct GeneralSettings: View {
    let model: AppModel

    @AppStorage(AppModel.showLiveTranscriptKey) private var showsLiveTranscript = true
    @AppStorage(AppModel.pauseWhenLockedKey) private var pausesWhenLocked = true
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsGroup {
                SettingsRow(title: "Your name") {
                    TextField("Me", text: $name)
                        .textFieldStyle(.plain)
                        .font(Theme.body)
                        .padding(.horizontal, 10)
                        .frame(width: 180, height: 26)
                        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 6))
                        .onSubmit(saveName)
                        .disabled(model.owner == nil)
                }
                SettingsRow(title: "Microphone") {
                    MicrophoneMenu(model: model) { isOpen in
                        PillLabel(title: microphoneName, isOpen: isOpen)
                    }
                }
                SettingsToggle(
                    title: "Launch at login",
                    isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                SettingsToggle(title: "Live transcript in menu bar", isOn: $showsLiveTranscript)
            }
            CallSettings(model: model)
            SettingsGroup(title: "Stop listening when") {
                SettingsToggle(title: "The screen is locked", isOn: $pausesWhenLocked)
                SettingsToggle(title: "Another app is using the mic", isOn: .constant(false))
                    .unavailable()
                BatterySetting(model: model)
            }
            SettingsGroup(title: "Notes") {
                SettingsRow(title: "Summarize with") {
                    PillLabel(title: "Codex", isOpen: false)
                }
                .unavailable()
                SettingsRow(title: "Keep audio") {
                    PillLabel(title: "Forever", isOpen: false)
                }
                .unavailable()
            }
        }
        .onAppear { name = model.owner?.name ?? "" }
        // The owner is known a moment after launch.
        .onChange(of: model.owner?.id) { name = model.owner?.name ?? "" }
        .onDisappear(perform: saveName)
    }

    /// The chosen microphone, or the default when none is chosen.
    private var microphoneName: String {
        guard let uid = model.inputDeviceUID else { return "System Default" }
        return model.inputDevices.first { $0.uid == uid }?.name ?? "Not Connected"
    }

    private func saveName() {
        guard let owner = model.owner, name != (owner.name ?? "") else { return }
        model.rename(owner.id, to: name)
    }
}

private struct SpeakerSettings: View {
    let model: AppModel

    var body: some View {
        SettingsGroup {
            SettingsRow(title: "Recheck who was talking") {
                if let progress = model.speakerRecheckProgress {
                    ProgressView().controlSize(.small)
                    SettingsNote(text: "\(progress.done) of \(progress.total) conversations")
                        .monospacedDigit()
                } else if let summary = model.speakerRecheckSummary {
                    SettingsNote(text: summary)
                }
                PillButton("Recheck") { model.recheckSpeakers() }
                    .disabled(
                        !model.canRecheckSpeakers || model.speakerRecheckProgress != nil
                            || model.backfillRemaining > 0)
            }
            if model.backfillRemaining > 0 {
                SettingsRow(title: "Older lines to label") {
                    SettingsNote(text: "\(model.backfillRemaining)")
                }
            }
        }
    }
}

/// The notes server account notes are published with.
private struct AccountSettings: View {
    let model: AppModel
    private var sharing: Sharing { model.sharing }
    private let profile = ServerProfile.current
    @State private var address = NotesServer.baseURL.absoluteString
    @State private var problem: String?
    @State private var check: Task<Void, Never>?
    @AppStorage(Sharing.suggestsFoldersKey) private var suggestsFolders = true

    private var changed: Bool { ServerProfile.origin(address) != profile.server }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsGroup {
                SettingsRow(title: "Notes server") {
                    TextField("https://notes.example.org", text: $address)
                        .textFieldStyle(.plain)
                        .font(Theme.body)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: 258, minHeight: 26)
                        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 6))
                        .disabled(profile.isOverridden || sharing.isSigningIn || check != nil)
                        .onChange(of: address) { problem = nil }
                        .onSubmit { if changed { switchServer() } }
                    if check != nil {
                        ProgressView().controlSize(.small)
                        PillButton("Cancel") { cancelCheck() }
                    } else if sharing.isSigningIn {
                        SettingsNote(text: "Waiting for browser…")
                        PillButton("Cancel") { sharing.cancelSignIn() }
                    } else if changed {
                        PillButton("Switch & Reopen") { switchServer() }
                    } else if sharing.isSignedIn {
                        PillButton("Open website") { NSWorkspace.shared.open(NotesServer.url("/")) }
                    } else {
                        PillButton("Sign in with Google") { sharing.signIn() }
                    }
                }
                if !profile.isOverridden {
                    HStack {
                        Text(problem ?? "Each server has its own library. Switch back to see your previous notes.")
                            .font(Theme.body)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if !sharing.isSigningIn && check == nil {
                            if changed {
                                PillButton("Cancel") { address = profile.server.absoluteString }
                            } else if profile.server != profile.original {
                                PillButton("Use default") { address = profile.original.absoluteString }
                            }
                        }
                    }
                    .padding(.vertical, 7)
                    .frame(minHeight: 40)
                    .overlay(alignment: .top) { Theme.separator.frame(height: 1) }
                }
                if sharing.isSignedIn {
                    SettingsRow(title: sharing.me?.user.email ?? "Signed in") {
                        PillButton("Sign out") { sharing.signOut() }
                    }
                    SettingsToggle(title: "Suggest folders for new notes", isOn: $suggestsFolders)
                }
                if let error = sharing.lastError {
                    SettingsRow(title: "Problem") { SettingsNote(text: error) }
                }
            }
            if sharing.me != nil, let isHome = sharing.inbox.isHome {
                SettingsGroup(title: "iPhone") {
                    SettingsRow(title: "Recordings") {
                        if isHome {
                            SettingsNote(text: "Transcribed on this Mac")
                        } else {
                            SettingsNote(
                                text: sharing.inbox.homeMac.map { "Transcribed on \($0.name)" } ?? "No home Mac")
                            PillButton("Use this Mac") {
                                Task { if let server = sharing.server { await sharing.inbox.makeHome(server) } }
                            }
                        }
                    }
                    if isHome, !sharing.inbox.waiting.isEmpty {
                        SettingsRow(title: "Waiting") {
                            if sharing.inbox.current != nil { ProgressView().controlSize(.small) }
                            SettingsNote(text: "\(sharing.inbox.waiting.count)")
                        }
                    }
                    if let error = sharing.inbox.lastError {
                        SettingsRow(title: "Problem") { SettingsNote(text: error) }
                    }
                }
            }
        }
        .task { await sharing.sync() }
        .onDisappear { cancelCheck() }
    }

    private func cancelCheck() {
        check?.cancel()
        check = nil
    }

    private func switchServer() {
        guard check == nil, !profile.isOverridden, !sharing.isSigningIn else { return }
        guard let url = ServerProfile.origin(address) else {
            problem = "Enter an HTTPS server address without a path, or use HTTP on localhost."
            return
        }
        guard url != profile.server else { return }
        problem = nil
        check = Task {
            let available = await profile.canOpen(url)
            guard !Task.isCancelled else { return }
            check = nil
            guard available else {
                problem = "Couldn’t reach a Hobola server at that address. Check the address and try again."
                return
            }
            guard !model.isRecordingCall, !model.imports.isImporting, sharing.inbox.current == nil else {
                problem = "Wait for the current recording to finish before switching servers."
                return
            }
            do {
                try profile.reopen(on: url)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

/// Names and terms the transcriber gets wrong. Notes add to it as they're
/// written, and words can be added and removed here.
private struct VocabularySettings: View {
    @State private var terms: [VocabularyTerm] = []
    @State private var word = ""
    @State private var heard = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsGroup {
                HStack(spacing: 12) {
                    TextField("Word", text: $word)
                        .frame(width: 180)
                    TextField("Heard as", text: $heard)
                    PillButton("Add", action: add)
                        .disabled(word.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .textFieldStyle(.plain)
                .font(Theme.body)
                .onSubmit(add)
                .frame(height: 40)
                .overlay(alignment: .top) { Theme.separator.frame(height: 1) }
            }
            SettingsGroup(title: terms.isEmpty ? nil : "Learned") {
                ForEach(terms) { term in
                    SettingsRow(title: term.term) {
                        SettingsNote(text: term.heard.joined(separator: ", "))
                        IconButton(symbol: "minus.circle", help: "Remove") {
                            terms = Vocabulary.remove(term.id)
                        }
                    }
                }
            }
        }
        .onAppear { terms = Vocabulary.load() }
    }

    private func add() {
        let spellings = heard.split(separator: ",").map { String($0) }
        terms = Vocabulary.add([VocabularyTerm(term: word, heard: spellings)])
        word = ""
        heard = ""
    }
}

/// The `hobola` command and skill for coding agents on this Mac, the
/// connector address for apps like Claude, and what agents changed lately.
private struct AgentSettings: View {
    let model: AppModel
    @State private var isInstalled = AgentAccess.isInstalled
    @State private var error: String?
    @State private var copied = false

    private static let connectorURL = NotesServer.url("/mcp").absoluteString

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsGroup {
                SettingsToggle(
                    title: "Let Claude Code and Codex use Hobola",
                    isOn: Binding(
                        get: { isInstalled },
                        set: { change($0 ? AgentAccess.install : AgentAccess.uninstall) }))
                if let error {
                    SettingsRow(title: "Problem") { SettingsNote(text: error) }
                }
                SettingsRow(title: "Connector") {
                    SettingsNote(text: Self.connectorURL)
                        .textSelection(.enabled)
                    PillButton(copied ? "Copied" : "Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(Self.connectorURL, forType: .string)
                        copied = true
                    }
                }
            }
            let recent = model.agentActivity.entries.prefix(8)
            if !recent.isEmpty {
                SettingsGroup(title: "Recent changes") {
                    ForEach(Array(recent)) { entry in
                        SettingsRow(title: entry.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? entry.tool) {
                            SettingsNote(text: "\(entry.app), \(entry.at.formatted(.relative(presentation: .named)))")
                        }
                        .help(entry.text)
                    }
                }
            }
        }
        .onAppear { isInstalled = AgentAccess.isInstalled }
    }

    private func change(_ action: () throws -> Void) {
        do {
            try action()
            error = nil
        } catch {
            self.error = "\(error)"
        }
        isInstalled = AgentAccess.isInstalled
    }
}

private struct AdvancedSettings: View {
    let model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsGroup {
                SettingsRow(title: "Recordings") {
                    RecordingsSize()
                    PillButton("Show in Finder") { model.openRecordingsFolder() }
                }
                SettingsRow(title: "Sort and write notes") {
                    PillButton("Check now") { model.checkForNotesNow() }
                }
                SettingsRow(title: "Import recording") {
                    if model.imports.isImporting { ProgressView().controlSize(.small) }
                    if let summary = model.imports.summary {
                        SettingsNote(text: summary)
                            .monospacedDigit()
                    }
                    PillButton("Choose…") { model.imports.choose(for: model) }
                }
            }
            SettingsGroup(title: "Ebola") {
                SettingsRow(title: "Version \(AppUpdater.version)") {
                    PillButton(AppUpdater.shared.isUpdateAvailable ? "Update now" : "Check for updates") {
                        AppUpdater.shared.checkForUpdates()
                    }
                    .disabled(!AppUpdater.shared.canCheckForUpdates)
                }
                SettingsRow(title: "Quit Ebola") {
                    PillButton("Quit") { NSApplication.shared.terminate(nil) }
                }
            }
        }
    }
}
