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
            AdvancedSettings(model: model)
                .tabItem { Label("Advanced", systemImage: "text.alignleft") }
        }
        .frame(width: 640)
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
            Section("Stop listening when") {
                Toggle("Another app is using the mic", isOn: .constant(false))
                    .unavailable()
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
                LabeledContent("Unknown lines") {
                    HStack(spacing: 8) {
                        if model.isRecheckingUnknown {
                            ProgressView().controlSize(.small)
                        } else if let summary = model.recheckSummary {
                            Text(summary).foregroundStyle(.secondary)
                        }
                        Button("Re-check") { model.recheckUnknownLines() }
                            .disabled(model.isRecheckingUnknown || model.backfillRemaining > 0)
                    }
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
