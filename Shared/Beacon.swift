import CoreBluetooth
import CryptoKit
import Foundation

/// A Mac that's listening says so over Bluetooth, so the iPhone and Apple
/// Watch nearby can stop keeping audio it's already hearing. The beacon is a
/// service UUID made from the account's ID, so only that person's devices
/// pause for it, not a friend's whose Mac is recording too.
enum Beacon {
    static func serviceUUID(forAccount accountId: String) -> CBUUID {
        var bytes = Array(SHA256.hash(data: Data("hobola-beacon:\(accountId)".utf8)).prefix(16))
        // A version 4 style UUID, so it's well formed.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let uuid = NSUUID(uuidBytes: bytes) as UUID
        return CBUUID(nsuuid: uuid)
    }
}

#if os(iOS) || os(watchOS)
    /// Looks for the account's Mac beacon now and then: a few seconds of
    /// scanning every so often, which costs little. "Nearby" means seen with a
    /// strong enough signal to be in the same room, and it takes two misses in
    /// a row to stop being nearby, so walking past a wall doesn't flip it.
    @MainActor
    final class MacNearby: NSObject, CBCentralManagerDelegate {
        private(set) var isNearby = false {
            didSet { if isNearby != oldValue { onChange?(isNearby) } }
        }
        var onChange: ((Bool) -> Void)?

        private let every: TimeInterval
        private let window: TimeInterval
        /// Weaker than this (dBm) is probably another room.
        private let threshold: Int
        private var central: CBCentralManager?
        private var service: CBUUID?
        private var loop: Task<Void, Never>?
        private var seenThisScan = false
        private var misses = 0

        init(every: TimeInterval, window: TimeInterval = 4, threshold: Int = -75) {
            self.every = every
            self.window = window
            self.threshold = threshold
        }

        /// Starts looking for this account's Mac, or stops with nil.
        func watch(account accountId: String?) {
            loop?.cancel()
            loop = nil
            central?.stopScan()
            guard let accountId else {
                isNearby = false
                return
            }
            service = Beacon.serviceUUID(forAccount: accountId)
            if central == nil {
                central = CBCentralManager(delegate: self, queue: nil, options: [CBCentralManagerOptionShowPowerAlertKey: false])
            }
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.scanOnce()
                    try? await Task.sleep(for: .seconds(self?.every ?? 60))
                }
            }
        }

        private func scanOnce() async {
            guard let central, central.state == .poweredOn, let service else { return }
            seenThisScan = false
            central.scanForPeripherals(withServices: [service], options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            try? await Task.sleep(for: .seconds(window))
            central.stopScan()
            if seenThisScan {
                misses = 0
                isNearby = true
            } else {
                misses += 1
                if misses >= 2 { isNearby = false }
            }
        }

        nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
            let off = central.state != .poweredOn
            Task { @MainActor in if off { self.isNearby = false } }
        }

        nonisolated func centralManager(
            _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
            advertisementData: [String: Any], rssi RSSI: NSNumber
        ) {
            let strong = RSSI.intValue >= threshold && RSSI.intValue != 127
            Task { @MainActor in if strong { self.seenThisScan = true } }
        }
    }
#endif
