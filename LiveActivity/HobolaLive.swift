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
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "dev.moulik.hobola.ios.record") {
            ControlWidgetButton(action: ToggleRecordingIntent()) {
                Label("Record", systemImage: "mic.fill")
            }
        }
        .displayName("Record")
    }
}

/// The recording on the lock screen and in the Dynamic Island: a blue dot
/// while it's live, the time it's run, and Stop.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            HStack(spacing: 12) {
                Dot(paused: context.state.paused != nil)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.state.paused ?? "Recording")
                        .font(.system(size: 15, weight: .semibold))
                    Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                        .font(.system(size: 15).monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                StopButton()
            }
            .padding(16)
            .activityBackgroundTint(nil)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Dot(paused: context.state.paused != nil)
                        Text(context.state.paused ?? "Recording")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                        .font(.system(size: 15).monospacedDigit())
                        .multilineTextAlignment(.trailing)
                        .frame(width: 72)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    StopButton()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } compactLeading: {
                Dot(paused: context.state.paused != nil)
            } compactTrailing: {
                Text(timerInterval: context.state.startedAt...Date.distantFuture, countsDown: false)
                    .monospacedDigit()
                    .frame(width: 44)
            } minimal: {
                Dot(paused: context.state.paused != nil)
            }
        }
    }
}

private struct Dot: View {
    let paused: Bool

    var body: some View {
        Circle()
            .fill(paused ? Color.secondary : Color(red: 0.04, green: 0.52, blue: 1))
            .frame(width: 10, height: 10)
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
