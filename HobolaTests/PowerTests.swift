import IOKit.ps
import XCTest

@testable import Hobola

final class BatteryRuleTests: XCTestCase {
    private func battery(_ percent: Int, plugged: Bool = false) -> PowerState {
        PowerState(hasBattery: true, onBattery: !plugged, percent: percent)
    }

    private func pauses(_ power: PowerState, enabled: Bool = true, threshold: Int = 20, isPaused: Bool = false) -> Bool {
        BatteryRule.shouldPause(power, enabled: enabled, threshold: threshold, isPaused: isPaused)
    }

    func testPausesBelowTheThresholdOnBattery() {
        XCTAssertFalse(pauses(battery(21)))
        XCTAssertFalse(pauses(battery(20)))
        XCTAssertTrue(pauses(battery(19)))
        XCTAssertTrue(pauses(battery(3)))
    }

    func testPluggedInNeverPauses() {
        XCTAssertFalse(pauses(battery(5, plugged: true)))
        // Plugging in resumes straight away, however low the battery still is.
        XCTAssertFalse(pauses(battery(5, plugged: true), isPaused: true))
    }

    func testSwitchTurnsTheRuleOff() {
        XCTAssertFalse(pauses(battery(5), enabled: false))
        XCTAssertFalse(pauses(battery(5), enabled: false, isPaused: true))
    }

    func testThresholds() {
        XCTAssertEqual(BatteryRule.thresholds, [10, 20, 30, 50])
        XCTAssertEqual(BatteryRule.defaultThreshold, 20)
        XCTAssertTrue(pauses(battery(45), threshold: 50))
        XCTAssertFalse(pauses(battery(15), threshold: 10))
        XCTAssertTrue(pauses(battery(9), threshold: 10))
    }

    func testMacWithNoBatteryNeverPauses() {
        XCTAssertFalse(pauses(PowerState()))
        XCTAssertFalse(pauses(PowerState(hasBattery: false, onBattery: true, percent: 0)))
    }

    func testStaysPausedWhileTheReadingWobbles() {
        // 19% paused it. Reading 20% or 21% a moment later doesn't resume.
        XCTAssertTrue(pauses(battery(20), isPaused: true))
        XCTAssertTrue(pauses(battery(21), isPaused: true))
        XCTAssertFalse(pauses(battery(22), isPaused: true))
    }
}

final class PowerStateTests: XCTestCase {
    private func source(type: String, state: String, charge: Int, full: Int = 100, present: Bool = true) -> [String: Any] {
        [
            kIOPSTypeKey: type, kIOPSPowerSourceStateKey: state, kIOPSCurrentCapacityKey: charge,
            kIOPSMaxCapacityKey: full, kIOPSIsPresentKey: present,
        ]
    }

    func testOnBattery() {
        let power = PowerState.from([source(type: kIOPSInternalBatteryType, state: kIOPSBatteryPowerValue, charge: 15)])
        XCTAssertEqual(power, PowerState(hasBattery: true, onBattery: true, percent: 15))
    }

    func testPluggedIn() {
        let power = PowerState.from([source(type: kIOPSInternalBatteryType, state: kIOPSACPowerValue, charge: 15)])
        XCTAssertEqual(power, PowerState(hasBattery: true, onBattery: false, percent: 15))
    }

    func testChargeIsAShareOfFull() {
        let power = PowerState.from([
            source(type: kIOPSInternalBatteryType, state: kIOPSBatteryPowerValue, charge: 1200, full: 6000)
        ])
        XCTAssertEqual(power.percent, 20)
    }

    func testDesktopHasNoBattery() {
        XCTAssertEqual(PowerState.from([]), PowerState(hasBattery: false, onBattery: false, percent: 100))
    }

    func testUPSIsNotTheMacsBattery() {
        let power = PowerState.from([source(type: kIOPSUPSType, state: kIOPSBatteryPowerValue, charge: 10)])
        XCTAssertFalse(power.hasBattery)
        XCTAssertFalse(BatteryRule.shouldPause(power, enabled: true, threshold: 20, isPaused: false))
    }

    func testMissingBatteryIsSkipped() {
        let power = PowerState.from([
            source(type: kIOPSInternalBatteryType, state: kIOPSBatteryPowerValue, charge: 0, present: false)
        ])
        XCTAssertFalse(power.hasBattery)
    }
}
