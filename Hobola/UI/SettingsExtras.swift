import SwiftUI

/// Apps whose calls are never recorded, under "Record calls": a menu to add
/// one, then a row for each.
struct NeverRecordApps: View {
    let model: AppModel

    @State private var choices: (recent: [CallApp], others: [CallApp]) = ([], [])

    var body: some View {
        SettingsRow(title: "Never record") {
            ThemedMenu(width: 240, debugName: "never-record") { close in
                VStack(spacing: 0) {
                    rows(choices.recent, close: close)
                    if !choices.recent.isEmpty && !choices.others.isEmpty { MenuDivider() }
                    ScrollView {
                        VStack(spacing: 0) { rows(choices.others, close: close) }
                    }
                    .scrollIndicators(.never)
                    .frame(height: min(CGFloat(choices.others.count) * 28, 280))
                }
            } label: { isOpen in
                PillLabel(title: "Add", isOpen: isOpen)
            }
            .disabled(choices.recent.isEmpty && choices.others.isEmpty)
        }
        // Read again as apps are added and removed, so the menu leaves out what's listed.
        .task(id: model.neverRecordApps) {
            let excluded = Set(model.neverRecordApps)
            choices = await Task.detached { AppModel.neverRecordChoices(excluded: excluded) }.value
        }
        ForEach(model.neverRecordedApps, id: \.id) { app in
            SettingsRow(title: app.name) {
                IconButton(symbol: "minus.circle", help: "Remove") { model.setNeverRecord(app, false) }
            }
        }
    }

    private func rows(_ apps: [CallApp], close: @escaping () -> Void) -> some View {
        ForEach(apps, id: \.id) { app in
            MenuRow(title: app.name, symbol: app.kind == .browser ? "globe" : "phone") {
                close()
                model.setNeverRecord(app, true)
            }
        }
    }
}
