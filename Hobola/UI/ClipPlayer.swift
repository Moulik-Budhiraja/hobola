import AVFoundation
import Observation

/// Plays part of a saved utterance's audio, one clip at a time: starting
/// another stops the first.
@MainActor
@Observable
final class ClipPlayer: NSObject, AVAudioPlayerDelegate {
    /// One transcript line's audio.
    struct Clip: Hashable {
        let segmentId: UUID
        let turnIndex: Int
    }

    /// The clip playing now.
    private(set) var playing: Clip?
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var stopTask: Task<Void, Never>?

    func play(_ clip: Clip, at url: URL, from start: TimeInterval, to end: TimeInterval?) {
        stop()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        player.delegate = self
        player.currentTime = max(start - 0.1, 0)
        player.play()
        self.player = player
        playing = clip
        if let end {
            let length = end - start + 0.2
            stopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(length))
                guard !Task.isCancelled else { return }
                self?.stop()
            }
        }
    }

    func stop() {
        stopTask?.cancel()
        stopTask = nil
        player?.stop()
        player = nil
        if playing != nil { playing = nil }
    }

    /// The audio ran out before the line's end, as at the end of an utterance.
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            if self.player.map(ObjectIdentifier.init) == finished { self.stop() }
        }
    }
}
