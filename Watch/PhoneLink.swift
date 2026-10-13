import Foundation
import Observation
import WatchConnectivity
import WatchKit

/// The watch's side of the iPhone app. Clips wait on the watch and go to the
/// iPhone in batches: radio time costs more battery than the audio itself,
/// and an hour of talking is only about 11 MB. A batch goes when the watch is
/// charging, half an hour of talking has built up, or the oldest clip has
/// waited 40 minutes. WatchConnectivity then sends them when it suits the
/// system. The iPhone uploads them for the home Mac like its own.
///
/// The 40 minutes is set by the Mac: it sorts the day into notes an hour
/// behind, so a clip has to reach it within the hour or it misses the sort.
///
/// The iPhone also says whether it's recording and which account it's
/// signed in to.
@MainActor
@Observable
final class PhoneLink: NSObject, WCSessionDelegate {
    struct Pending: Codable, Hashable {
        let id: UUID
        let sessionId: UUID
        let startedAt: Date
        let duration: TimeInterval
    }

    private(set) var pending: [Pending] = []
    /// What the iPhone last said.
    private(set) var phoneRecording = false
    private(set) var phoneUpdatedAt: Date?
    private(set) var account: String? = UserDefaults.standard.string(forKey: "accountId")

    @ObservationIgnored var onContext: (() -> Void)?

    private static let batchTalking: TimeInterval = 30 * 60
    private static let batchAge: TimeInterval = 40 * 60

    static let folderURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = support.appendingPathComponent("Clips", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let indexURL = folderURL.appendingPathComponent("index.json")

    private static func fileURL(for id: UUID) -> URL {
        folderURL.appendingPathComponent("\(id.uuidString.lowercased()).m4a")
    }

    override init() {
        super.init()
        if let data = try? Data(contentsOf: Self.indexURL),
            let saved = try? JSONDecoder().decode([Pending].self, from: data)
        {
            pending = saved.filter { FileManager.default.fileExists(atPath: Self.fileURL(for: $0.id).path) }
        }
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// The iPhone said it's recording, recently enough that it's still in range.
    var isPhoneRecording: Bool {
        guard phoneRecording, let phoneUpdatedAt else { return false }
        return Date().timeIntervalSince(phoneUpdatedAt) < WatchProtocol.freshFor
    }

    var pendingTalking: TimeInterval { pending.reduce(0) { $0 + $1.duration } }

    private func save() {
        try? JSONEncoder().encode(pending).write(to: Self.indexURL, options: .atomic)
    }

    func queue(_ clip: SpeechRecorder.Clip, sessionId: UUID) {
        pending.append(Pending(id: clip.id, sessionId: sessionId, startedAt: clip.startedAt, duration: clip.duration))
        save()
        sendIfDue()
    }

    /// Hands the waiting clips to WatchConnectivity if a batch is due.
    func sendIfDue(force: Bool = false) {
        guard !pending.isEmpty else { return }
        let device = WKInterfaceDevice.current()
        let charging = device.batteryState == .charging || device.batteryState == .full
        let oldest = pending.map(\.startedAt).min() ?? Date()
        let due = force || charging || pendingTalking >= Self.batchTalking
            || Date().timeIntervalSince(oldest) >= Self.batchAge
        guard due else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isCompanionAppInstalled else { return }
        let sending = Set(session.outstandingFileTransfers.compactMap {
            ($0.file.metadata?[WatchProtocol.clipId] as? String).flatMap(UUID.init(uuidString:))
        })
        for clip in pending where !sending.contains(clip.id) {
            session.transferFile(
                Self.fileURL(for: clip.id),
                metadata: [
                    WatchProtocol.clipId: clip.id.uuidString,
                    WatchProtocol.sessionId: clip.sessionId.uuidString,
                    WatchProtocol.startedAt: clip.startedAt.timeIntervalSince1970,
                    WatchProtocol.duration: clip.duration,
                ])
        }
    }

    private func sent(_ id: UUID) {
        pending.removeAll { $0.id == id }
        save()
        try? FileManager.default.removeItem(at: Self.fileURL(for: id))
    }

    private func apply(_ context: [String: Any]) {
        phoneRecording = context[WatchProtocol.phoneRecording] as? Bool ?? false
        phoneUpdatedAt = (context[WatchProtocol.updatedAt] as? Double).map(Date.init(timeIntervalSince1970:))
        if let account = context[WatchProtocol.account] as? String, account != self.account {
            self.account = account
            UserDefaults.standard.set(account, forKey: "accountId")
        }
        onContext?()
    }

    // MARK: WCSessionDelegate

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let context = session.receivedApplicationContext
        Task { @MainActor in
            self.apply(context)
            self.sendIfDue()
        }
    }

    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        Task { @MainActor in self.apply(context) }
    }

    nonisolated func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        guard error == nil,
            let id = (fileTransfer.file.metadata?[WatchProtocol.clipId] as? String).flatMap(UUID.init(uuidString:))
        else { return }
        Task { @MainActor in self.sent(id) }
    }
}
