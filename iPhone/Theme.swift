import SwiftUI
import UIKit

/// The Mac app's system at iPhone sizes: Apple's text styles, label greys, a
/// serif only for page and note titles, and one meaning per colour. Blue is
/// live or an action, and every person keeps one hue.
enum Theme {
    static let pageTitle = Font.system(size: 34, design: .serif)
    static let noteTitle = Font.system(size: 30, design: .serif)
    static let headline = Font.headline
    static let body = Font.body
    static let subheadline = Font.subheadline
    static let footnote = Font.footnote
    static let footnoteBold = Font.footnote.weight(.semibold)
    static let noteBody = Font.system(size: 17)

    /// Pages, the same white and dark grey as the Mac app's windows and the website.
    static let background = dynamic(light: 0xFFFFFF, dark: 0x1E1E1E)

    static let live = Color.accentColor
    static let fill = Color.primary.opacity(0.05)
    static let separator = Color.primary.opacity(0.08)
    /// Behind the words a search found and the line it opened, as on the Mac.
    static let highlight = Color.accentColor.opacity(0.18)

    /// One hue per numbered speaker, as (light, dark), the same seven as the
    /// Mac and the website. Orange is left out because amber means "needs
    /// review", and blue because it means "live".
    private static let personHues: [(UInt32, UInt32)] = [
        (0x248A3D, 0x30D158),  // green
        (0x8944AB, 0xBF5AF2),  // purple
        (0xD30F45, 0xFF375F),  // pink
        (0x0071A4, 0x64D2FF),  // cyan
        (0x5856D6, 0x7D7AFF),  // indigo
        (0x7F6545, 0xAC8E68),  // brown
        (0x0C817B, 0x66D4CF),  // teal
    ]
    private static let personColors = personHues.map { dynamic(light: $0.0, dark: $0.1) }

    /// One of the seven hues, counted from 1 as the server sends them. Grey without one.
    static func color(slot: Int?) -> Color {
        guard let slot, slot >= 1 else { return Color(uiColor: .systemGray) }
        return personColors[(slot - 1) % personColors.count]
    }

    /// The hue of a person in a note, from their speaker handle ("S3"). The
    /// owner and anyone without a number are grey.
    static func color(handle: String?, isOwner: Bool = false) -> Color {
        isOwner ? Color(uiColor: .systemGray) : color(slot: speakerSlot(handle))
    }

    /// S1 is the first hue, S8 the first again.
    static func speakerSlot(_ handle: String?) -> Int? {
        guard let handle, handle.hasPrefix("S"), let number = Int(handle.dropFirst()), number > 0 else { return nil }
        return (number - 1) % 7 + 1
    }

    /// A hue for someone known only by name, such as a space member.
    static func color(forName name: String) -> Color {
        let hash = name.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fff_ffff }
        return personColors[hash % personColors.count]
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    /// Page titles in the navigation bar use the serif, as on the Mac and the website.
    static func styleNavigationBars() {
        guard let serif = UIFont.systemFont(ofSize: 34).fontDescriptor.withDesign(.serif) else { return }
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: UIFont(descriptor: serif, size: 34)]
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(
            red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// "J" for Jeffrey.
func initial(_ name: String) -> String {
    name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
}

// MARK: - Shared pieces

/// A person's face: their contact's picture, or their initial on their hue.
/// Unlinked people are a ring.
struct Face: View {
    let name: String
    let color: Color
    var size: CGFloat = 28
    var filled = true
    var photo: UIImage? = nil

    var body: some View {
        if let photo {
            Image(uiImage: photo)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            Circle()
                .fill(filled ? color : .clear)
                .overlay {
                    if !filled { Circle().strokeBorder(color, lineWidth: 1) }
                }
                .frame(width: size, height: size)
                .overlay {
                    Text(initial(name))
                        .font(.system(size: size * 0.42, weight: .semibold))
                        .foregroundStyle(filled ? .white : color)
                }
        }
    }
}

/// Up to three faces in a row, overlapping, as on the website: two and "+N"
/// past three, or an icon when nobody was identified. Always the same width
/// so titles line up.
struct FaceStack: View {
    let faces: [SharedNoteSummary.Face]
    var size: CGFloat = 28

    var body: some View {
        let shown = faces.count > 3 ? Array(faces.prefix(2)) : faces
        let step = size * 0.75
        ZStack(alignment: .leading) {
            if faces.isEmpty {
                Image(systemName: "text.alignleft")
                    .font(.system(size: size * 0.45))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .background(Theme.fill, in: Circle())
            }
            ForEach(Array(shown.enumerated()), id: \.offset) { index, face in
                Face(
                    name: face.name, color: Theme.color(slot: face.slot), size: size,
                    photo: ContactsBook.shared.photo(for: face)
                )
                .offset(x: CGFloat(index) * step)
                .zIndex(Double(3 - index))
            }
            if faces.count > 3 {
                Text("+\(faces.count - 2)")
                    .font(.system(size: size * 0.36, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: size, height: size)
                    .background(Color(uiColor: .secondarySystemFill), in: Circle())
                    .offset(x: 2 * step)
            }
        }
        .frame(width: size + 2 * step, height: size, alignment: .leading)
    }
}

/// An SF Symbol in a soft circle, for folders and places.
struct IconCircle: View {
    let systemName: String
    var size: CGFloat = 32

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.44))
            .foregroundStyle(.secondary)
            .frame(width: size, height: size)
            .background(Theme.fill, in: Circle())
    }
}

/// Where a page would wait, once its load has failed and there's nothing
/// saved to show.
struct LoadFailed: View {
    let retry: () async -> Void

    var body: some View {
        VStack(spacing: 8) {
            Text("Couldn't load")
                .foregroundStyle(.secondary)
            Button("Retry") { Task { await retry() } }
                .foregroundStyle(Theme.live)
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
    }
}

/// "3 notes", "1 person".
func plural(_ count: Int, _ one: String, _ many: String? = nil) -> String {
    "\(count) \(count == 1 ? one : many ?? one + "s")"
}

/// A list row's icon in grey, as in the website's sidebar. Blue is kept for
/// live things and actions.
struct PlainIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Label {
            configuration.title
        } icon: {
            configuration.icon.foregroundStyle(.secondary)
        }
    }
}

extension LabelStyle where Self == PlainIconLabelStyle {
    static var plainIcon: PlainIconLabelStyle { PlainIconLabelStyle() }
}
