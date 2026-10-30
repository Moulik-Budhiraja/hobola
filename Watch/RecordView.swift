import SwiftUI

/// One big record button, the time, and what's still to reach the iPhone.
/// Blue means live, as on the iPhone and the Mac.
struct RecordView: View {
    @Environment(Recorder.self) private var recorder
    @Environment(Recordings.self) private var recordings
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(spacing: 10) {
            Button {
                Task { await recorder.toggle() }
            } label: {
                ZStack {
                    Circle()
                        .fill(recorder.isRecording ? Color.accentColor : Color.gray.opacity(0.25))
                    Image(systemName: recorder.isRecording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 30, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 92, height: 92)
                .scaleEffect(recorder.isRecording ? 1 + CGFloat(recorder.level) * 0.08 : 1)
                .animation(.easeOut(duration: 0.2), value: recorder.level)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder.isRecording ? "Stop" : "Record")

            Group {
                if let startedAt = recorder.startedAt {
                    Text(startedAt, style: .timer)
                } else {
                    Text("0:00")
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 24, weight: .regular, design: .serif).monospacedDigit())

            if let status {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active { recordings.sendWaiting() }
        }
    }

    private var status: String? {
        if recorder.state == .interrupted { return "Paused for a call" }
        if let error = recorder.error { return error }
        let waiting = recordings.clips.count
        if waiting > 0 { return "\(waiting) \(waiting == 1 ? "recording" : "recordings") for iPhone" }
        return nil
    }
}
