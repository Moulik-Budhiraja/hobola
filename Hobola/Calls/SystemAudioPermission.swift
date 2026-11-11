import AppKit
import Foundation

/// The "System Audio Recording Only" permission a process tap needs. macOS
/// has no public way to check it, so this uses the private TCC calls other
/// recorders use, and reports unknown if they're missing.
enum SystemAudioPermission {
    enum Status: Equatable {
        case authorized
        case denied
        case unknown
    }

    private static let service = "kTCCServiceAudioCapture" as CFString

    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping (Bool) -> Void) -> Void

    private static let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    static func status() -> Status {
        guard let symbol = dlsym(tcc, "TCCAccessPreflight") else { return .unknown }
        switch unsafeBitCast(symbol, to: Preflight.self)(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .unknown
        }
    }

    /// Shows the permission prompt if the owner hasn't answered it yet.
    static func request() async -> Status {
        guard let symbol = dlsym(tcc, "TCCAccessRequest") else { return .unknown }
        let request = unsafeBitCast(symbol, to: Request.self)
        let granted = await withCheckedContinuation { continuation in
            request(service, nil) { continuation.resume(returning: $0) }
        }
        return granted ? .authorized : .denied
    }

    static func openSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
        NSWorkspace.shared.open(url)
    }
}
