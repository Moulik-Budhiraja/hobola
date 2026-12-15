import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct HobolaLiveBundle: WidgetBundle {
    var body: some Widget {
        RecordingLiveActivity()
        RecordControl()
    }
}

/// A Record button for the lock screen or Control Center. One tap starts
/// recording without opening the app; another stops it.
struct RecordControl: ControlWidget {
    private let kind = Bundle.main.object(forInfoDictionaryKey: "RecordControlKind") as! String

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: kind) {
            ControlWidgetButton(action: ToggleRecordingIntent()) {
                Label("Record", systemImage: "mic.fill")
            }
        }
        .displayName("Record")
    }
}

/// The recording on the lock screen and in the Dynamic Island: a blue dot
/// while it's live, the time it's run, Pause and Stop. After Stop it shows
/// the upload until that's done.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            HStack(spacing: 12) {
                Mark(state: context.state)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.title)
                        .font(.system(size: 15, weight: .semibold))
                    Length(state: context.state)
                        .font(.system(size: 15).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if context.state.stoppedAt == nil {
                    PauseButton(state: context.state)
                    StopButton()
                }
            }
            .padding(16)
            .activityBackgroundTint(nil)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Mark(state: context.state)
                        Text(context.state.title)
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Length(state: context.state)
                        .font(.system(size: 15).monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 72)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    if context.state.stoppedAt == nil {
                        HStack(spacing: 12) {
                            PauseButton(state: context.state)
                            StopButton()
                        }
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
            } compactLeading: {
                Mark(state: context.state)
            } compactTrailing: {
                Length(state: context.state)
                    .monospacedDigit()
                    .frame(width: 44)
            } minimal: {
                Mark(state: context.state)
            }
        }
    }
}

/// A blue dot while recording, grey while paused, and an arrow once it's
/// stopped and uploading.
private struct Mark: View {
    let state: RecordingActivity.ContentState

    var body: some View {
        Group {
            if state.stoppedAt != nil {
                Image(systemName: "arrow.up")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(state.isWaiting ? Color.secondary : Self.live)
            } else {
                Circle()
                    .fill(state.paused != nil ? Color.secondary : Self.live)
                    .frame(width: 10, height: 10)
            }
        }
        // The same width either way, so the text beside it doesn't move.
        .frame(width: 12)
    }

    private static let live = Color(red: 0.04, green: 0.52, blue: 1)
}

/// How long it's run, counting while recording and fixed once stopped.
private struct Length: View {
    let state: RecordingActivity.ContentState

    var body: some View {
        if let stoppedAt = state.stoppedAt {
            let seconds = max(Int(stoppedAt.timeIntervalSince(state.startedAt)), 0)
            Text(seconds >= 3600
                ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                : String(format: "%d:%02d", seconds / 60, seconds % 60))
        } else {
            Text(timerInterval: state.startedAt...Date.distantFuture, countsDown: false)
        }
    }
}

/// Pause, or Resume once the person has paused it.
private struct PauseButton: View {
    let state: RecordingActivity.ContentState

    var body: some View {
        let paused = state.pausedByPerson == true
        Button(intent: PauseRecordingIntent()) {
            Label(paused ? "Resume" : "Pause", systemImage: paused ? "play.fill" : "pause.fill")
                .labelStyle(.iconOnly)
                .font(.system(size: 14, weight: .semibold))
        }
        .buttonStyle(.bordered)
        .tint(.primary)
    }
}

private struct StopButton: View {
    var body: some View {
        Button(intent: StopRecordingIntent()) {
            Label("Stop", systemImage: "stop.fill")
                .font(.system(size: 14, weight: .semibold))
        }
        .buttonStyle(.bordered)
        .tint(.primary)
    }
}
