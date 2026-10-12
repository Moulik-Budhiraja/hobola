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

/// One speaker's words within a saved segment, flattened for display.
private struct TranscriptLine: Identifiable {
    let id: String
    let time: Date
    let speakerId: UUID?
    let text: String
}

struct TranscriptView: View {
    let model: AppModel

    private var lines: [TranscriptLine] {
        model.segments.flatMap { segment -> [TranscriptLine] in
            guard let turns = segment.turns, !turns.isEmpty else {
                return [TranscriptLine(id: segment.id.uuidString, time: segment.start, speakerId: nil, text: segment.text)]
            }
            return turns.enumerated().map { index, turn in
                TranscriptLine(
                    id: "\(segment.id.uuidString)-\(index)",
                    time: segment.start.addingTimeInterval(turn.start),
                    speakerId: model.speaker(for: turn.speakerId)?.id,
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
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                            let showsSpeaker = index == 0 || lines[index - 1].speakerId != line.speakerId
                            LineRow(
                                time: line.time, text: line.text, isPartial: false,
                                speaker: showsSpeaker ? .some(model.speaker(for: line.speakerId)) : nil,
                                model: model)
                        }
                        if let partialText = model.partialText {
                            LineRow(time: nil, text: partialText, isPartial: true, speaker: nil, model: model)
                        }
                        Color.clear.frame(height: 1).id(bottomID)
                    }
                    .padding(14)
                }
                .onAppear { proxy.scrollTo(bottomID, anchor: .bottom) }
                .onChange(of: model.segments.count) { proxy.scrollTo(bottomID, anchor: .bottom) }
                .onChange(of: model.partialText) { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
        }
    }

    private let bottomID = "bottom"
}

private struct LineRow: View {
    let time: Date?
    let text: String
    let isPartial: Bool
    /// nil hides the label. `.some(nil)` shows it for a voice with no speaker.
    let speaker: SpeakerProfile??
    let model: AppModel

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(time.map { $0.formatted(date: .omitted, time: .shortened) } ?? "now")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 58, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                if let speaker {
                    if let speaker {
                        SpeakerLabel(speaker: speaker, model: model)
                            .padding(.top, 4)
                    } else {
                        Text("Unknown")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 4)
                    }
                }
                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(isPartial ? .secondary : .primary)
                    .textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// A speaker's name that opens the speaker editor when clicked.
private struct SpeakerLabel: View {
    let speaker: SpeakerProfile
    let model: AppModel
    @State private var isEditing = false

    var body: some View {
        Button {
            isEditing = true
        } label: {
            Text(speaker.displayName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(speaker.color)
        }
        .buttonStyle(.plain)
        .popover(isPresented: $isEditing, arrowEdge: .trailing) {
            SpeakerEditor(speaker: speaker, model: model)
        }
    }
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
