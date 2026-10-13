import CoreBluetooth
import Foundation

/// Says over Bluetooth that this Mac is listening, so the owner's iPhone and
/// Apple Watch nearby stop keeping audio this Mac already hears. Only while
/// listening and signed in; nothing is advertised otherwise.
@MainActor
final class MacBeacon: NSObject, CBPeripheralManagerDelegate {
    private var manager: CBPeripheralManager?
    private var service: CBUUID?

    func update(listening: Bool, accountId: String?) {
        let wanted = listening ? accountId.map(Beacon.serviceUUID(forAccount:)) : nil
        guard wanted != service else { return }
        service = wanted
        if wanted != nil, manager == nil {
            // Advertising starts once Bluetooth reports it's on.
            manager = CBPeripheralManager(delegate: self, queue: nil)
            return
        }
        apply()
    }

    private func apply() {
        guard let manager, manager.state == .poweredOn else { return }
        manager.stopAdvertising()
        if let service {
            manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [service]])
        }
    }

    nonisolated func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        Task { @MainActor in self.apply() }
    }
}
