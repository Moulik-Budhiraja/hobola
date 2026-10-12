import SwiftUI

struct MenuContentView: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            TranscriptView(segments: model.segments, partialText: model.partialText)
            Divider()
            footer
        }
        .frame(width: 400, height: 520)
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

struct TranscriptView: View {
    let segments: [TranscriptSegment]
    let partialText: String?

    var body: some View {
        if segments.isEmpty && partialText == nil {
            Text("Nothing transcribed today yet.")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(segments) { segment in
                            SegmentRow(time: segment.start, text: segment.text, isPartial: false)
                                .id(segment.id)
                        }
                        if let partialText {
                            SegmentRow(time: nil, text: partialText, isPartial: true)
                        }
                        Color.clear.frame(height: 1).id(bottomID)
                    }
                    .padding(14)
                }
                .onAppear { proxy.scrollTo(bottomID, anchor: .bottom) }
                .onChange(of: segments.count) { proxy.scrollTo(bottomID, anchor: .bottom) }
                .onChange(of: partialText) { proxy.scrollTo(bottomID, anchor: .bottom) }
            }
        }
    }

    private let bottomID = "bottom"
}

private struct SegmentRow: View {
    let time: Date?
    let text: String
    let isPartial: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(time.map { $0.formatted(date: .omitted, time: .shortened) } ?? "now")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(.tertiary)
                .frame(width: 58, alignment: .leading)
            Text(text)
                .font(.system(size: 13))
                .foregroundStyle(isPartial ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
