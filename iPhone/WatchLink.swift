import Foundation
import WatchConnectivity

/// The iPhone's side of the Apple Watch app. Recordings from the watch arrive
/// as files, which join the upload queue like the iPhone's own. The iPhone
/// tells the watch whether it's recording, so they don't both keep the same
/// conversation, and which account's Mac to look for.
@MainActor
final class WatchLink: NSObject, WCSessionDelegate {
    private let recordings: Recordings
    private var phoneRecording = false
    private var account: String?
    private var heartbeat: Task<Void, Never>?

    init(recordings: Recordings) {
        self.recordings = recordings
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func update(phoneRecording: Bool, account: String?) {
        guard phoneRecording != self.phoneRecording || account != self.account else { return }
        self.phoneRecording = phoneRecording
        self.account = account
        send()
        heartbeat?.cancel()
        heartbeat = nil
        guard phoneRecording else { return }
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(WatchProtocol.heartbeat))
                self?.send()
            }
        }
    }

    private func send() {
        let session = WCSession.default
        guard WCSession.isSupported(), session.activationState == .activated, session.isPaired,
            session.isWatchAppInstalled
        else { return }
        var context: [String: Any] = [
            WatchProtocol.phoneRecording: phoneRecording,
            WatchProtocol.updatedAt: Date().timeIntervalSince1970,
        ]
        if let account { context[WatchProtocol.account] = account }
        try? session.updateApplicationContext(context)
    }

    // MARK: WCSessionDelegate

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in self.send() }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}

    nonisolated func sessionDidDeactivate(_ session: WCSession) {
        // Another watch was paired with this iPhone.
        session.activate()
    }

    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.send() }
    }

    /// A recording from the watch. The file is deleted when this returns, so
    /// it's moved into the queue's folder first.
    nonisolated func session(_ session: WCSession, didReceive file: WCSessionFile) {
        let metadata = file.metadata ?? [:]
        guard let id = (metadata[WatchProtocol.clipId] as? String).flatMap(UUID.init(uuidString:)),
            let sessionId = (metadata[WatchProtocol.sessionId] as? String).flatMap(UUID.init(uuidString:)),
            let startedAt = metadata[WatchProtocol.startedAt] as? Double,
            let duration = metadata[WatchProtocol.duration] as? Double
        else { return }
        let destination = Recordings.fileURL(for: id)
        try? FileManager.default.removeItem(at: destination)
        guard (try? FileManager.default.moveItem(at: file.fileURL, to: destination)) != nil else { return }
        Task { @MainActor in
            self.recordings.add(
                id: id, sessionId: sessionId, startedAt: Date(timeIntervalSince1970: startedAt), duration: duration,
                source: .watch)
        }
    }
}
