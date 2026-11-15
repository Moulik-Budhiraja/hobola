import CoreAudio
import Foundation

/// A microphone Core Audio knows about. `uid` stays the same across
/// restarts and reconnects, so it's what the chosen input is saved as.
struct InputDevice: Hashable, Identifiable, Sendable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transport: UInt32

    /// Recording from a Bluetooth headset's microphone switches it into call
    /// mode, which makes everything playing through it sound terrible.
    var isBluetooth: Bool {
        transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// The saved choice. Nil follows the system's default input.
    static let selectionKey = "inputDeviceUID"

    /// Every device with an input stream, in Core Audio's order.
    static func all() -> [InputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr
        else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.compactMap { id in
            guard hasInput(id), let uid = string(id, kAudioDevicePropertyDeviceUID),
                let name = string(id, kAudioObjectPropertyName)
            else { return nil }
            return InputDevice(id: id, uid: uid, name: name, transport: transport(id))
        }
    }

    /// The microphones and the defaults, read together. Core Audio can take
    /// a long time to answer while a device comes or goes, which is exactly
    /// when these are read, so this is for background threads.
    struct Snapshot: Sendable {
        let all: [InputDevice]
        /// The system's default input, whatever it is.
        let systemDefault: InputDevice?
        /// What "System Default" records from.
        let forDefault: InputDevice?
    }

    static func snapshot() -> Snapshot {
        let devices = all()
        let systemDefault = systemDefault(in: devices)
        return Snapshot(all: devices, systemDefault: systemDefault, forDefault: forDefault(in: devices, systemDefault: systemDefault))
    }

    /// What "System Default" records from: the system's default input, unless
    /// that's a Bluetooth headset. macOS makes AirPods the default input
    /// whenever they connect, and recording from them all day would leave
    /// them in call mode, so the Mac's own microphone is used instead.
    static func forDefault() -> InputDevice? {
        let devices = all()
        return forDefault(in: devices, systemDefault: systemDefault(in: devices))
    }

    private static func forDefault(in devices: [InputDevice], systemDefault: InputDevice?) -> InputDevice? {
        if let systemDefault, !systemDefault.isBluetooth { return systemDefault }
        let skipped = [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate]
        return devices.first { $0.transport == kAudioDeviceTransportTypeBuiltIn }
            ?? devices.first { !$0.isBluetooth && !skipped.contains($0.transport) }
            ?? systemDefault ?? devices.first
    }

    /// The system's default input, whatever it is.
    static func systemDefault() -> InputDevice? {
        systemDefault(in: all())
    }

    private static func systemDefault(in devices: [InputDevice]) -> InputDevice? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var id: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr
        else { return nil }
        return devices.first { $0.id == id }
    }

    /// The device saved as the choice, if it's connected.
    static func selected() -> InputDevice? {
        guard let uid = UserDefaults.standard.string(forKey: selectionKey) else { return nil }
        return all().first { $0.uid == uid }
    }

    private static func hasInput(_ id: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr && size > 0
    }

    private static func transport(_ id: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr ? value : 0
    }

    private static func string(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
