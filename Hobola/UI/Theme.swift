import AppKit
import SwiftUI

/// Colours, type and formats shared by the menu bar popover and the main window.
///
/// Text styles are Apple's 13/16, 12/15 and 11/14. A serif is used only for
/// page and note titles. Colours carry one meaning each: blue is live or the
/// one main action, and every person keeps one hue.
enum Theme {
    static let pageTitle = Font.system(size: 34, design: .serif)
    static let headline = Font.system(size: 13, weight: .semibold)
    static let body = Font.system(size: 13)
    static let subheadline = Font.system(size: 12)
    static let subheadlineBold = Font.system(size: 12, weight: .semibold)
    static let caption = Font.system(size: 11)
    static let captionBold = Font.system(size: 11, weight: .semibold)
    static let noteBody = Font.system(size: 15)

    static let live = Color.accentColor
    static let separator = Color.primary.opacity(0.08)
    static let rowSeparator = Color.primary.opacity(0.06)
    static let selection = Color.primary.opacity(0.07)
    static let fill = Color.primary.opacity(0.05)
    /// Behind the words a search matched, and the line it opened.
    static let highlight = Color.accentColor.opacity(0.18)

    static let windowBackground = dynamic(light: 0xFFFFFF, dark: 0x1E1E1E)
    static let sidebarBackground = dynamic(light: 0xF2F2F2, dark: 0x262626)
    static let paneBackground = dynamic(light: 0xFAFAFA, dark: 0x232323)
    static let cardBackground = dynamic(light: 0xF5F5F7, dark: 0x2C2C2E)
    /// Themed dropdowns, the same as the website's.
    static let menuBackground = dynamic(light: 0xFFFFFF, dark: 0x2A2A2A)

    /// One hue per numbered speaker, as (light, dark). Blue is left out
    /// because it means "live".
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

    /// Fill for a person's avatar and talk-share segment. The owner and
    /// unidentified voices are always grey.
    static func color(for speaker: SpeakerProfile?) -> Color {
        guard let speaker, !speaker.isMe else { return Color(nsColor: .systemGray) }
        guard let number = speaker.number else { return Color(nsColor: .systemGray).opacity(0.6) }
        return personColors[(number - 1) % personColors.count]
    }

    /// One of the seven hues, counted from 1 as the server sends them. Grey without one.
    static func color(slot: Int?) -> Color {
        guard let slot, slot >= 1 else { return Color(nsColor: .systemGray) }
        return personColors[(slot - 1) % personColors.count]
    }

    /// A hue for someone known only by name, such as a space member.
    static func color(forName name: String) -> Color {
        let hash = name.lowercased().unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fff_ffff }
        return personColors[hash % personColors.count]
    }

    /// Colour of a speaker's name above their words.
    static func nameColor(for speaker: SpeakerProfile?) -> Color {
        guard let speaker, !speaker.isMe, speaker.number != nil else { return .secondary }
        return color(for: speaker)
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            NSColor(hex: appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light)
        })
    }
}

extension NSColor {
    convenience init(hex: UInt32) {
        self.init(
            srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension SpeakerProfile {
    /// The colour of this speaker's name in transcripts.
    var color: Color { Theme.nameColor(for: self) }

    /// "Me" for the owner, as transcripts and talk shares show them.
    var shortName: String { isMe ? "Me" : displayName }

    /// A letter for named people, the number for numbered voices.
    var initial: String {
        if let name, let first = name.first { return String(first).uppercased() }
        if isMe { return "M" }
        if let number { return String(number) }
        return "?"
    }

    var speechSummary: String {
        let minutes = Int(speechSeconds / 60)
        return minutes > 0 ? "\(minutes) min" : "\(Int(speechSeconds)) s"
    }
}

// MARK: - Shared views

struct Avatar: View {
    let speaker: SpeakerProfile?
    var size: CGFloat = 22
    var ringed = false
    /// The letter's size, when the one that goes with `size` doesn't suit.
    var fontSize: CGFloat? = nil

    var body: some View {
        let photo = ContactsBook.shared.photo(for: speaker)
        // No colour under a photo, or it tints the picture when a pressed row fades.
        Circle()
            .fill(photo == nil ? Theme.color(for: speaker) : Theme.windowBackground)
            .frame(width: size, height: size)
            .overlay {
                if let photo {
                    Image(nsImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                } else {
                    Text(speaker?.initial ?? "?")
                        .font(.system(size: fontSize ?? defaultFontSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 2)
                }
            }
            .overlay {
                if ringed { Circle().strokeBorder(Theme.windowBackground, lineWidth: 2).padding(-2) }
            }
    }

    private var defaultFontSize: CGFloat {
        switch size {
        case ..<23: 10
        case ..<30: 11
        case ..<40: 13
        default: 22
        }
    }
}

/// Up to three people in a note as overlapping circles, the first on top. With
/// more than three, the third circle counts the rest. The width is the same
/// for any number of people, so titles beside it line up.
struct FaceStack: View {
    struct Face {
        let color: Color
        let initial: String
        /// Their contact's picture, shown in place of the letter.
        var photo: NSImage? = nil
    }

    let faces: [Face]
    var size: CGFloat = 24

    /// The default stack's width, for things that stand in for it.
    static let width: CGFloat = 24 + 18 * 2

    private var step: CGFloat { size * 3 / 4 }

    var body: some View {
        let shown = faces.count > 3 ? Array(faces.prefix(2)) : faces
        ZStack(alignment: .leading) {
            if faces.count > 3 {
                // The count leans right, out from under the circle in front.
                circle(Theme.fill, text: "+\(faces.count - 2)", textColor: .secondary, nudge: 2)
                    .offset(x: step * 2)
            }
            ForEach(Array(shown.enumerated().reversed()), id: \.offset) { index, face in
                circle(face.color, text: face.initial, textColor: .white, photo: face.photo)
                    .offset(x: step * CGFloat(index))
            }
        }
        .frame(width: size + step * 2, height: size, alignment: .leading)
    }

    private func circle(
        _ fill: Color, text: String, textColor: Color, nudge: CGFloat = 0, photo: NSImage? = nil
    ) -> some View {
        // No colour under a photo: a pressed row fades its faces, and the
        // person's colour would show through the picture as a tint.
        Circle()
            .fill(photo == nil ? fill : Theme.windowBackground)
            .frame(width: size, height: size)
            .overlay {
                if let photo {
                    Image(nsImage: photo)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                } else {
                    Text(text)
                        .font(.system(size: size < 28 ? 10 : 13, weight: .semibold))
                        .foregroundStyle(textColor)
                        .minimumScaleFactor(0.6)
                        .padding(.horizontal, 2)
                        .offset(x: nudge)
                }
            }
            .background(Circle().fill(Theme.windowBackground).padding(-2))
    }
}

extension FaceStack.Face {
    @MainActor init(_ speaker: SpeakerProfile?) {
        self.init(
            color: Theme.color(for: speaker), initial: speaker?.initial ?? "?",
            photo: ContactsBook.shared.photo(for: speaker))
    }

    init(_ face: SharedNoteSummary.Face) {
        self.init(color: Theme.color(slot: face.slot), initial: String(face.name.prefix(1)).uppercased())
    }
}

/// Text that acts as a link: blue, or grey when there's nothing behind it yet.
struct LinkButton: View {
    let title: String
    var font: Font = Theme.body
    var role: Color = Theme.live
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, font: Font = Theme.body, role: Color = Theme.live, action: @escaping () -> Void) {
        self.title = title
        self.font = font
        self.role = role
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(font)
                .foregroundStyle(isEnabled ? AnyShapeStyle(role) : AnyShapeStyle(.tertiary))
        }
        .buttonStyle(.plain)
        .pointerOnHover(isEnabled)
    }
}

extension View {
    func pointerOnHover(_ enabled: Bool = true) -> some View {
        onHover { inside in
            if inside && enabled { NSCursor.pointingHand.set() } else { NSCursor.arrow.set() }
        }
    }
}
