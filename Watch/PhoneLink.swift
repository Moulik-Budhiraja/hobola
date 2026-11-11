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
/// The iPhone also says whether it's recording.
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

    @ObservationIgnored var onContext: (() -> Void)?
    /// One wake-up, when the oldest waiting clip is due, rather than checking often.
    @ObservationIgnored private var deadline: Task<Void, Never>?

    /// Tries again after a transfer fails: the wait doubles each time up to
    /// the batch age, and starts over once one gets through.
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var retryWait = PhoneLink.firstRetry

    private static let batchTalking: TimeInterval = 30 * 60
    private static let batchAge: TimeInterval = 40 * 60
    private static let firstRetry: TimeInterval = 5 * 60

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

    /// Until when the iPhone's latest word counts: it said it's recording,
    /// and it says so again every few minutes while it's in range.
    var phoneHoldsUntil: Date? {
        guard phoneRecording, let phoneUpdatedAt else { return nil }
        return phoneUpdatedAt.addingTimeInterval(WatchProtocol.freshFor)
    }

    var isPhoneRecording: Bool { phoneHoldsUntil.map { Date() < $0 } ?? false }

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
        guard due else {
            scheduleDeadline(at: oldest.addingTimeInterval(Self.batchAge))
            return
        }
        deadline?.cancel()
        deadline = nil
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

    private func scheduleDeadline(at date: Date) {
        guard deadline == nil else { return }
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(date.timeIntervalSinceNow, 1)))
            guard !Task.isCancelled else { return }
            self?.deadline = nil
            self?.sendIfDue()
        }
    }

    private func sent(_ id: UUID) {
        pending.removeAll { $0.id == id }
        save()
        try? FileManager.default.removeItem(at: Self.fileURL(for: id))
        retryWait = Self.firstRetry
    }

    /// A transfer failed. The clip is still waiting, but its batch has gone
    /// and nothing else would send it until another clip came along.
    private func failed() {
        guard retry == nil else { return }
        let wait = retryWait
        retryWait = min(retryWait * 2, Self.batchAge)
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.retry = nil
            self?.sendIfDue(force: true)
        }
    }

    private func apply(_ context: [String: Any]) {
        phoneRecording = context[WatchProtocol.phoneRecording] as? Bool ?? false
        phoneUpdatedAt = (context[WatchProtocol.updatedAt] as? Double).map(Date.init(timeIntervalSince1970:))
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
        guard error == nil else {
            Task { @MainActor in self.failed() }
            return
        }
        guard let id = (fileTransfer.file.metadata?[WatchProtocol.clipId] as? String).flatMap(UUID.init(uuidString:))
        else { return }
        Task { @MainActor in self.sent(id) }
    }
}
