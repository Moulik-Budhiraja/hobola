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

/// "Battery is below 20%": the switch turns the rule off, and the menu picks
/// how low. Not shown on a Mac with no battery.
struct BatterySetting: View {
    @Bindable var model: AppModel

    var body: some View {
        if model.power.hasBattery {
            SettingsRow(title: "Battery is below") {
                ThemedMenu(width: 120, debugName: "battery") { close in
                    VStack(spacing: 0) {
                        ForEach(BatteryRule.thresholds, id: \.self) { percent in
                            MenuRow(title: "\(percent)%", checked: percent == model.lowBatteryThreshold) {
                                close()
                                model.lowBatteryThreshold = percent
                            }
                        }
                    }
                } label: { isOpen in
                    PillLabel(title: "\(model.lowBatteryThreshold)%", isOpen: isOpen)
                }
                .disabled(!model.pausesOnLowBattery)
                .opacity(model.pausesOnLowBattery ? 1 : 0.4)
                Toggle(isOn: $model.pausesOnLowBattery) { EmptyView() }
                    .toggleStyle(.hobola)
                    .fixedSize()
                    .accessibilityLabel("Battery is below")
            }
        }
    }
}
