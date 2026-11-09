import SwiftUI

/// The Settings window. Rows Hobola can't act on yet are shown but disabled.
struct SettingsView: View {
    let model: AppModel

    var body: some View {
        TabView {
            GeneralSettings(model: model)
                .tabItem { Label("General", systemImage: "gearshape") }
            SpeakerSettings(model: model)
                .tabItem { Label("Speakers", systemImage: "mic") }
            AccountSettings(sharing: model.sharing)
                .tabItem { Label("Account", systemImage: "person.crop.circle") }
            AgentSettings()
                .tabItem { Label("Agents", systemImage: "terminal") }
            AdvancedSettings(model: model)
                .tabItem { Label("Advanced", systemImage: "text.alignleft") }
        }
        .frame(width: 640)
    }
}

/// The notes server account notes are published with.
private struct AccountSettings: View {
    let sharing: Sharing

    var body: some View {
        Form {
            Section {
                if let me = sharing.me {
                    LabeledContent("Signed in as") {
                        Text(me.user.email)
                    }
                    LabeledContent("Spaces") {
                        Text(me.spaces.isEmpty ? "None" : me.spaces.map(\.name).joined(separator: ", "))
                    }
                    HStack {
                        Button("Open notes.proletic.co") { NSWorkspace.shared.open(NotesServer.url("/")) }
                        Spacer()
                        Button("Sign Out") { sharing.signOut() }
                    }
                } else if sharing.isSignedIn {
                    LabeledContent("Signed in") {
                        ProgressView().controlSize(.small)
                    }
                } else {
                    LabeledContent("Notes server") {
                        Button(sharing.isSigningIn ? "Waiting for the Browser…" : "Sign In with Google…") {
                            sharing.signIn()
                        }
                    }
                }
                if let error = sharing.lastError {
                    Text(error)
                        .foregroundStyle(.secondary)
                }
            }
            if sharing.me != nil, let isHome = sharing.inbox.isHome {
                Section {
                    LabeledContent("iPhone recordings") {
                        if isHome {
                            Text("Transcribed on this Mac")
                        } else {
                            HStack(spacing: 8) {
                                Text(sharing.inbox.homeMac.map { "Transcribed on \($0.name)" } ?? "No home Mac")
                                    .foregroundStyle(.secondary)
                                Button("Use This Mac") {
                                    Task { if let server = sharing.server { await sharing.inbox.makeHome(server) } }
                                }
                            }
                        }
                    }
                    if isHome, !sharing.inbox.waiting.isEmpty {
                        LabeledContent("Waiting") {
                            HStack(spacing: 8) {
                                if sharing.inbox.current != nil { ProgressView().controlSize(.small) }
                                Text("\(sharing.inbox.waiting.count)")
                            }
                        }
                    }
                    if let error = sharing.inbox.lastError {
                        Text(error).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .task { await sharing.sync() }
    }
}

/// Recording calls, and the system audio permission it needs for the other side.
private struct CallSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        Section {
            Toggle("Record calls", isOn: $model.recordCalls)
            if model.recordCalls {
                LabeledContent("Other side of calls") {
                    HStack(spacing: 8) {
                        Text(accessText)
                            .foregroundStyle(.secondary)
                        if model.systemAudioAccess != .authorized {
                            Button("Open Settings") { SystemAudioPermission.openSettings() }
                        }
                    }
                }
                LabeledContent("Calls in a browser") {
                    HStack(spacing: 8) {
                        Text(model.canSeeBrowserTabs ? "Recording" : "Needs Accessibility access")
                            .foregroundStyle(.secondary)
                        if !model.canSeeBrowserTabs {
                            Button("Open Settings") { BrowserTabs.openSettings() }
                        }
                    }
                }
            }
        } header: {
            Text("Calls")
        } footer: {
            Text(
                "When you're on a FaceTime, Zoom, Meet, Teams, Slack or other call, Hobola records it as its own note: your mic as you, and the call's audio as everyone else. Accessibility access lets Hobola see which browser tab is using the mic, so dictation or voice search isn't mistaken for a call."
            )
            .font(Theme.caption)
            .foregroundStyle(.secondary)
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
        Form {
            Section {
                TextField("Your name", text: $name, prompt: Text("Me"))
                    .onSubmit(saveName)
                    .disabled(model.owner == nil)
                MicrophonePicker(model: model)
                Toggle(
                    "Launch at login",
                    isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) }))
                Toggle("Show live transcript in menu bar", isOn: $showsLiveTranscript)
                LabeledContent("Open Hobola") {
                    Text("⌃⌥H")
                        .padding(.vertical, 2)
                        .padding(.horizontal, 8)
                        .background(Theme.fill, in: RoundedRectangle(cornerRadius: 5))
                }
                .unavailable()
            }
            CallSettings(model: model)
            Section("Stop listening when") {
                Toggle("The screen is locked", isOn: $pausesWhenLocked)
                Picker("Battery is below", selection: .constant(20)) {
                    Text("20%").tag(20)
                }
                .unavailable()
            }
            Section("Notes") {
                Picker("Split and summarize with", selection: .constant("codex")) {
                    Text("Codex").tag("codex")
                }
                .unavailable()
                Picker("Keep audio", selection: .constant("forever")) {
                    Text("Forever").tag("forever")
                }
                .unavailable()
            }
            Section {
                LabeledContent("Version") {
                    HStack {
                        Text(AppUpdater.version)
                        Button(AppUpdater.shared.isUpdateAvailable ? "Update Now…" : "Check for Updates…") {
                            AppUpdater.shared.checkForUpdates()
                        }
                        .disabled(!AppUpdater.shared.canCheckForUpdates)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { name = model.owner?.name ?? "" }
        .onDisappear(perform: saveName)
    }

    private func saveName() {
        guard let owner = model.owner, name != (owner.name ?? "") else { return }
        model.rename(owner.id, to: name)
    }
}

private struct SpeakerSettings: View {
    let model: AppModel

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        if let progress = model.speakerRecheckProgress {
                            ProgressView().controlSize(.small)
                            Text("\(progress.done) of \(progress.total) conversations")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else if let summary = model.speakerRecheckSummary {
                            Text(summary).foregroundStyle(.secondary)
                        }
                        Button("Recheck") { model.recheckSpeakers() }
                            .disabled(
                                !model.canRecheckSpeakers || model.speakerRecheckProgress != nil
                                    || model.backfillRemaining > 0)
                    }
                } label: {
                    Text("Who was talking")
                    Text("Listens to every recording again, learns everyone's voice from all of it, then decides who said each line. Lines you assigned yourself stay as they are.")
                }
                if model.backfillRemaining > 0 {
                    LabeledContent("Older lines to label") {
                        Text("\(model.backfillRemaining)")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The `hobola` command and skill that let coding agents read notes.
private struct AgentSettings: View {
    @State private var isInstalled = AgentAccess.isInstalled
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                LabeledContent {
                    if isInstalled {
                        HStack {
                            Text("Installed").foregroundStyle(.secondary)
                            Button("Remove") { change(AgentAccess.uninstall) }
                        }
                    } else {
                        Button("Install") { change(AgentAccess.install) }
                    }
                } label: {
                    Text("Claude Code and Codex")
                    Text("Lets your agents search your notes and transcripts with the hobola command. They can read them but can't change anything.")
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                }
            } footer: {
                Text("Adds ~/.local/bin/hobola and a hobola skill in ~/.agents/skills and ~/.claude/skills.")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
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
        Form {
            Section {
                LabeledContent("Recordings") {
                    Button("Show in Finder") { model.openRecordingsFolder() }
                }
                LabeledContent("Sort and write notes") {
                    Button("Check now") { model.checkForNotesNow() }
                }
            }
            Section {
                LabeledContent("Hobola") {
                    Button("Quit") { NSApplication.shared.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .fixedSize(horizontal: false, vertical: true)
    }
}

private extension View {
    /// Greys out a row Hobola can't act on yet.
    func unavailable() -> some View {
        disabled(true).foregroundStyle(.tertiary)
    }
}
