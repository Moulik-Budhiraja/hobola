import Foundation
import IOKit.ps

/// What the Mac is running on.
struct PowerState: Equatable, Sendable {
    /// False on a Mac with no battery, which never pauses for one.
    var hasBattery = false
    /// Running on the battery, not plugged in.
    var onBattery = false
    /// How full the battery is, 0 to 100.
    var percent = 100

    static func current() -> PowerState {
        #if DEBUG
            if let fake = debugOverride { return fake }
        #endif
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return PowerState() }
        return from(
            sources.compactMap { IOPSGetPowerSourceDescription(info, $0)?.takeUnretainedValue() as? [String: Any] })
    }

    /// Reads the Mac's own battery out of IOKit's power sources. A UPS or a
    /// keyboard's battery is not the Mac's.
    static func from(_ sources: [[String: Any]]) -> PowerState {
        for source in sources {
            guard source[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                source[kIOPSIsPresentKey] as? Bool ?? true
            else { continue }
            let charge = source[kIOPSCurrentCapacityKey] as? Int ?? 100
            let full = source[kIOPSMaxCapacityKey] as? Int ?? 100
            return PowerState(
                hasBattery: true,
                onBattery: source[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue,
                percent: full > 0 ? min(max(charge * 100 / full, 0), 100) : 100)
        }
        return PowerState()
    }

    #if DEBUG
        /// `HOBOLA_BATTERY=15` pretends the Mac is on battery at 15%, and
        /// `HOBOLA_BATTERY=15+` that it's plugged in at 15%.
        private static let debugOverride: PowerState? = {
            guard let value = ProcessInfo.processInfo.environment["HOBOLA_BATTERY"],
                let percent = Int(value.trimmingCharacters(in: ["+"]))
            else { return nil }
            return PowerState(hasBattery: true, onBattery: !value.hasSuffix("+"), percent: percent)
        }()
    #endif
}

/// When a low battery pauses listening: only while running on the battery,
/// so plugging in resumes straight away.
enum BatteryRule {
    static let thresholds = [10, 20, 30, 50]
    static let defaultThreshold = 20
    /// Once paused, the battery has to climb this far past the threshold to
    /// resume while still unplugged. Its reading goes up and down a percent
    /// as the load changes, which would otherwise stop and start listening.
    static let resumeMargin = 2

    static func shouldPause(_ power: PowerState, enabled: Bool, threshold: Int, isPaused: Bool) -> Bool {
        guard enabled, power.hasBattery, power.onBattery else { return false }
        return power.percent < threshold + (isPaused ? resumeMargin : 0)
    }
}

/// Reports the power source and battery level changing. IOKit calls back
/// when they do, so nothing is polled.
@MainActor
final class PowerMonitor {
    var onChange: ((PowerState) -> Void)?
    private var source: CFRunLoopSource?

    func start() {
        guard source == nil else { return }
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            // Called on the main run loop, which the source is added to.
            MainActor.assumeIsolated {
                guard let context else { return }
                let monitor = Unmanaged<PowerMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.onChange?(PowerState.current())
            }
        }
        guard let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.source = source
    }
}

extension AppModel {
    static let lowBatteryPauseKey = "pauseOnLowBattery"
    static let lowBatteryThresholdKey = "lowBatteryThreshold"

    /// Starts following the battery. Also decides at launch, so a Mac that's
    /// already low starts paused.
    func watchPower() {
        powerMonitor.onChange = { [weak self] power in
            guard let self, power != self.power else { return }
            self.power = power
            self.applyBatteryRule()
        }
        powerMonitor.start()
        applyBatteryRule()
    }

    /// `afterSettingsChange` judges the battery against the new setting
    /// alone, without the margin that keeps a pause from flickering.
    func applyBatteryRule(afterSettingsChange: Bool = false) {
        let isPaused = pauseReasons.contains(.battery)
        let pause = BatteryRule.shouldPause(
            power, enabled: pausesOnLowBattery, threshold: lowBatteryThreshold, isPaused: isPaused && !afterSettingsChange)
        if pause != isPaused { setPaused(pause, reason: .battery) }
    }
}
