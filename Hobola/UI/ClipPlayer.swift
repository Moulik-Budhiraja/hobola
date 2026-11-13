import AVFoundation
import Observation

/// Plays part of a saved utterance's audio, and says what is playing.
@MainActor
@Observable
final class ClipPlayer {
    struct Clip: Equatable {
        let segmentId: UUID
        let turnIndex: Int
        let start: TimeInterval
        let end: TimeInterval
    }

    /// What is playing now. Nil when nothing is.
    private(set) var clip: Clip?

    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var stopTask: Task<Void, Never>?

    func play(_ url: URL, segmentId: UUID, turnIndex: Int, from start: TimeInterval, to end: TimeInterval?) {
        stop()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        player.currentTime = max(start - 0.1, 0)
        player.play()
        self.player = player
        clip = Clip(segmentId: segmentId, turnIndex: turnIndex, start: start, end: min(end ?? player.duration, player.duration))
        scheduleStop()
    }

    func stop() {
        stopTask?.cancel()
        player?.stop()
        player = nil
        clip = nil
    }

    func isPlaying(_ segmentId: UUID, _ turnIndex: Int) -> Bool {
        clip?.segmentId == segmentId && clip?.turnIndex == turnIndex
    }

    /// Jumps within the clip, staying inside it.
    func skip(_ seconds: TimeInterval) {
        guard let player, let clip else { return }
        player.currentTime = min(max(player.currentTime + seconds, clip.start), max(clip.end - 0.05, clip.start))
        scheduleStop()
    }

    /// How far through the clip playback is, 0 to 1.
    var progress: Double {
        guard let player, let clip, clip.end > clip.start else { return 0 }
        return min(max((player.currentTime - clip.start) / (clip.end - clip.start), 0), 1)
    }

    private func scheduleStop() {
        stopTask?.cancel()
        guard let player, let clip else { return }
        let length = max(clip.end - player.currentTime, 0) + 0.2
        stopTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(length))
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }
}
