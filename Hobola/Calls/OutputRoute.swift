import CoreAudio
import Foundation

/// Where call audio is playing, which decides whether the microphone can hear it.
enum OutputRoute: String, Codable, Sendable {
    case headphones
    case speakers
    /// Can't tell, such as a USB device. Treated like speakers.
    case unknown

    /// Classifies an output device from its Core Audio transport type and,
    /// for built-in output, its data source (`hdpn` or `ispk`).
    static func classify(transport: UInt32, dataSource: UInt32?) -> OutputRoute {
        switch transport {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return .headphones
        case kAudioDeviceTransportTypeBuiltIn:
            return dataSource == fourCC("hdpn") ? .headphones : .speakers
        case kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort:
            return .speakers
        default: return .unknown
        }
    }

    /// Whether the microphone may pick up what the call plays.
    var canEcho: Bool { self != .headphones }

    static func fourCC(_ code: String) -> UInt32 {
        code.utf8.reduce(0) { $0 << 8 | UInt32($1) }
    }
}

extension OutputRoute {
    /// `current()`, read off the main thread.
    static func read() async -> OutputRoute {
        await Task.detached { current() }.value
    }

    /// Where the system's default output plays now.
    static func current() -> OutputRoute {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return .unknown }
        var transport: UInt32 = 0
        address.mSelector = kAudioDevicePropertyTransportType
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport)
        var source: UInt32 = 0
        address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource, mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        size = UInt32(MemoryLayout<UInt32>.size)
        let hasSource = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &source) == noErr
        return classify(transport: transport, dataSource: hasSource ? source : nil)
    }
}
