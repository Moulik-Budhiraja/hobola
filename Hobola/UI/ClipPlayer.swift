import AVFoundation

/// Plays part of a saved utterance's audio.
@MainActor
final class ClipPlayer {
    private var player: AVAudioPlayer?
    private var stopTask: Task<Void, Never>?

    func play(_ url: URL, from start: TimeInterval, to end: TimeInterval?) {
        stopTask?.cancel()
        player?.stop()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { return }
        player.currentTime = max(start - 0.1, 0)
        player.play()
        self.player = player
        if let end {
            let length = end - start + 0.2
            stopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(length))
                guard !Task.isCancelled else { return }
                self?.player?.stop()
            }
        }
    }
}
