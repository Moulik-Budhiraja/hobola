import AppKit
import SwiftUI

/// Colours, type and formats shared by the menu bar popover and the main window.
///
/// Text styles are Apple's 13/16, 12/15 and 11/14. A serif is used only for
/// page and note titles. Colours carry one meaning each: blue is live or an
/// action, amber needs review, and every person keeps one hue.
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
    static let reviewFill = dynamic(light: 0xFFF6E6, dark: 0x3A2E1A)
    static let reviewText = dynamic(light: 0x8A5300, dark: 0xFFC56B)
    static let separator = Color.primary.opacity(0.08)
    static let rowSeparator = Color.primary.opacity(0.06)
    static let selection = Color.primary.opacity(0.07)
    static let fill = Color.primary.opacity(0.05)

    static let windowBackground = dynamic(light: 0xFFFFFF, dark: 0x1E1E1E)
    static let sidebarBackground = dynamic(light: 0xF2F2F2, dark: 0x262626)
    static let paneBackground = dynamic(light: 0xFAFAFA, dark: 0x232323)
    static let cardBackground = dynamic(light: 0xF5F5F7, dark: 0x2C2C2E)
    /// Themed dropdowns, the same as the website's.
    static let menuBackground = dynamic(light: 0xFFFFFF, dark: 0x2A2A2A)

    /// One hue per numbered speaker, as (light, dark). Orange is left out
    /// because amber means "needs review", and blue because it means "live".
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

    var body: some View {
        Circle()
            .fill(Theme.color(for: speaker))
            .frame(width: size, height: size)
            .overlay {
                Text(speaker?.initial ?? "?")
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 2)
            }
            .overlay {
                if ringed { Circle().strokeBorder(Theme.windowBackground, lineWidth: 2).padding(-2) }
            }
    }

    private var fontSize: CGFloat {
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
                circle(face.color, text: face.initial, textColor: .white)
                    .offset(x: step * CGFloat(index))
            }
        }
        .frame(width: size + step * 2, height: size, alignment: .leading)
    }

    private func circle(_ fill: Color, text: String, textColor: Color, nudge: CGFloat = 0) -> some View {
        Circle()
            .fill(fill)
            .frame(width: size, height: size)
            .overlay {
                Text(text)
                    .font(.system(size: size < 28 ? 10 : 13, weight: .semibold))
                    .foregroundStyle(textColor)
                    .minimumScaleFactor(0.6)
                    .padding(.horizontal, 2)
                    .offset(x: nudge)
            }
            .background(Circle().fill(Theme.windowBackground).padding(-2))
    }
}

extension FaceStack.Face {
    init(_ speaker: SpeakerProfile?) {
        self.init(color: Theme.color(for: speaker), initial: speaker?.initial ?? "?")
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

// MARK: - Formats

enum Format {
    /// "51m", "1h 05m".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = max(Int((seconds / 60).rounded()), seconds > 0 ? 1 : 0)
        guard minutes >= 60 else { return "\(minutes)m" }
        let rest = minutes % 60
        return rest == 0 ? "\(minutes / 60)h" : String(format: "%dh %02dm", minutes / 60, rest)
    }

    /// "18 min", as the transcript shows conversation lengths.
    static func minutes(_ seconds: TimeInterval) -> String {
        "\(max(Int((seconds / 60).rounded()), 1)) min"
    }

    /// "2:31 PM".
    static func time(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    /// "Now", "12:48 PM", "Yesterday", "Saturday" or "Tue 6 Oct".
    static func lastTalked(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return time(date) }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return shortDay(date)
    }

    /// "Tue 6 Oct".
    static func shortDay(_ date: Date) -> String {
        date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }

    /// "Today", "Yesterday" or "Thu 8 Oct".
    static func day(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return shortDay(date)
    }

    /// "Today, 4:10 PM" or "Thu 8 Oct, 4:10 PM".
    static func dayAndTime(_ date: Date) -> String {
        "\(day(date)), \(time(date))"
    }

    /// "1h 13m later".
    static func gap(_ seconds: TimeInterval) -> String {
        "\(duration(seconds)) later"
    }

    /// "today", "yesterday", "Thursday" or "6 Oct", after "since".
    static func since(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "today" }
        if calendar.isDateInYesterday(date) { return "yesterday" }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.wide))
        }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }
}
