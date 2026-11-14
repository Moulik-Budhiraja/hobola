import SwiftUI

/// The record button, floating at the bottom right like Granola's. While
/// recording, or with recordings still to upload, a pill beside it shows
/// that and opens the recordings. While recording the pill ends in Pause.
struct FloatingRecorder: View {
    let open: () -> Void

    @Environment(Recorder.self) private var recorder
    @Environment(Recordings.self) private var recordings
    @State private var needsMicrophone = false

    var body: some View {
        let unsent = recordings.clips.filter { !$0.uploaded }.count
        HStack(spacing: 12) {
            if recorder.isRecording || unsent > 0 {
                HStack(spacing: 0) {
                    Button(action: open) {
                        HStack(spacing: 10) {
                            if recorder.isRecording {
                                LiveDot(interrupted: !recorder.isKeeping)
                                if let startedAt = recorder.startedAt {
                                    Elapsed(since: startedAt)
                                        .font(Theme.body.monospacedDigit())
                                }
                                Spacer(minLength: 0)
                                if recorder.isPaused {
                                    Text("Paused")
                                        .foregroundStyle(.secondary)
                                } else {
                                    Level(value: recorder.level)
                                }
                            } else {
                                Image(systemName: "arrow.up")
                                    .foregroundStyle(.secondary)
                                Text("\(plural(unsent, "recording")) to upload")
                                Spacer(minLength: 0)
                            }
                        }
                        .padding(.leading, 20)
                        .padding(.trailing, recorder.isRecording ? 8 : 20)
                        .frame(height: 56)
                        .contentShape(Rectangle())
                    }
                    if recorder.isRecording {
                        Button {
                            recorder.togglePause()
                        } label: {
                            Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                                .font(.system(size: 17, weight: .semibold))
                                .frame(width: 52, height: 56)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(recorder.isPaused ? "Resume" : "Pause")
                    }
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: Capsule())
            } else {
                Spacer()
            }

            Button {
                Task {
                    let starting = !recorder.isRecording
                    await recorder.toggle()
                    if starting, recorder.microphoneDenied { needsMicrophone = true }
                }
            } label: {
                Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .glassEffect(.regular.tint(Theme.live).interactive(), in: Circle())
            .accessibilityLabel(recorder.isRecording ? "Stop" : "Record")
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .animation(.snappy, value: recorder.isRecording)
        .alert("Microphone access is off", isPresented: $needsMicrophone) {
            Button("Open Settings") { openAppSettings() }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The app's page in Settings, where microphone access is turned on.
@MainActor
func openAppSettings() {
    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
    UIApplication.shared.open(url)
}

/// The recorder, and what happened to each recording.
struct RecordingsView: View {
    @Environment(Recorder.self) private var recorder
    @Environment(Recordings.self) private var recordings
    @Environment(\.dismiss) private var dismiss
    /// A recording the Mac hasn't transcribed, about to be deleted.
    @State private var deleting: Recordings.Session?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    RecordButton()
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }
                if recorder.microphoneDenied {
                    Section {
                        Button {
                            openAppSettings()
                        } label: {
                            HStack {
                                Label("Microphone access is off", systemImage: "mic.slash")
                                Spacer()
                                Image(systemName: "arrow.up.forward")
                                    .imageScale(.small)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tint(.primary)
                        .labelStyle(.plainIcon)
                    }
                }
                let days = Dictionary(grouping: recordings.sessions) { Calendar.current.startOfDay(for: $0.startedAt) }
                ForEach(days.keys.sorted(by: >), id: \.self) { day in
                    Section(Format.day(day)) {
                        ForEach(days[day] ?? []) { session in
                            SessionRow(session: session, isLive: session.id == recorder.sessionId)
                                .swipeActions {
                                    if session.id != recorder.sessionId {
                                        if session.isDone {
                                            Button("Delete", role: .destructive) { recordings.discard(session) }
                                        } else {
                                            // Its note doesn't exist yet, so it's asked about first.
                                            Button("Delete") { deleting = session }
                                                .tint(.red)
                                        }
                                    }
                                }
                                // On the row, so it points at the recording rather than the record button.
                                .confirmationDialog(
                                    "Delete this recording?",
                                    isPresented: Binding(
                                        get: { deleting?.id == session.id }, set: { if !$0 { deleting = nil } }),
                                    titleVisibility: .visible
                                ) {
                                    Button("Delete", role: .destructive) { recordings.discard(session) }
                                } message: {
                                    Text("It hasn't been transcribed yet.")
                                }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Recordings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .refreshable { await recordings.check() }
        }
        .presentationDragIndicator(.visible)
    }
}

private struct RecordButton: View {
    @Environment(Recorder.self) private var recorder
    @Environment(Recordings.self) private var recordings

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 20) {
                // As wide as Pause, so the record button stays in the middle.
                Color.clear.frame(width: 52, height: 52)
                Button {
                    Task { await recorder.toggle() }
                } label: {
                    ZStack {
                        Circle()
                            .fill(recorder.isRecording ? Theme.live : Color(uiColor: .secondarySystemFill))
                            .frame(width: 88, height: 88)
                        Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(recorder.isRecording ? .white : .primary)
                    }
                    .scaleEffect(recorder.isRecording && !recorder.isPaused ? 1 + CGFloat(recorder.level) * 0.08 : 1)
                    .animation(.easeOut(duration: 0.2), value: recorder.level)
                }
                .accessibilityLabel(recorder.isRecording ? "Stop" : "Record")
                Button {
                    recorder.togglePause()
                } label: {
                    Image(systemName: recorder.isPaused ? "play.fill" : "pause.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .frame(width: 52, height: 52)
                        .background(Color(uiColor: .secondarySystemFill), in: Circle())
                        .contentShape(Circle())
                }
                .accessibilityLabel(recorder.isPaused ? "Resume" : "Pause")
                .opacity(recorder.isRecording ? 1 : 0)
                .disabled(!recorder.isRecording)
            }
            .buttonStyle(.plain)

            Group {
                if let startedAt = recorder.startedAt {
                    Elapsed(since: startedAt)
                        .font(.system(size: 28, weight: .regular, design: .serif).monospacedDigit())
                } else {
                    Text("0:00")
                        .font(.system(size: 28, weight: .regular, design: .serif).monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            VStack(spacing: 4) {
                if recorder.isPaused {
                    Text("Paused")
                } else if recorder.state == .interrupted {
                    Text("Paused for a call")
                } else if recorder.isMacNearby {
                    Text("Paused · Mac nearby")
                }
                if let error = recorder.error {
                    Text(error)
                }
                if recordings.hasChecked {
                    Text(recordings.homeMac.map { "Transcribed on \($0.name)" } ?? "No home Mac")
                }
            }
            .font(Theme.footnote)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
    }
}

private struct SessionRow: View {
    let session: Recordings.Session
    let isLive: Bool

    @Environment(Recorder.self) private var recorder
    @Environment(Recordings.self) private var recordings

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(isLive ? Theme.live : .secondary)
                .frame(width: 32, height: 32)
                .background(Theme.fill, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(session.isFromWatch ? "\(Format.time(session.startedAt)) · Apple Watch" : Format.time(session.startedAt))
                    .font(Theme.headline)
                Text(status)
                    .font(Theme.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(Format.duration(session.duration))
                .font(Theme.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var icon: String {
        if isLive { return "waveform" }
        if session.isFromWatch { return "applewatch" }
        if session.isDone { return "checkmark" }
        if session.clips.contains(where: { !$0.uploaded }) { return "arrow.up" }
        return "clock"
    }

    private var status: String {
        let clips = session.clips
        if isLive { return recorder.isPaused ? "Paused" : "Recording" }
        if clips.contains(where: { !$0.uploaded }) {
            let sending = clips.contains { recordings.uploading.contains($0.id) }
            return sending ? "Uploading" : "Waiting to upload"
        }
        if session.isDone { return "Transcribed" }
        let mac = recordings.homeMac?.name
        if clips.contains(where: { $0.server == .transcribing }) {
            return mac.map { "Transcribing on \($0)" } ?? "Transcribing"
        }
        return mac.map { "Waiting for \($0)" } ?? "Waiting for a home Mac"
    }
}

/// "12:04", or "1:02:09" past an hour, ticking every second.
struct Elapsed: View {
    let since: Date

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { context in
            let seconds = max(Int(context.date.timeIntervalSince(since)), 0)
            Text(seconds >= 3600
                ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                : String(format: "%d:%02d", seconds / 60, seconds % 60))
        }
    }
}

/// Blue while recording, the colour that means live. Grey while a call has the microphone.
private struct LiveDot: View {
    let interrupted: Bool
    @State private var dim = false

    var body: some View {
        Circle()
            .fill(interrupted ? Color.secondary : Theme.live)
            .frame(width: 8, height: 8)
            .opacity(dim && !interrupted ? 0.35 : 1)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.9).repeatForever()) { dim = true }
            }
    }
}

/// A few bars that follow the microphone level.
private struct Level: View {
    let value: Float

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<5, id: \.self) { index in
                let threshold = Float(index) / 5
                Capsule()
                    .fill(value > threshold ? Theme.live : Color.secondary.opacity(0.3))
                    .frame(width: 3, height: 6 + CGFloat(index) * 2.5)
            }
        }
        .animation(.easeOut(duration: 0.15), value: value)
    }
}
