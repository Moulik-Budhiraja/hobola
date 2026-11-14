import CoreBluetooth
import CryptoKit
import Foundation
import Security

/// A Mac that's listening says so over Bluetooth, so the owner's iPhone
/// nearby can stop keeping audio the Mac already hears. What it says is a
/// service UUID made from the account's beacon key and the time. The key
/// comes from the server and only that account's devices have it, so nobody
/// else can make the UUID or tell whose it is, and a friend's Mac recording
/// too doesn't pause this phone.
///
/// The UUID changes every `step`, and a listener accepts the one for now
/// and the ones either side, for clocks that disagree a little. So a copy of
/// what the Mac said stops working after a minute or so: making the phone
/// pause takes relaying the Mac's beacon as it's sent, from beside a Mac
/// that really is listening.
enum Beacon {
    /// How long each UUID lasts.
    static let step: TimeInterval = 30

    /// The UUID a Mac with this key advertises at this time.
    static func serviceUUID(key: Data, at date: Date) -> CBUUID {
        serviceUUID(key: key, counter: counter(at: date))
    }

    /// The UUIDs a listener takes as the Mac at this time.
    static func accepted(key: Data, at date: Date) -> [CBUUID] {
        let now = counter(at: date)
        return [now - 1, now, now + 1].map { serviceUUID(key: key, counter: $0) }
    }

    /// When the UUID next changes.
    static func nextChange(after date: Date) -> Date {
        Date(timeIntervalSince1970: Double(counter(at: date) + 1) * step)
    }

    private static func counter(at date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 / step).rounded(.down))
    }

    private static func serviceUUID(key: Data, counter: Int64) -> CBUUID {
        var message = Data("hobola-beacon".utf8)
        withUnsafeBytes(of: counter.bigEndian) { message.append(contentsOf: $0) }
        let code = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
        var bytes = Array(code.prefix(16))
        // A version 4 style UUID, so it's well formed.
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return CBUUID(nsuuid: NSUUID(uuidBytes: bytes) as UUID)
    }
}

/// The account's secrets: the notes server token and the beacon key.
///
/// A released build keeps them in the keychain. A debug Mac build never
/// touches the keychain. The released app's items trust only its own
/// signature (Developer ID, dev.moulik.hobola), and an item a debug build
/// saves trusts only that build, so any other build that reads either one
/// makes macOS ask the owner for their password. Debug builds signed
/// another way, and ad-hoc builds whose signature changes with every build,
/// would set each other off too. So a debug Mac build keeps them in its own
/// defaults instead. scripts/check-launch.sh refuses to launch a test build
/// whose binary calls the keychain; see AGENTS.md.
enum Secrets {
    static func load(service: String, account: String) -> Data? {
        #if DEBUG && os(macOS)
            return UserDefaults.standard.data(forKey: debugKey(service, account))
        #else
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
            ]
            var item: CFTypeRef?
            guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess else { return nil }
            return item as? Data
        #endif
    }

    /// Readable after the first unlock, since the iPhone looks for the Mac
    /// while it's locked.
    static func save(_ data: Data, service: String, account: String) {
        #if DEBUG && os(macOS)
            UserDefaults.standard.set(data, forKey: debugKey(service, account))
        #else
            delete(service: service, account: account)
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            SecItemAdd(query as CFDictionary, nil)
        #endif
    }

    static func delete(service: String, account: String) {
        #if DEBUG && os(macOS)
            UserDefaults.standard.removeObject(forKey: debugKey(service, account))
        #else
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
        #endif
    }

    #if DEBUG && os(macOS)
        private static func debugKey(_ service: String, _ account: String) -> String {
            "debugSecret.\(service).\(account)"
        }
    #endif
}

/// The account's beacon key.
enum BeaconKey {
    private static let service = "dev.moulik.hobola.beacon"
    private static let account = NotesServer.baseURL.host ?? "notes"

    private struct Response: Decodable { let key: String? }

    /// Asks the server for the key and keeps it. Returns what's kept when
    /// the server can't be reached or doesn't have one to give.
    static func refresh(from server: NotesServer) async -> Data? {
        guard let response: Response = try? await server.get("/api/mac/beacon"),
            let key = response.key.flatMap({ Data(base64Encoded: $0) }), key.count >= 16
        else { return load() }
        if key != load() { save(key) }
        return key
    }

    #if DEBUG && os(macOS)
        // A debug build never touches the keychain: see `ServerToken`.
        // `HOBOLA_BEACON_KEY` gives a key as base64.
        nonisolated(unsafe) private static var held = ProcessInfo.processInfo.environment["HOBOLA_BEACON_KEY"]
            .flatMap { Data(base64Encoded: $0) }

        private static let lock = NSLock()

        static func load() -> Data? { lock.withLock { held } }
        static func save(_ key: Data) { lock.withLock { held = key } }
        static func delete() { lock.withLock { held = nil } }
    #else
    static func load() -> Data? {
        Secrets.load(service: service, account: account)
    }

    static func save(_ key: Data) {
        Secrets.save(key, service: service, account: account)
    }

    static func delete() {
        Secrets.delete(service: service, account: account)
    }
    #endif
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
        private var key: Data?
        private var loop: Task<Void, Never>?
        private var seenThisScan = false
        private var misses = 0

        init(every: TimeInterval, window: TimeInterval = 4, threshold: Int = -75) {
            self.every = every
            self.window = window
            self.threshold = threshold
        }

        /// Starts looking for the Mac that has this beacon key, or stops with nil.
        func watch(key: Data?) {
            loop?.cancel()
            loop = nil
            central?.stopScan()
            self.key = key
            guard key != nil else {
                isNearby = false
                return
            }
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
            guard let central, central.state == .poweredOn, let key else { return }
            seenThisScan = false
            // Only what a Mac with the key would be saying right now is found.
            central.scanForPeripherals(
                withServices: Beacon.accepted(key: key, at: Date()),
                options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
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
