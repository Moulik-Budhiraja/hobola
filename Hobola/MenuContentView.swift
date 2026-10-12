import SwiftUI

struct MenuContentView: View {
    let model: AppModel

    enum Tab: Hashable {
        case transcript
        case speakers
    }

    @State private var tab: Tab = .transcript

    var body: some View {
        VStack(spacing: 0) {
            header
            Picker("", selection: $tab) {
                Text("Transcript").tag(Tab.transcript)
                Text("Speakers").tag(Tab.speakers)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
            Divider()
            switch tab {
            case .transcript:
                TranscriptView(model: model)
            case .speakers:
                SpeakersView(model: model)
            }
            Divider()
            footer
        }
        .frame(width: 420, height: 560)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            Text(statusText)
                .font(.system(size: 13, weight: .medium))
            Spacer()
            switch model.status {
            case .needsMicrophoneAccess:
                Button("Open Settings") { model.openMicrophoneSettings() }
            case .loadingModels:
                EmptyView()
            default:
                Button(model.isUserPaused ? "Resume" : "Pause") { model.togglePause() }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack {
            Toggle(
                "Launch at login",
                isOn: Binding(get: { model.launchAtLogin }, set: { model.setLaunchAtLogin($0) })
            )
            .toggleStyle(.checkbox)
            if model.backfillRemaining > 0 {
                Text("Labeling \(model.backfillRemaining) older…")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Recordings") { model.openRecordingsFolder() }
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var statusText: String {
        switch model.status {
        case .loadingModels(let progress):
            if let progress, progress < 1 {
                "Downloading models… \(Int(progress * 100))%"
            } else {
                "Loading models…"
            }
        case .needsMicrophoneAccess: "Microphone access needed"
        case .listening: "Listening"
        case .hearingSpeech: "Hearing speech"
        case .paused:
            if model.isUserPaused {
                "Paused"
            } else if model.pauseReasons.contains(.screenLocked) {
                "Paused while screen is locked"
            } else {
                "Paused while asleep"
            }
        case .failed(let message): message
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .hearingSpeech: .green
        case .listening: .blue
        case .loadingModels: .orange
        case .paused: .secondary
        case .needsMicrophoneAccess, .failed: .red
        }
    }
}

// MARK: - Transcript

struct TranscriptView: View {
    let model: AppModel

    private var lines: [TranscriptLine] {
        model.segments.flatMap { segment -> [TranscriptLine] in
            guard let turns = segment.turns, !turns.isEmpty else {
                return [
                    TranscriptLine(
                        segmentId: segment.id, turnIndex: 0, time: segment.start, speaker: nil, text: segment.text)
                ]
            }
            return turns.enumerated().map { index, turn in
                TranscriptLine(
                    segmentId: segment.id, turnIndex: index,
                    time: segment.start.addingTimeInterval(turn.start),
                    speaker: model.speaker(for: turn.speakerId),
                    text: turn.text)
            }
        }
    }

    var body: some View {
        let lines = lines
        if lines.isEmpty && model.partialText == nil {
            Text("Nothing transcribed today yet.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            TranscriptTextView(
                lines: lines,
                partialText: model.partialText,
                menu: { line, editSpeaker in lineMenu(line: line, model: model, editSpeaker: editSpeaker) },
                editor: { AnyView(SpeakerEditor(speaker: $0, model: model)) })
        }
    }
}

/// The right-click menu for one transcript line: move the line to another
/// speaker, or edit the speaker it belongs to.
@MainActor
private func lineMenu(line: TranscriptLine, model: AppModel, editSpeaker: @escaping () -> Void) -> NSMenu {
    let speaker = line.speaker
    let menu = NSMenu()
    let speakers = model.activeSpeakers.filter { !$0.isProvisional }

    menu.addItem(.sectionHeader(title: "Assign line to"))
    for target in speakers {
        menu.addItem(
            ClosureMenuItem(target.displayName, checked: target.id == speaker?.id) {
                model.assign(segmentId: line.segmentId, turnIndex: line.turnIndex, to: target.id)
            })
    }
    menu.addItem(
        ClosureMenuItem("New speaker") {
            model.assign(segmentId: line.segmentId, turnIndex: line.turnIndex, to: nil)
        })

    if let speaker {
        menu.addItem(.separator())
        menu.addItem(.sectionHeader(title: speaker.displayName))

        let merge = NSMenuItem(title: "Merge into", action: nil, keyEquivalent: "")
        let mergeMenu = NSMenu()
        for target in speakers where target.id != speaker.id {
            mergeMenu.addItem(ClosureMenuItem(target.displayName) { model.merge(speaker.id, into: target.id) })
        }
        merge.submenu = mergeMenu
        merge.isEnabled = !mergeMenu.items.isEmpty
        menu.addItem(merge)

        menu.addItem(ClosureMenuItem("Rename…", handler: editSpeaker))
        menu.addItem(
            ClosureMenuItem(speaker.isMe ? "This isn't me" : "This is me") {
                model.setMe(speaker.id, !speaker.isMe)
            })
    }

    menu.addItem(.separator())
    menu.addItem(
        ClosureMenuItem("Copy Line") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(line.text, forType: .string)
        })
    return menu
}

// MARK: - Speakers

struct SpeakersView: View {
    let model: AppModel

    var body: some View {
        let speakers = model.activeSpeakers
        let known = speakers.filter { !$0.isProvisional }
        let unknown = speakers.filter(\.isProvisional)

        if speakers.isEmpty {
            Text("No voices yet.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                Section {
                    HStack {
                        Button("Re-check unknown lines") { model.recheckUnknownLines() }
                            .disabled(model.isRecheckingUnknown || model.backfillRemaining > 0)
                        if model.isRecheckingUnknown {
                            ProgressView().controlSize(.small)
                        } else if let summary = model.recheckSummary {
                            Text(summary).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Matches unlabeled lines against the speakers you've named or numbered.")
                        .foregroundStyle(.secondary)
                }
                Section("Speakers") {
                    if known.isEmpty {
                        Text("Voices get a number after about 30 seconds of speech, or when you name them.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(known) { SpeakerRow(speaker: $0, model: model) }
                }
                if !unknown.isEmpty {
                    Section("Unknown voices") {
                        ForEach(unknown) { SpeakerRow(speaker: $0, model: model) }
                    }
                }
            }
            .listStyle(.inset)
        }
    }
}

private struct SpeakerRow: View {
    let speaker: SpeakerProfile
    let model: AppModel
    @State private var isEditing = false

    var body: some View {
        HStack {
            Circle()
                .fill(speaker.color)
                .frame(width: 8, height: 8)
            Text(speaker.displayName)
                .foregroundStyle(speaker.isProvisional ? .secondary : .primary)
            if speaker.isMe && speaker.name != nil {
                Text("me").foregroundStyle(.tertiary)
            }
            Spacer()
            Text(speaker.speechSummary)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Button("Edit") { isEditing = true }
                .controlSize(.small)
                .popover(isPresented: $isEditing, arrowEdge: .trailing) {
                    SpeakerEditor(speaker: speaker, model: model)
                }
        }
    }
}

private struct SpeakerEditor: View {
    let speaker: SpeakerProfile
    let model: AppModel
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(speaker.displayName)
                .font(.headline)
            Text("\(speaker.speechSummary) · last heard \(speaker.lastSeen.formatted(.relative(presentation: .named)))")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextField(speaker.number.map { "Speaker \($0)" } ?? "Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(saveName)

            Toggle(
                "This is me",
                isOn: Binding(get: { speaker.isMe }, set: { model.setMe(speaker.id, $0) }))

            let targets = model.activeSpeakers.filter { $0.id != speaker.id }
            Menu("Merge into…") {
                ForEach(targets) { target in
                    Button(target.displayName) { model.merge(speaker.id, into: target.id) }
                }
            }
            .disabled(targets.isEmpty)
        }
        .padding(14)
        .frame(width: 240)
        .onAppear { name = speaker.name ?? "" }
        .onDisappear(perform: saveName)
    }

    private func saveName() {
        if name != (speaker.name ?? "") {
            model.rename(speaker.id, to: name)
        }
    }
}

extension SpeakerProfile {
    private static let palette: [Color] = [.blue, .orange, .green, .pink, .purple, .teal, .red, .indigo]

    var color: Color {
        guard let number else { return .secondary }
        return Self.palette[(number - 1) % Self.palette.count]
    }

    var speechSummary: String {
        let minutes = Int(speechSeconds / 60)
        return minutes > 0 ? "\(minutes) min" : "\(Int(speechSeconds)) s"
    }
}
