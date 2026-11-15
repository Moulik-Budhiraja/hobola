import Darwin
import Foundation

/// Watches the main thread from a background thread and logs every stall of
/// 100 ms or more, with where the main thread was while it stalled.
///
/// `HOBOLA_HANGS=1` turns it on in any build. Stalls go to standard error and,
/// with `HOBOLA_HANG_LOG=<file>`, to that file too. A ping is sent to the main
/// queue every 10 ms. While one is waiting, the main thread's stack is read
/// every 5 ms, and a stall is reported with its heaviest stack, the way
/// Instruments shows one, plus the app's own functions it spent most time in.
/// `label` names what was going on, for the summary.
enum HangWatch {
    /// What the next stall is blamed on. Set on the main thread and read by
    /// the watcher's thread, so it is kept behind a lock.
    static var label: String {
        get { labelLock.withLock { storedLabel } }
        set { labelLock.withLock { storedLabel = newValue } }
    }
    private static let labelLock = NSLock()
    nonisolated(unsafe) private static var storedLabel = "launch"

    static let isOn = ProcessInfo.processInfo.environment["HOBOLA_HANGS"] == "1"

    /// Stalls this long or longer are logged with a stack.
    static let threshold: Double = 100

    /// Must be called on the main thread.
    static func start() {
        guard isOn, Thread.isMainThread, watcher == nil else { return }
        let watcher = Watcher(mainThread: mach_thread_self())
        self.watcher = watcher
        let thread = Thread { watcher.run() }
        thread.name = "HangWatch"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Writes the per-label totals, for the end of a run.
    static func writeSummary() {
        watcher?.writeSummary()
    }

    /// Marks how long a piece of main-thread work took, when it took 10 ms or more.
    static func markIfSlow(_ name: String, since start: UInt64) {
        guard isOn else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        if ms >= 10 { mark("\(name) \(Int(ms)) ms") }
    }

    /// Marks a moment in the log, such as a scenario starting.
    static func mark(_ text: String) {
        watcher?.write("MARK\t\(String(format: "%.3f", Date().timeIntervalSince1970))\t\(text)\n")
    }

    nonisolated(unsafe) private static var watcher: Watcher?

    private final class Watcher: @unchecked Sendable {
        let mainThread: thread_act_t
        let stackLow: UInt
        let stackHigh: UInt
        static let maxSamples = 4000
        static let maxDepth = 192
        /// Frames for every sample, filled while the main thread is suspended,
        /// so nothing is allocated then: it could hold the allocator's lock.
        let frames = UnsafeMutablePointer<UInt>.allocate(capacity: maxSamples * maxDepth)
        let depths = UnsafeMutablePointer<Int>.allocate(capacity: maxSamples)
        var sampleCount = 0
        let log: FileHandle?
        let lock = NSLock()

        struct Totals {
            var stalls = 0
            var totalMs = 0.0
            var maxMs = 0.0
            /// Stalls from 30 ms up to the threshold, counted but not logged.
            var small = 0
        }
        var totals: [String: Totals] = [:]
        var order: [String] = []

        /// Made on the main thread, so `pthread_self()` is the main thread.
        init(mainThread: thread_act_t) {
            self.mainThread = mainThread
            let main = pthread_self()
            let high = UInt(bitPattern: pthread_get_stackaddr_np(main))
            stackHigh = high
            stackLow = high - UInt(pthread_get_stacksize_np(main))
            if let path = ProcessInfo.processInfo.environment["HOBOLA_HANG_LOG"] {
                FileManager.default.createFile(atPath: path, contents: nil)
                log = FileHandle(forWritingAtPath: path)
            } else {
                log = nil
            }
        }

        func write(_ text: String) {
            lock.lock()
            defer { lock.unlock() }
            let data = Data(text.utf8)
            FileHandle.standardError.write(data)
            log?.write(data)
        }

        /// `HOBOLA_LABEL_FILE`: a file whose text sets the label, so steps
        /// driven from outside the app can be told apart in the log.
        let labelFile = ProcessInfo.processInfo.environment["HOBOLA_LABEL_FILE"]
        var labelChecked = DispatchTime.now().uptimeNanoseconds
        var labelStamp: Date?

        private func readLabelFile() {
            guard let labelFile, DispatchTime.now().uptimeNanoseconds - labelChecked > 100_000_000 else { return }
            labelChecked = DispatchTime.now().uptimeNanoseconds
            let modified = (try? FileManager.default.attributesOfItem(atPath: labelFile))?[.modificationDate] as? Date
            guard let modified, modified != labelStamp,
                let text = try? String(contentsOfFile: labelFile, encoding: .utf8)
            else { return }
            labelStamp = modified
            let label = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, label != HangWatch.label else { return }
            HangWatch.label = label
            write("MARK\t\(String(format: "%.3f", Date().timeIntervalSince1970))\tlabel \(label)\n")
        }

        func run() {
            while true {
                readLabelFile()
                let label = HangWatch.label
                let sent = DispatchTime.now().uptimeNanoseconds
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                sampleCount = 0
                // A main thread that never comes back, such as a deadlock,
                // is reported while it lasts, every 10 seconds.
                var nextOngoing = 10_000.0
                while answered.wait(timeout: .now() + .milliseconds(5)) == .timedOut {
                    let waited = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
                    if waited >= 15 { sample() }
                    if waited >= nextOngoing {
                        write(
                            "STALL-ONGOING\t\(Int(waited))\t\(label)\t\(String(format: "%.3f", Date().timeIntervalSince1970))\t\(sampleCount) samples\n"
                                + report() + "\n")
                        nextOngoing += 10_000
                    }
                }
                let ms = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
                // A stall that started under one label and ended under another
                // is blamed on where it started.
                if ms >= 30 { record(ms: ms, label: label) }
                Thread.sleep(forTimeInterval: 0.01)
            }
        }

        /// Reads the main thread's stack by walking frame pointers.
        private func sample() {
            guard sampleCount < Self.maxSamples else { return }
            let base = frames + sampleCount * Self.maxDepth
            var depth = 0
            guard thread_suspend(mainThread) == KERN_SUCCESS else { return }
            var state = arm_thread_state64_t()
            var count = mach_msg_type_number_t(
                MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &state) { pointer in
                pointer.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                    thread_get_state(mainThread, ARM_THREAD_STATE64, $0, &count)
                }
            }
            if result == KERN_SUCCESS {
                base[0] = Self.strip(UInt(state.__pc))
                depth = 1
                let lr = Self.strip(UInt(state.__lr))
                var fp = UInt(state.__fp)
                var first = true
                while depth < Self.maxDepth, fp >= stackLow, fp + 16 <= stackHigh, fp & 7 == 0 {
                    let next = UnsafePointer<UInt>(bitPattern: fp)!.pointee
                    let returnAddress = Self.strip(UnsafePointer<UInt>(bitPattern: fp + 8)!.pointee)
                    // A function that hasn't pushed its frame yet returns to lr.
                    if first, returnAddress != lr, lr != 0 {
                        base[depth] = lr
                        depth += 1
                    }
                    first = false
                    if returnAddress == 0 { break }
                    base[depth] = returnAddress
                    depth += 1
                    if next <= fp { break }
                    fp = next
                }
            }
            thread_resume(mainThread)
            depths[sampleCount] = depth
            sampleCount += 1
        }

        /// Takes off pointer authentication bits.
        private static func strip(_ address: UInt) -> UInt { address & 0x0000_007F_FFFF_FFFF }

        private func record(ms: Double, label: String) {
            lock.lock()
            if totals[label] == nil { order.append(label) }
            var entry = totals[label] ?? Totals()
            if ms >= HangWatch.threshold {
                entry.stalls += 1
                entry.totalMs += ms
                entry.maxMs = max(entry.maxMs, ms)
            } else {
                entry.small += 1
            }
            totals[label] = entry
            lock.unlock()
            guard ms >= HangWatch.threshold else { return }
            var text = "STALL\t\(Int(ms))\t\(label)\t\(String(format: "%.3f", Date().timeIntervalSince1970))\t\(sampleCount) samples\n"
            text += report()
            write(text + "\n")
        }

        /// The heaviest path through the samples, root first, then the app's
        /// own functions by how many samples they were in.
        private func report() -> String {
            guard sampleCount > 0 else { return "  (no samples)\n" }
            var stacks: [[UInt]] = []
            for index in 0..<sampleCount {
                let base = frames + index * Self.maxDepth
                // Root first.
                stacks.append((0..<depths[index]).reversed().map { base[$0] })
            }
            var names: [UInt: String] = [:]
            func name(_ address: UInt) -> String {
                if let known = names[address] { return known }
                let found = Symbols.name(address)
                names[address] = found
                return found
            }
            // Heaviest path: at each depth, follow the function most samples go through.
            var text = "  heaviest stack (samples, root first):\n"
            var group = stacks
            var level = 0
            var lastPrinted = ""
            var printed = 0
            while !group.isEmpty, printed < 45 {
                var counts: [String: [[UInt]]] = [:]
                for stack in group where stack.count > level {
                    counts[name(stack[level]), default: []].append(stack)
                }
                guard let (top, members) = counts.max(by: { $0.value.count < $1.value.count }) else { break }
                if top != lastPrinted, !Symbols.isNoise(top) {
                    text += "    \(members.count)\t\(top)\n"
                    printed += 1
                }
                lastPrinted = top
                group = members
                level += 1
            }
            // The app's functions by inclusive samples.
            var inclusive: [String: Int] = [:]
            for stack in stacks {
                var seen: Set<String> = []
                for address in stack {
                    let symbol = name(address)
                    guard symbol.hasPrefix("Hobola`"), seen.insert(symbol).inserted else { continue }
                    inclusive[symbol, default: 0] += 1
                }
            }
            // Where the time was spent: the innermost frames.
            var leaves: [String: Int] = [:]
            for stack in stacks {
                guard let leaf = stack.last else { continue }
                leaves[name(leaf), default: 0] += 1
            }
            text += "  innermost frames:\n"
            for (symbol, count) in leaves.sorted(by: { $0.value > $1.value }).prefix(6) {
                text += "    \(count)\t\(symbol)\n"
            }
            let top = inclusive.sorted { $0.value > $1.value }.prefix(14)
            if !top.isEmpty {
                text += "  app functions (samples of \(sampleCount)):\n"
                for (symbol, count) in top { text += "    \(count)\t\(symbol)\n" }
            }
            return text
        }

        func writeSummary() {
            lock.lock()
            var text = "SUMMARY\tlabel\tstalls>=100ms\ttotal ms\tmax ms\tstalls 30-100ms\n"
            for label in order {
                let entry = totals[label]!
                text += "SUMMARY\t\(label)\t\(entry.stalls)\t\(Int(entry.totalMs))\t\(Int(entry.maxMs))\t\(entry.small)\n"
            }
            lock.unlock()
            write(text)
        }
    }

    /// Names for code addresses, demangled.
    private enum Symbols {
        typealias Demangle = @convention(c) (
            UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32
        ) -> UnsafeMutablePointer<CChar>?

        static let demangle: Demangle? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle") else { return nil }
            return unsafeBitCast(symbol, to: Demangle.self)
        }()

        static func name(_ address: UInt) -> String {
            var info = Dl_info()
            guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0 else {
                return String(format: "0x%lx", address)
            }
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            guard let raw = info.dli_sname else {
                let offset = address - UInt(bitPattern: info.dli_fbase)
                return "\(image)`+0x\(String(offset, radix: 16))"
            }
            var symbol = String(cString: raw)
            if let demangle, let output = demangle(raw, strlen(raw), nil, nil, 0) {
                symbol = String(cString: output)
                free(output)
            }
            // Drop argument labels' types, which make Swift names unreadable.
            if symbol.count > 220 { symbol = String(symbol.prefix(220)) + "…" }
            return "\(image)`\(symbol)"
        }

        /// Run loop and dispatch frames every stall goes through.
        static func isNoise(_ name: String) -> Bool {
            let noise = [
                "`start", "NSApplicationMain", "-[NSApplication run]", "nextEventMatchingMask", "_DPSNextEvent",
                "BlockUntilNextEventMatchingListInMode", "ReceiveNextEventCommon", "RunCurrentEventLoopInMode",
                "_CFRunLoopRunSpecific", "__CFRunLoopRun", "App.main()", "runApp", "static Entry.main", "Hobola`main",
            ]
            return noise.contains { name.contains($0) }
        }
    }
}
