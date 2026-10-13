import Foundation

/// Dates and lengths worded the same in the Mac app, the iPhone app and on the website.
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
