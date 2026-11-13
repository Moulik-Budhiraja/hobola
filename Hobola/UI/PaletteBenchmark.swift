#if DEBUG
    import AppKit
    import Foundation

    /// `HOBOLA_BENCH=palette`: times ⌘K against the budgets in
    /// design/command-palette.md and quits, with a non-zero status when a
    /// budget is missed. Run it offline on a copy of real data:
    ///
    ///     HOBOLA_DATA_DIR=<copy> HOBOLA_OFFLINE=1 HOBOLA_ROUTE=home HOBOLA_BENCH=palette Hobola
    ///
    /// It opens the palette twelve times, types a fixed list of queries one
    /// letter at a time, and moves the selection down each list. A time
    /// "to the frame" runs from the change until the main thread has laid
    /// out and committed what changed and is idle again.
    @MainActor
    enum PaletteBenchmark {
        static let queries = ["pricing", "jeffrey", "launch", "deck", "what we said", "44"]

        static func runIfAsked(_ model: AppModel) async {
            guard ProcessInfo.processInfo.environment["HOBOLA_BENCH"] == "palette" else { return }
            while model.segments.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            try? await Task.sleep(for: .seconds(2))
            let palette = model.palette

            var opens: [Double] = []
            for _ in 0..<12 {
                let started = DispatchTime.now()
                palette.openRoot()
                await frame()
                opens.append(ms(since: started))
                // The index is built after the first frame; let it finish.
                try? await Task.sleep(for: .milliseconds(300))
                palette.close()
                await frame()
                try? await Task.sleep(for: .milliseconds(50))
            }

            var instant: [Double] = []
            var typed: [Double] = []
            var slowOne: [Double] = []
            var slowMore: [Double] = []
            var preview: [Double] = []
            palette.openRoot()
            await frame()
            try? await Task.sleep(for: .milliseconds(300))
            for query in queries {
                for end in 1...query.count {
                    let prefix = String(query.prefix(end))
                    let started = DispatchTime.now()
                    palette.text = prefix
                    instant.append(ms(since: started))
                    await frame()
                    typed.append(ms(since: started))
                    let waiting = DispatchTime.now()
                    while palette.list.slowQuery != palette.list.text, ms(since: waiting) < 1000 {
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                    let slow = palette.search.lastDuration * 1000
                    if prefix.trimmingCharacters(in: .whitespaces).count == 1 { slowOne.append(slow) } else { slowMore.append(slow) }
                    await frame()
                }
                for _ in 0..<8 {
                    let started = DispatchTime.now()
                    palette.move(1)
                    await frame()
                    preview.append(ms(since: started))
                }
                palette.text = ""
                await frame()
            }
            palette.close()

            var failed = false
            /// The median is held to the budget. With no budget, the times are only printed.
            func report(_ name: String, _ values: [Double], budget: Double?) {
                let sorted = values.sorted()
                let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
                let worst = sorted.last ?? 0
                let passes = budget.map { median <= $0 } ?? true
                if !passes { failed = true }
                let verdict = budget.map { String(format: "budget %.0f ms: %@", $0, passes ? "ok" : "OVER") } ?? "no budget"
                print(String(format: "%@: median %.1f ms, worst %.1f ms, %d runs, %@", name, median, worst, values.count, verdict))
            }
            report("open, first", [opens[0]], budget: 50)
            report("open, warm", Array(opens.dropFirst()), budget: 16)
            report("instant tier, per keystroke", instant, budget: 4)
            report("keystroke to the frame", typed, budget: nil)
            report("slow tier, one letter", slowOne, budget: 33)
            report("slow tier, two letters or more", slowMore, budget: 16)
            report("preview after the selection moves", preview, budget: 16)
            exit(failed ? 1 : 0)
        }

        private static func ms(since start: DispatchTime) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
        }

        /// Waits until this turn of the run loop has done everything it was
        /// going to: SwiftUI's update, layout, and handing the frame over.
        private static func frame() async {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                let observer = CFRunLoopObserverCreateWithHandler(
                    nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
                ) { _, _ in done.resume() }
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
                CFRunLoopWakeUp(CFRunLoopGetMain())
            }
        }
    }
#endif
