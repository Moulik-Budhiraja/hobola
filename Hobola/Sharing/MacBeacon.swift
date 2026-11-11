import CoreBluetooth
import Foundation

/// Says over Bluetooth that this Mac is listening, so the owner's iPhone
/// nearby stops keeping audio this Mac already hears. Only while listening
/// and signed in; nothing is advertised otherwise. What it says changes
/// every `Beacon.step`, so a copy of it soon stops working.
@MainActor
final class MacBeacon: NSObject, CBPeripheralManagerDelegate {
    private var manager: CBPeripheralManager?
    private var key: Data?
    /// Advertises the next UUID each time the last one runs out.
    private var rotation: Task<Void, Never>?

    func update(listening: Bool, key: Data?) {
        let wanted = listening ? key : nil
        guard wanted != self.key else { return }
        self.key = wanted
        rotation?.cancel()
        rotation = nil
        guard wanted != nil else { return apply() }
        if manager == nil {
            // Advertising starts once Bluetooth reports it's on.
            manager = CBPeripheralManager(delegate: self, queue: nil)
        }
        rotation = Task { [weak self] in
            while !Task.isCancelled {
                self?.apply()
                let wait = Beacon.nextChange(after: Date()).timeIntervalSinceNow
                try? await Task.sleep(for: .seconds(max(wait, 0.05)))
            }
        }
    }

    private func apply() {
        guard let manager, manager.state == .poweredOn else { return }
        manager.stopAdvertising()
        if let key {
            manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [Beacon.serviceUUID(key: key, at: Date())]])
        }
    }

    nonisolated func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        Task { @MainActor in self.apply() }
    }
}
