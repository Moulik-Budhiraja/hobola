#if DEBUG
    import AppKit
    import FluidAudio
    import Foundation

    /// Switches for test runs of a debug build.
    ///
    /// `HOBOLA_OFFLINE=1` (or `HOBOLA_NO_CAPTURE=1`) shows the saved data in `HOBOLA_DATA_DIR` without
    /// listening, loading models, running the agents, talking to the notes
    /// server or touching the `hobola` command, so a test run can sit beside
    /// the installed app. `HOBOLA_HANGS=1` logs every time the main thread
    /// is busy for 100 ms or more, with its stack (see `HangWatch`).
    /// `HOBOLA_TOUR=1` walks through the main window's pages and quits, for
    /// timing them. With `HOBOLA_OFFLINE=1` and saved lines in
    /// `HOBOLA_DATA_DIR`, `HOBOLA_FEED=1` pretends someone talks every three
    /// seconds, for timing what live speech costs:
    /// `HOBOLA_DATA_DIR=<copy> HOBOLA_OFFLINE=1 HOBOLA_HANGS=1 HOBOLA_FEED=1 Hobola`.
    ///
    /// An offline run's status follows what would pause it, so pausing and
    /// resuming there change what the menu bar and the sidebar say, without
    /// saving the pause. `HOBOLA_PAUSED` starts it paused: `1` until resumed,
    /// `30m`, `1h` or `tomorrow` for a while, `locked` or `asleep`.
    /// `HOBOLA_CALL=Zoom` pretends a call on that app is being recorded, and
    /// `HOBOLA_CALL_STOPPED=1` that the owner then stopped recording it.
    /// In any debug run, `HOBOLA_BATTERY=15` pretends the Mac is on battery
    /// at 15%, and `HOBOLA_BATTERY=15+` that it's plugged in.
    ///
    /// Without `HOBOLA_OFFLINE`, a run on `HOBOLA_DATA_DIR` listens and runs
    /// the models as usual but still leaves the `hobola` command alone.
    /// `HOBOLA_AUDIO_FILE=<file>` makes the microphone hear that file instead,
    /// at its own pace and over and over, and `HOBOLA_SCENARIOS` runs the
    /// scripted steps in `PerfRun`.
    ///
    /// With `HOBOLA_OFFLINE=1` and a `HOBOLA_DATA_DIR`, speakers can be named,
    /// merged and discarded in the copy. `HOBOLA_MENUS=1` gives a
    /// `HOBOLA_ROUTE` window its menu bar, for trying menu shortcuts.
    /// `HOBOLA_NOW=2026-11-12T18:00:00Z` is the time the palette's "Not named
    /// yet" rows count a day back from, for a copy of data that has aged.
    /// `HOBOLA_PALETTE=<words>` opens ⌘K with them typed, and
    /// `HOBOLA_BENCH=palette` times it and quits (see `PaletteBenchmark`).
    /// `HOBOLA_DARK=1` shows a `HOBOLA_ROUTE` window in dark mode whatever
    /// the system is in, as `HOBOLA_LIGHT=1` does for light. `HOBOLA_KEYS=<file>`
    /// plays key presses written to that file (see `DebugKeys`).
    enum DebugRun {
        private static let environment = ProcessInfo.processInfo.environment

        static let isOffline = environment["HOBOLA_OFFLINE"] == "1" || environment["HOBOLA_NO_CAPTURE"] == "1"
        static let isTour = environment["HOBOLA_TOUR"] == "1"
        /// Running on a copy of the data rather than the real thing.
        static let usesTestData = environment["HOBOLA_DATA_DIR"] != nil
        /// `HOBOLA_QUIET=1`: never take focus, add a menu bar icon or show a
        /// window on the owner's screens. Windows open off screen, for an
        /// agent's private display to take.
        static let isQuiet = environment["HOBOLA_QUIET"] == "1"
        /// `HOBOLA_RELEASE_AFTER=<seconds>`: how soon a shut window lets go of
        /// its views and a shut palette of its search index, in place of ten minutes.
        static let releaseAfter = environment["HOBOLA_RELEASE_AFTER"].flatMap(Double.init).map { Duration.seconds($0) }
        static let now = environment["HOBOLA_NOW"].flatMap { ISO8601DateFormatter().date(from: $0) }

        static func log(_ message: String) {
            FileHandle.standardError.write(Data("[debug] \(message)\n".utf8))
        }

        /// `HOBOLA_MENU_ICON=1`: put the menu bar icon in even in a quiet
        /// run, for opening the real panel from an agent's display.
        static let showsMenuIcon = environment["HOBOLA_MENU_ICON"] == "1"

        /// What the next stall is blamed on.
        static var step: String {
            get { HangWatch.label }
            set { HangWatch.label = newValue }
        }
    }

    /// How often the menu bar panel's views did work, to show whether a
    /// closed panel keeps redrawing. Only touched on the main thread.
    @MainActor
    enum DebugCounters {
        static var panelBodies = 0
        static var panelTextUpdates = 0
    }

    /// Plays an audio file into capture in place of the microphone, at the
    /// pace it was recorded, from a thread of its own.
    final class DebugAudioFeed: @unchecked Sendable {
        /// The file, as 16 kHz mono, read once.
        static let samples: [Float]? = {
            guard let path = ProcessInfo.processInfo.environment["HOBOLA_AUDIO_FILE"] else { return nil }
            do {
                return try AudioConverter().resampleAudioFile(URL(fileURLWithPath: path))
            } catch {
                DebugRun.log("couldn't read HOBOLA_AUDIO_FILE: \(error)")
                return nil
            }
        }()

        /// Where the file is up to, kept across restarts of capture so the
        /// same words aren't heard again after switching microphones.
        nonisolated(unsafe) private static var position = 0
        private static let positionLock = NSLock()

        private let samples: [Float]
        private let chunkSize: Int
        private let continuation: AsyncStream<[Float]>.Continuation
        private let lock = NSLock()
        private var stopped = false

        init(samples: [Float], chunkSize: Int, continuation: AsyncStream<[Float]>.Continuation) {
            self.samples = samples
            self.chunkSize = chunkSize
            self.continuation = continuation
        }

        func start() {
            let thread = Thread { [self] in run() }
            thread.name = "DebugAudioFeed"
            thread.qualityOfService = .userInitiated
            thread.start()
        }

        func stop() {
            lock.lock()
            stopped = true
            lock.unlock()
            continuation.finish()
        }

        private func run() {
            let seconds = Double(chunkSize) / AudioCapture.sampleRate
            var due = DispatchTime.now().uptimeNanoseconds
            while true {
                lock.lock()
                let isStopped = stopped
                lock.unlock()
                if isStopped { return }
                // Each chunk's range is taken whole under one lock that all
                // feeds share, since a new microphone's feed can start while
                // the old one is still stopping.
                let start = Self.positionLock.withLock {
                    let start = Self.position
                    Self.position = (start + chunkSize) % samples.count
                    return start
                }
                var chunk = [Float](repeating: 0, count: chunkSize)
                for index in 0..<chunkSize {
                    chunk[index] = samples[(start + index) % samples.count]
                }
                continuation.yield(chunk)
                due += UInt64(seconds * 1_000_000_000)
                let now = DispatchTime.now().uptimeNanoseconds
                if due > now { Thread.sleep(forTimeInterval: Double(due - now) / 1_000_000_000) }
            }
        }
    }
#endif
