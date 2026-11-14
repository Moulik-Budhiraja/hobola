#if DEBUG
    import AppKit
    import Foundation

    /// Switches for test runs of a debug build.
    ///
    /// `HOBOLA_OFFLINE=1` (or `HOBOLA_NO_CAPTURE=1`) shows the saved data in `HOBOLA_DATA_DIR` without
    /// listening, loading models, running the agents, talking to the notes
    /// server or touching the `hobola` command, so a test run can sit beside
    /// the installed app. `HOBOLA_HANGS=1` prints every time the main thread
    /// is busy for longer than 30 ms. `HOBOLA_TOUR=1` walks through the main
    /// window's pages and quits, for timing them. With `HOBOLA_OFFLINE=1`
    /// and saved lines in `HOBOLA_DATA_DIR`, `HOBOLA_FEED=1` pretends someone
    /// talks every three seconds, for timing what live speech costs:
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
        static let now = environment["HOBOLA_NOW"].flatMap { ISO8601DateFormatter().date(from: $0) }

        static func log(_ message: String) {
            FileHandle.standardError.write(Data("[debug] \(message)\n".utf8))
        }

        /// What the next stall is blamed on.
        nonisolated(unsafe) static var step = "launch"

        /// Pings the main thread every 5 ms from a background thread and
        /// prints how long it took to answer when that's over 30 ms.
        static func watchForHangs() {
            guard environment["HOBOLA_HANGS"] == "1" else { return }
            let thread = Thread {
                while true {
                    let sent = DispatchTime.now()
                    let answered = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { answered.signal() }
                    answered.wait()
                    let ms = Double(DispatchTime.now().uptimeNanoseconds - sent.uptimeNanoseconds) / 1_000_000
                    if ms > 30 { log("stall \(Int(ms)) ms during \(step)") }
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            thread.qualityOfService = .userInteractive
            thread.start()
        }
    }
#endif
