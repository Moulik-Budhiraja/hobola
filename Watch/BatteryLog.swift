import Foundation
import WatchKit

/// How fast recording drains the battery, and whether watchOS stopped
/// giving the app audio, measured since recording started or the watch came
/// off the charger. It's only read when the screen comes on or a clip
/// finishes, so measuring costs nothing extra.
struct BatteryLog {
    private static let defaults = UserDefaults.standard

    /// Recording started, or after charging.
    static func begin() {
        guard let level = reading()?.level else { return }
        defaults.set(Date().timeIntervalSince1970, forKey: "batterySince")
        defaults.set(level, forKey: "batteryAtStart")
        defaults.set(0.0, forKey: "missedBefore")
        defaults.set(0.0, forKey: "missedNow")
        defaults.set(0, forKey: "relaunches")
    }

    /// watchOS ended the app and it started recording again on launch.
    static func relaunched() {
        defaults.set(defaults.double(forKey: "missedBefore") + defaults.double(forKey: "missedNow"), forKey: "missedBefore")
        defaults.set(0.0, forKey: "missedNow")
        defaults.set(defaults.integer(forKey: "relaunches") + 1, forKey: "relaunches")
    }

    /// Seconds without audio in this launch, from the recorder.
    static func note(missed: TimeInterval) {
        defaults.set(missed, forKey: "missedNow")
    }

    /// "11%/hr over 1h 20m", plus any time without audio, or nil before
    /// there's enough to go on.
    static func summary() -> String? {
        guard let (level, charging) = reading() else { return nil }
        let since = defaults.double(forKey: "batterySince")
        let start = defaults.float(forKey: "batteryAtStart")
        // Charging, or never started: measure from here.
        if since == 0 || level > start || charging {
            begin()
            return nil
        }
        let hours = (Date().timeIntervalSince1970 - since) / 3600
        guard hours >= 0.25 else { return nil }
        let perHour = Int((Double(start - level) * 100 / hours).rounded())
        var parts = ["\(perHour)%/hr over \(Format.duration(hours * 3600))"]
        let missed = defaults.double(forKey: "missedBefore") + defaults.double(forKey: "missedNow")
        if missed >= 30 { parts.append("No audio \(Format.duration(missed))") }
        let relaunches = defaults.integer(forKey: "relaunches")
        if relaunches > 0 { parts.append("Restarted \(relaunches)×") }
        return parts.joined(separator: "\n")
    }

    private static func reading() -> (level: Float, charging: Bool)? {
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        defer { device.isBatteryMonitoringEnabled = false }
        let level = device.batteryLevel
        guard level >= 0 else { return nil }
        return (level, device.batteryState == .charging || device.batteryState == .full)
    }
}
