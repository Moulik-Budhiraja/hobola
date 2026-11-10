import SwiftUI

// The controls every part of Hobola shares: the window, Settings and the menu
// bar panel draw the same pill, switch and icon button.

/// An outlined capsule button, for an action that isn't the main one.
struct PillButton: View {
    let title: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Theme.body)
                .lineLimit(1)
                .foregroundStyle(isEnabled ? .primary : .tertiary)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(isHovering && isEnabled ? Theme.fill : .clear, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.separator))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }
}

/// A symbol with no background until the pointer is over it.
struct IconButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            IconButtonLabel(symbol: symbol, isActive: isHovering && isEnabled)
                .opacity(isEnabled ? 1 : 0.4)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .help(help)
    }
}

/// What an icon button looks like, for menus that draw their own button.
struct IconButtonLabel: View {
    let symbol: String
    var isActive = false

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .frame(width: 28, height: 28)
            .background(isActive ? Theme.fill : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
    }
}

/// A small switch that is dark when on, so blue stays for what is live.
struct SwitchToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 8) {
            configuration.label
            Spacer(minLength: 8)
            // A button, so it takes keyboard focus and Space flips it.
            Button {
                configuration.isOn.toggle()
            } label: {
            Capsule()
                .fill(configuration.isOn ? AnyShapeStyle(Color.primary.opacity(0.85)) : AnyShapeStyle(Color.primary.opacity(0.15)))
                .frame(width: 32, height: 18)
                .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                    Circle()
                        .fill(Theme.windowBackground)
                        .frame(width: 14, height: 14)
                        .padding(2)
                }
                .animation(.easeOut(duration: 0.12), value: configuration.isOn)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isOn ? "On" : "Off")
        }
    }
}

extension ToggleStyle where Self == SwitchToggleStyle {
    static var hobola: SwitchToggleStyle { SwitchToggleStyle() }
}
