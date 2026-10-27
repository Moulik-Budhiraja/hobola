import Foundation
import Observation
import WatchConnectivity

/// What the watch recorded, on its way to the iPhone. The iPhone app takes
/// each file into its own upload queue, so the home Mac gets it the same way
/// whichever one recorded it. Files keep going after the app closes, and the
/// watch deletes each one once the iPhone has it.
@MainActor
@Observable
final class Recordings {
    /// Files the iPhone doesn't have yet.
    private(set) var clips: [WatchClip] = []

    @ObservationIgnored private lazy var link = PhoneLink(
        onActivate: { [weak self] in
            Task { @MainActor in self?.sendWaiting() }
        },
        onFinish: { [weak self] id, sent in
            Task { @MainActor in self?.finished(id, sent: sent) }
        })

    static let folderURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = support.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static let indexURL = folderURL.appendingPathComponent("index.json")

    static func fileURL(for id: UUID) -> URL {
        folderURL.appendingPathComponent("\(id.uuidString.lowercased()).m4a")
    }

    init() {
        if let data = try? Data(contentsOf: Self.indexURL),
            let saved = try? JSONDecoder().decode([WatchClip].self, from: data)
        {
            clips = saved
        }
        link.activate()
    }

    private func save() {
        try? JSONEncoder().encode(clips).write(to: Self.indexURL, options: .atomic)
    }

    /// A finished file from the recorder.
    func add(id: UUID, sessionId: UUID, startedAt: Date, duration: TimeInterval) {
        let url = Self.fileURL(for: id)
        guard duration >= 1, FileManager.default.fileExists(atPath: url.path) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        clips.append(WatchClip(id: id, sessionId: sessionId, startedAt: startedAt, duration: duration))
        save()
        sendWaiting()
    }

    /// Hands the iPhone every file it doesn't have and isn't getting now.
    /// They wait on the watch until the iPhone is in reach.
    func sendWaiting() {
        guard link.isActivated else { return }
        let sending = link.sending
        for clip in clips where !sending.contains(clip.id) {
            link.send(clip, file: Self.fileURL(for: clip.id))
        }
    }

    private func finished(_ id: UUID, sent: Bool) {
        // A failed one goes again the next time the app opens or records.
        guard sent else { return }
        clips.removeAll { $0.id == id }
        save()
        try? FileManager.default.removeItem(at: Self.fileURL(for: id))
    }
}

/// The watch's side of WatchConnectivity. The clip rides along as the
/// transfer's metadata.
final class PhoneLink: NSObject, WCSessionDelegate, @unchecked Sendable {
    private let onActivate: @Sendable () -> Void
    private let onFinish: @Sendable (UUID, Bool) -> Void

    init(onActivate: @escaping @Sendable () -> Void, onFinish: @escaping @Sendable (UUID, Bool) -> Void) {
        self.onActivate = onActivate
        self.onFinish = onFinish
        super.init()
    }

    func activate() {
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    var isActivated: Bool { WCSession.default.activationState == .activated }

    /// The clips on their way now.
    var sending: Set<UUID> {
        Set(WCSession.default.outstandingFileTransfers.compactMap { WatchClip(metadata: $0.file.metadata)?.id })
    }

    func send(_ clip: WatchClip, file: URL) {
        WCSession.default.transferFile(file, metadata: clip.metadata)
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        if state == .activated { onActivate() }
    }

    func session(_ session: WCSession, didFinish transfer: WCSessionFileTransfer, error: Error?) {
        guard let id = WatchClip(metadata: transfer.file.metadata)?.id else { return }
        onFinish(id, error == nil)
    }
}
