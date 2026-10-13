import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct HobolaLiveBundle: WidgetBundle {
    var body: some Widget {
        RecordingLiveActivity()
    }
}

/// Always on the lock screen: Record while idle, and while recording a blue
/// dot, the time it's run and Stop. In the Dynamic Island only while recording.
struct RecordingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivity.self) { context in
            HStack(spacing: 12) {
                if let startedAt = context.state.startedAt {
                    Dot(paused: context.state.paused != nil)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(context.state.paused ?? "Recording")
                            .font(.system(size: 15, weight: .semibold))
                        Elapsed(since: startedAt)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    StopButton()
                } else {
                    Image("Logo")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    Text("Hobola")
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    RecordButton()
                }
            }
            .padding(16)
            .activityBackgroundTint(nil)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 8) {
                        Dot(paused: context.state.paused != nil || context.state.startedAt == nil)
                        Text(context.state.startedAt == nil ? "Hobola" : context.state.paused ?? "Recording")
                            .font(.system(size: 15, weight: .semibold))
                    }
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    if let startedAt = context.state.startedAt {
                        Elapsed(since: startedAt)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 72)
                    }
                }
                DynamicIslandExpandedRegion(.bottom) {
                    Group {
                        if context.state.startedAt == nil { RecordButton() } else { StopButton() }
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } compactLeading: {
                Dot(paused: context.state.paused != nil || context.state.startedAt == nil)
            } compactTrailing: {
                if let startedAt = context.state.startedAt {
                    Text(timerInterval: startedAt...Date.distantFuture, countsDown: false)
                        .monospacedDigit()
                        .frame(width: 44)
                }
            } minimal: {
                Dot(paused: context.state.paused != nil || context.state.startedAt == nil)
            }
        }
    }
}

private let blue = Color(red: 0.04, green: 0.52, blue: 1)

private struct Dot: View {
    let paused: Bool

    var body: some View {
        Circle()
            .fill(paused ? Color.secondary : blue)
            .frame(width: 10, height: 10)
    }
}

private struct Elapsed: View {
    let since: Date

    var body: some View {
        Text(timerInterval: since...Date.distantFuture, countsDown: false)
            .font(.system(size: 15).monospacedDigit())
    }
}

private struct RecordButton: View {
    var body: some View {
        Button(intent: StartRecordingIntent()) {
            Label("Record", systemImage: "mic.fill")
                .font(.system(size: 14, weight: .semibold))
        }
        .buttonStyle(.borderedProminent)
        .tint(blue)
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
