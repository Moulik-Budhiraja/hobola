import SwiftUI

/// Pauses listening for a while, so it isn't left off for days by mistake.
struct PauseMenu: View {
    let model: AppModel

    var body: some View {
        ThemedMenu(width: 200, debugName: "pause") { close in
            VStack(spacing: 0) {
                MenuSectionLabel(title: "Pause for")
                ForEach(PauseLength.timed, id: \.self) { length in
                    MenuRow(title: length.title, symbol: "clock") {
                        close()
                        model.pause(for: length)
                    }
                }
                MenuDivider()
                MenuRow(title: PauseLength.untilResumed.title, symbol: "pause") {
                    close()
                    model.pause(for: .untilResumed)
                }
            }
        } label: { isOpen in
            IconButtonLabel(symbol: "pause.fill", isActive: isOpen)
        }
        .help("Pause")
    }
}
