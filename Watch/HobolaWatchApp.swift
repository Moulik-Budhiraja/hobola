import SwiftUI

@main
struct HobolaWatchApp: App {
    @State private var recorder = WatchRecorder(phone: PhoneLink())

    var body: some Scene {
        WindowGroup {
            WatchView()
                .environment(recorder)
        }
    }
}

/// One button, and what the watch is doing: listening, paused because the
/// iPhone is already recording, or off. Then how much talking it has
/// kept today and how much is still to go to the iPhone.
struct WatchView: View {
    @Environment(WatchRecorder.self) private var recorder
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isLuminanceReduced) private var isLuminanceReduced

    var body: some View {
        VStack(spacing: 10) {
            Button {
                recorder.toggle()
            } label: {
                ZStack {
                    Circle()
                        .fill(recorder.isKeeping ? Color.accentColor : Color.gray.opacity(0.25))
                    Image(systemName: recorder.isOn ? "stop.fill" : "mic.fill")
                        .font(.system(size: 28, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 84, height: 84)
                .scaleEffect(recorder.isKeeping && !isLuminanceReduced ? 1 + CGFloat(recorder.level) * 0.06 : 1)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(recorder.isOn ? "Stop" : "Record")

            Text(status)
                .font(.system(size: 15, weight: .semibold))
            VStack(spacing: 2) {
                if recorder.keptToday > 0 {
                    Text("\(Format.duration(recorder.keptToday)) today")
                }
                if recorder.phone.pendingTalking > 0 {
                    Text("\(Format.duration(recorder.phone.pendingTalking)) to send")
                }
                if let battery = recorder.battery {
                    Text(battery)
                }
                if let error = recorder.error {
                    Text(error).lineLimit(2)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .onOpenURL { url in
            // The Record complication.
            if url.host == "record" { recorder.start() }
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            recorder.isVisible = phase == .active
        }
    }

    private var status: String {
        switch recorder.state {
        case .off: "Off"
        case .interrupted: "Paused for a call"
        case .listening:
            recorder.isPhoneRecording ? "Paused · iPhone" : "Listening"
        }
    }
}
