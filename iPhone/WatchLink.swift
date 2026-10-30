import Foundation
import WatchConnectivity

/// The iPhone's side of WatchConnectivity: takes each file the watch
/// recorded into the upload queue, as if the iPhone had recorded it.
final class WatchLink: NSObject, WCSessionDelegate, @unchecked Sendable {
    private let onClip: @Sendable (WatchClip) -> Void

    init(onClip: @escaping @Sendable (WatchClip) -> Void) {
        self.onClip = onClip
        super.init()
        guard WCSession.isSupported() else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        guard let clip = WatchClip(metadata: file.metadata) else { return }
        // The file is deleted once this returns. One already here came
        // before and is still waiting to upload.
        do {
            try FileManager.default.moveItem(at: file.fileURL, to: Recordings.fileURL(for: clip.id))
        } catch {
            return
        }
        onClip(clip)
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {}
    func sessionDidBecomeInactive(_ session: WCSession) {}
    /// After switching watches, so the new one can send too.
    func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}
