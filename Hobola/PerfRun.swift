#if DEBUG
    import AVFoundation
    import AppKit
    import CoreAudio
    import SwiftUI
    import Foundation

    /// Scripted steps for timing the app, run with `HangWatch` on:
    ///
    ///     HOBOLA_DATA_DIR=<copy> HOBOLA_HANGS=1 HOBOLA_HANG_LOG=<file>
    ///     HOBOLA_AUDIO_FILE=<speech> HOBOLA_SCENARIOS=all Hobola
    ///
    /// Each step sets `HangWatch.label`, so stalls are counted against what was
    /// happening, and the run quits after writing the totals. `HOBOLA_SCENARIOS`
    /// is `all` or a comma list of step names. `HOBOLA_LIVE_MINUTES` sets how
    /// long live speech runs (4 by default), `HOBOLA_LANGUAGE_MINUTES` how
    /// long language passes run back to back (one pass by default), and
    /// `HOBOLA_IPHONE_CLIP` the recording the iPhone step imports (two
    /// minutes of the speech file by default).
    @MainActor
    enum PerfRun {
        private static let environment = ProcessInfo.processInfo.environment

        static func start(_ model: AppModel) {
            guard let list = environment["HOBOLA_SCENARIOS"] else { return }
            let all = [
                "window-reopen", "pages", "big-note", "scroll-transcript", "select-text", "search", "menu-panel",
                "live", "speakers", "segmentation", "language-pass", "sync", "find-transcript", "move-conversation",
                "panel-controls", "settings", "device-list", "call",
                "iphone-recording", "forget", "sleep-wake", "mic-switch",
            ]
            let names = list == "all" ? all : list.split(separator: ",").map(String.init)
            Task { await run(names, model: model) }
        }

        private static func log(_ text: String) {
            DebugRun.log(text)
            HangWatch.mark(text)
        }

        private static func pause(_ seconds: Double) async {
            try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
        }

        /// Waits until `condition` holds, up to `timeout` seconds.
        private static func wait(_ timeout: Double, _ condition: () -> Bool) async -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() > deadline { return false }
                await pause(0.1)
            }
            return true
        }

        private static var navigation: Navigation? { MainWindowController.shared.debugNavigation }
        private static var window: NSWindow? { MainWindowController.shared.debugWindow }

        private static func run(_ names: [String], model: AppModel) async {
            let launched = Date()
            HangWatch.label = "launch"
            _ = await wait(180) { !model.segments.isEmpty }
            // The first library is built when the window next draws.
            await pause(3)
            log("launch: data loaded after \(Int(Date().timeIntervalSince(launched) * 1000)) ms")
            if DebugRun.isQuiet {
                // An agent moves the window to its own display, then writes
                // "go" to HOBOLA_LABEL_FILE.
                if HangWatch.label != "go" {
                    HangWatch.label = "await-display"
                    _ = await wait(900) { HangWatch.label == "go" }
                }
                log("display: main window at \(window.map { NSStringFromRect($0.frame) } ?? "nothing")")
            }
            if !DebugRun.isOffline {
                HangWatch.label = "models-load"
                let listening = await wait(600) {
                    model.status == .listening || model.status == .hearingSpeech || model.isOnCall
                }
                log("models-load: listening=\(listening) after \(Int(Date().timeIntervalSince(launched))) s")
                // The conversation speaker model loads next, then recent calls
                // are labelled again once.
                HangWatch.label = "speaker-model+call-relabel"
                let loaded = await wait(600) { model.canRecheckSpeakers }
                await pause(30)
                log("speaker-model+call-relabel: loaded=\(loaded) after \(Int(Date().timeIntervalSince(launched))) s")
            }
            for name in names {
                log("begin \(name)")
                HangWatch.label = name
                let started = Date()
                await scenario(name, model: model)
                log("end \(name) after \(Int(Date().timeIntervalSince(started))) s")
                HangWatch.label = "between"
                await pause(2)
            }
            HangWatch.label = "done"
            HangWatch.writeSummary()
            await pause(0.5)
            exit(0)
        }

        private static func scenario(_ name: String, model: AppModel) async {
            switch name {
            case "window-reopen": await windowReopen(model)
            case "pages": await pages(model)
            case "big-note": await bigNote(model)
            case "scroll-transcript": await scrollTranscript(model)
            case "select-text": await selectText(model)
            case "search": await search(model)
            case "menu-panel": await menuPanel(model)
            case "live": await live(model)
            case "speakers": await speakers(model)
            case "segmentation": await segmentation(model)
            case "language-pass": await languagePass(model)
            case "sync": await sync(model)
            case "find-transcript": await findTranscript(model)
            case "move-conversation": await moveConversation(model)
            case "panel-controls": await panelControls(model)
            case "settings": await settings(model)
            case "mic-switch": await micSwitch(model)
            case "device-list": await deviceList(model)
            case "sleep-wake": await sleepWake(model)
            case "call": await call(model)
            case "iphone-recording": await iphoneRecording(model)
            case "forget": await forget(model)
            case "idle": await pause(Double(environment["HOBOLA_IDLE_SECONDS"] ?? "60") ?? 60)
            case "recheck": await recheck(model)
            case "memory": await memory(model)
            case "real-panel": await realPanel(model)
            case "real-call": await realCall(model)
            default: log("unknown scenario \(name)")
            }
        }

        // MARK: - Window and pages

        private static func windowReopen(_ model: AppModel) async {
            for _ in 0..<2 {
                window?.close()
                await pause(1.5)
                MainWindowController.shared.show(model)
                await pause(3)
            }
        }

        private static func pages(_ model: AppModel) async {
            guard let navigation else { return }
            var stops: [Route] = [.home, .space, .people, .home]
            if let person = model.activeSpeakers.first(where: { !$0.isMe && $0.number != nil }) {
                stops.insert(.person(person.id), at: 3)
            }
            for _ in 0..<2 {
                for route in stops {
                    navigation.select(route)
                    await pause(1.5)
                }
            }
        }

        /// Counted without copying the lines, so choosing a note costs the run nothing.
        private static func lineCount(_ thread: Library.Thread) -> Int {
            thread.conversations.reduce(0) { $0 + $1.lines.count }
        }

        private static func longestThread(_ threads: [Library.Thread]) -> Library.Thread? {
            threads.map { ($0, lineCount($0)) }.max { $0.1 < $1.1 }?.0
        }

        private static func bigNote(_ model: AppModel) async {
            guard let navigation else { return }
            let threads = model.library.threads.filter { !$0.isUnsorted }
            guard let longest = longestThread(threads) else { return }
            log("big-note: \(lineCount(longest)) lines, \(longest.conversations.count) conversations")
            navigation.select(.home)
            await pause(1.5)
            navigation.push(.note(longest.id))
            await pause(3)
            // Then the newest few, one after another.
            for thread in threads.prefix(6) {
                navigation.select(.note(thread.id))
                await pause(1.5)
            }
            navigation.select(.note(longest.id))
            await pause(2)
        }

        // MARK: - Scrolling and selecting

        private static func allViews<T: NSView>(_ type: T.Type, in view: NSView?) -> [T] {
            guard let view else { return [] }
            var found: [T] = []
            if let match = view as? T { found.append(match) }
            for subview in view.subviews { found += allViews(type, in: subview) }
            return found
        }

        /// Scrolls like a mouse wheel: `count` notches of `pixels` each, 60 a second.
        private static func wheel(_ scrollView: NSScrollView, pixels: Int32, count: Int) async {
            for _ in 0..<count {
                guard
                    let cgEvent = CGEvent(
                        scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: pixels, wheel2: 0,
                        wheel3: 0),
                    let event = NSEvent(cgEvent: cgEvent)
                else { return }
                scrollView.scrollWheel(with: event)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }

        private static func scrollTranscript(_ model: AppModel) async {
            guard let navigation else { return }
            let threads = model.library.threads.filter { !$0.isUnsorted }
            guard let longest = longestThread(threads) else { return }
            navigation.select(.note(longest.id))
            await pause(3)
            // The transcript is the narrow pane on the right.
            let panes = allViews(NSScrollView.self, in: window?.contentView)
                .filter { $0.frame.width < 450 && $0.frame.width > 300 }
            guard let pane = panes.max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) })
            else {
                log("scroll-transcript: no transcript pane among \(allViews(NSScrollView.self, in: window?.contentView).map(\.frame))")
                return
            }
            log("scroll-transcript: content \(Int(pane.documentView?.frame.height ?? 0)) pt, at \(Int(pane.documentVisibleRect.minY))")
            await wheel(pane, pixels: 120, count: 240)
            log("scroll-transcript: scrolled to \(Int(pane.documentVisibleRect.minY)), content \(Int(pane.documentView?.frame.height ?? 0)) pt")
            await wheel(pane, pixels: -120, count: 240)
            log("scroll-transcript: scrolled back to \(Int(pane.documentVisibleRect.minY))")
            // And the note page beside it.
            if let page = allViews(NSScrollView.self, in: window?.contentView).filter({ $0.frame.width >= 450 }).first {
                await wheel(page, pixels: -80, count: 60)
                await wheel(page, pixels: 80, count: 60)
            }
        }

        /// Selects more and more of each text view, as dragging over it does.
        private static func dragSelect(_ textView: NSTextView, steps: Int) async {
            let length = (textView.string as NSString).length
            guard length > 0 else { return }
            for step in 1...steps {
                textView.setSelectedRange(NSRange(location: 0, length: length * step / steps))
                try? await Task.sleep(for: .milliseconds(30))
            }
            textView.setSelectedRange(NSRange(location: 0, length: 0))
        }

        private static func selectText(_ model: AppModel) async {
            guard let navigation else { return }
            let threads = model.library.threads.filter { !$0.isUnsorted && $0.parts.last?.note != nil }
            guard let longest = threads.max(by: { ($0.parts.last?.note?.body.count ?? 0) < ($1.parts.last?.note?.body.count ?? 0) })
            else { return }
            navigation.select(.note(longest.id))
            await pause(3)
            for textView in allViews(NSTextView.self, in: window?.contentView) {
                await dragSelect(textView, steps: 60)
            }
        }

        // MARK: - Search

        /// Types into ⌘K one letter at a time, the way the palette is used.
        private static func typeText(_ text: String, into palette: Palette) async {
            for character in text {
                palette.text.append(character)
                try? await Task.sleep(for: .milliseconds(140))
            }
        }

        private static func search(_ model: AppModel) async {
            guard let navigation else { return }
            navigation.select(.home)
            await pause(1)
            let palette = model.palette
            palette.openRoot()
            await pause(1)
            for word in ["meeting", "the", "deck", "zqx"] {
                await typeText(word, into: palette)
                await pause(1.5)
                while !palette.text.isEmpty {
                    palette.text.removeLast()
                    try? await Task.sleep(for: .milliseconds(90))
                }
                await pause(1)
            }
            palette.close()
        }

        /// What Hobola lets go of in the background: a shut palette's search
        /// index and a shut window's views. Run with HOBOLA_RELEASE_AFTER=5.
        private static func memory(_ model: AppModel) async {
            func footprint() -> String {
                var info = task_vm_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
                _ = withUnsafeMutablePointer(to: &info) {
                    $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                    }
                }
                return "footprint=\(info.phys_footprint / 1_048_576) MB"
            }
            let wait = Double(environment["HOBOLA_RELEASE_AFTER"] ?? "5") ?? 5
            log("memory: start \(footprint())")
            await search(model)
            log("memory: palette shut indexed=\(model.palette.search.source != nil) \(footprint())")
            await pause(wait + 3)
            log("memory: palette waited indexed=\(model.palette.search.source != nil) \(footprint())")
            navigation?.select(.people)
            await pause(2)
            window?.close()
            await pause(wait + 3)
            log("memory: window waited window=\(window != nil) \(footprint())")
            MainWindowController.shared.show(model)
            await pause(3)
            log(
                "memory: reopened window=\(window != nil) visible=\(window?.isVisible == true) "
                    + "content=\(window?.contentView != nil) route=\(navigation.map { String(describing: $0.current) } ?? "-") \(footprint())")
            await search(model)
            log("memory: searched again indexed=\(model.palette.search.source != nil) \(footprint())")
        }

        // MARK: - Menu bar

        /// The menu bar panel's content, opened in the window that stands in
        /// for the panel in quiet runs, the way the panel builds it each time
        /// it opens.
        private static func openPanel(_ model: AppModel) -> NSWindow? {
            guard let window = MainWindowController.shared.debugPreview(model) else { return nil }
            window.contentViewController = NSHostingController(rootView: MenuContentView(model: model))
            window.setContentSize(NSSize(width: 410, height: 450))
            return window
        }

        private static func closePanel(_ model: AppModel) {
            MainWindowController.shared.debugPreview(model)?.contentViewController = NSViewController()
        }

        private static func menuPanel(_ model: AppModel) async {
            closePanel(model)
            await pause(2)
            for _ in 0..<3 {
                guard let panel = openPanel(model) else {
                    log("menu-panel: no panel window")
                    return
                }
                await pause(3)
                for scrollView in allViews(NSScrollView.self, in: panel.contentView) {
                    await wheel(scrollView, pixels: 100, count: 90)
                    await wheel(scrollView, pixels: -100, count: 90)
                }
                for textView in allViews(NSTextView.self, in: panel.contentView) {
                    await dragSelect(textView, steps: 40)
                }
                await pause(4)
                closePanel(model)
                await pause(2)
            }
            _ = openPanel(model)
        }

        // MARK: - Live speech

        private static func live(_ model: AppModel) async {
            guard let navigation else { return }
            let minutes = Double(environment["HOBOLA_LIVE_MINUTES"] ?? "4") ?? 4
            let lines = model.segments.count
            log("live: start, \(usage(model))")
            HangWatch.label = "live-home"
            navigation.select(.home)
            await pauseLogging(minutes * 60 / 2, model)
            HangWatch.label = "live-note"
            if let live = model.library.live ?? model.library.threads.first {
                navigation.select(.note(live.id))
            }
            await pauseLogging(minutes * 60 / 2, model)
            log("live: \(model.segments.count - lines) new lines, \(usage(model))")
        }

        /// Waits, logging usage once a minute.
        private static func pauseLogging(_ seconds: Double, _ model: AppModel) async {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                await pause(min(60, end.timeIntervalSinceNow))
                log("usage: \(HangWatch.label) \(usage(model))")
            }
        }

        // MARK: - Speakers

        private static func speakers(_ model: AppModel) async {
            let people = model.activeSpeakers.filter { !$0.isMe && $0.number != nil && !$0.isProvisional }
            guard people.count >= 3 else {
                log("speakers: only \(people.count) people")
                return
            }
            // Most heard first.
            let stats = model.library.people
            let ranked = people.sorted { (stats[$0.id]?.seconds ?? 0) > (stats[$1.id]?.seconds ?? 0) }
            let big = ranked[0]
            let small = ranked[ranked.count - 1]
            let other = ranked[ranked.count / 2]
            HangWatch.label = "speakers-rename"
            model.rename(big.id, to: (big.name ?? "Someone") + " Perf")
            await pause(4)
            HangWatch.label = "speakers-merge"
            model.merge(small.id, into: other.id)
            await pause(6)
            HangWatch.label = "speakers-assign"
            let line = model.library.threads.lazy.flatMap(\.conversations).lazy.flatMap(\.lines).first { $0.speaker?.id == big.id }
            if let line {
                model.assign(segmentId: line.segmentId, turnIndex: line.turnIndex, to: other.id)
            }
            await pause(5)
            HangWatch.label = "speakers-discard"
            model.setDiscarded(other.id, true)
            await pause(4)
            model.setDiscarded(other.id, false)
            await pause(4)
        }

        // MARK: - Agents finishing

        /// Writes what the segmenter and note writer would: a new topic for
        /// the lines not sorted yet, with a note, and one older note rewritten.
        /// Then reloads the way the agents' loop does when they finish.
        private static func segmentation(_ model: AppModel) async {
            let unsorted = model.segments.filter { model.topicAssignments[$0.id] == nil }.map(\.id)
            await Task.detached {
                let topicsURL = TopicStore.fileURL
                let notesURL = NoteStore.fileURL
                guard let raw = try? Data(contentsOf: topicsURL),
                    var topics = try? TopicStore.decoder.decode(TopicStore.Stored.self, from: raw),
                    let rawNotes = try? Data(contentsOf: notesURL),
                    var notes = try? TopicStore.decoder.decode(NoteStore.Stored.self, from: rawNotes),
                    let last = topics.topics.last
                else { return }
                let id = topics.nextTopicId
                topics.nextTopicId += 1
                var topic = last
                topic = Topic(
                    id: id, title: "Perf test topic", description: "Made by a test run.", continues: nil,
                    isClosed: true, firstLineAt: last.lastLineAt, lastLineAt: Date(), createdAt: Date(),
                    updatedAt: Date(), callId: nil)
                topics.topics.append(topic)
                for segment in unsorted {
                    topics.assignments[segment.uuidString] = TopicAssignment(kind: .topic, topic: id, note: nil)
                }
                notes.notes.append(
                    Note(topicId: id, title: "Perf test note", body: "### Summary\n- A test note.", writtenAt: Date()))
                if let index = notes.notes.indices.first {
                    notes.notes[index].body += "\n- Rewritten by a test run."
                    notes.notes[index].writtenAt = Date()
                }
                try? TopicStore.encoder.encode(topics).write(to: topicsURL, options: .atomic)
                try? TopicStore.encoder.encode(notes).write(to: notesURL, options: .atomic)
            }.value
            log("segmentation: filed \(unsorted.count) unsorted lines")
            HangWatch.label = "segmentation-reload"
            await model.reloadNotes()
            await pause(5)
            // And the real loop, whose agents fail at once in test runs.
            HangWatch.label = "segmentation-loop"
            model.checkForNotesNow()
            await pause(15)
        }

        private static func languagePass(_ model: AppModel) async {
            let started = Date()
            let minutes = Double(environment["HOBOLA_LANGUAGE_MINUTES"] ?? "0") ?? 0
            let checked = { model.segments.filter { $0.language != nil }.count }
            let before = checked()
            var passes = 0
            repeat {
                await model.debugRunLanguagePass()
                passes += 1
                log("language-pass: pass \(passes) done, \(checked() - before) lines checked so far, \(usage(model))")
            } while Date().timeIntervalSince(started) < minutes * 60
            log("language-pass: \(passes) passes, \(checked() - before) lines checked in \(Int(Date().timeIntervalSince(started))) s")
            await pause(3)
        }

        // MARK: - Recheck

        /// Settings' Recheck: speakers again across every recording, with
        /// Settings showing its progress.
        private static func recheck(_ model: AppModel) async {
            guard let navigation else { return }
            navigation.openSettings(.speakers)
            await pause(2)
            let started = Date()
            model.recheckSpeakers()
            guard await wait(10, { model.speakerRecheckProgress != nil }) else {
                log("recheck: didn't start")
                return
            }
            var lastLog = Date()
            while model.speakerRecheckProgress != nil {
                await pause(1)
                if Date().timeIntervalSince(lastLog) >= 60, let progress = model.speakerRecheckProgress {
                    log("recheck: \(progress.done) of \(progress.total) conversations, \(usage(model))")
                    lastLog = Date()
                }
                if Date().timeIntervalSince(started) > 4 * 3600 {
                    log("recheck: still running after 4 hours")
                    return
                }
            }
            log("recheck: \(model.speakerRecheckSummary ?? "done") in \(Int(Date().timeIntervalSince(started))) s")
            await pause(10)
            navigation.select(.home)
            await pause(3)
        }

        // MARK: - A real call

        /// A real process on a call, found by the real call detection: the
        /// fake call app in HOBOLA_FAKECALL holds the built-in microphone and
        /// plays near-silence to the built-in speakers. It's started from
        /// here, so it shares this app's microphone permission and nothing
        /// asks for anything. Its bundle ID has to be in
        /// `extraCallAppBundleIDs`. The first call ends with the app quitting
        /// and the second with it killed mid-call. Before that, Helium's tabs
        /// are read through Accessibility the way call detection reads a
        /// browser's, off the main thread, and only counted.
        private static func realCall(_ model: AppModel) async {
            log("real-call: system audio recording \(SystemAudioPermission.status())")
            if let helium = NSRunningApplication.runningApplications(withBundleIdentifier: "net.imput.helium").first {
                let pid = helium.processIdentifier
                HangWatch.label = "real-call-tabs"
                for _ in 0..<5 {
                    let (count, ms) = await Task.detached {
                        let started = Date()
                        let tabs = BrowserTabs.tabs(pid: pid)
                        return (tabs.count, Int(Date().timeIntervalSince(started) * 1000))
                    }.value
                    log("real-call: read \(count) Helium tabs in \(ms) ms")
                    await pause(2)
                }
            }
            guard let path = environment["HOBOLA_FAKECALL"] else {
                log("real-call: no HOBOLA_FAKECALL")
                return
            }
            for (round, signal) in [(1, SIGTERM), (2, SIGKILL)] {
                HangWatch.label = "real-call-\(round)-start"
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["--seconds", "0"]
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                do {
                    try process.run()
                } catch {
                    log("real-call: couldn't start the fake call: \(error)")
                    return
                }
                let started = Date()
                let detected = await wait(60) { model.isOnCall }
                log("real-call: round \(round) on a call=\(detected) after \(Int(Date().timeIntervalSince(started))) s, \(usage(model))")
                HangWatch.label = "real-call-\(round)-on"
                await pause(60)
                HangWatch.label = "real-call-\(round)-\(signal == SIGKILL ? "killed" : "quit")"
                kill(process.processIdentifier, signal)
                let ended = await wait(90) { !model.isOnCall }
                log("real-call: round \(round) ended=\(ended) \(Int(Date().timeIntervalSince(started))) s after it began, \(usage(model))")
                await pause(20)
            }
        }

        // MARK: - The real menu bar panel

        /// Waits while an agent opens and closes the real menu bar panel from
        /// its own display (HOBOLA_MENU_ICON=1 puts the icon in), then writes
        /// "panel-done" to the label file.
        private static func realPanel(_ model: AppModel) async {
            log("real-panel: waiting, \(usage(model))")
            _ = await wait(900) { HangWatch.label == "panel-done" }
            HangWatch.label = "real-panel"
            log("real-panel: opened and closed, \(usage(model))")
        }

        // MARK: - Usage

        /// The main thread's CPU time so far, in seconds. Called on the main thread.
        private static func mainThreadSeconds() -> Double {
            var info = thread_basic_info()
            var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
            let thread = mach_thread_self()
            defer { mach_port_deallocate(mach_task_self_, thread) }
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
                }
            }
            guard result == KERN_SUCCESS else { return 0 }
            return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1_000_000
                + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1_000_000
        }

        /// Memory as Activity Monitor counts it.
        private static func footprintMB() -> Int {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let result = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_048_576) : 0
        }

        private static func usage(_ model: AppModel) -> String {
            "lines=\(model.segments.count) mainCPU=\(Int(mainThreadSeconds() * 1000))ms footprint=\(footprintMB())MB "
                + "panelBody=\(DebugCounters.panelBodies) panelText=\(DebugCounters.panelTextUpdates)"
        }

        // MARK: - Sharing

        private static func sync(_ model: AppModel) async {
            guard model.sharing.isSignedIn else {
                log("sync: not signed in")
                return
            }
            for round in 0..<2 {
                let started = Date()
                await model.sharing.sync()
                log("sync \(round): took \(Int(Date().timeIntervalSince(started) * 1000)) ms, error \(model.sharing.lastError ?? "none")")
                await pause(2)
            }
            // A rename changes every note that person is in, so they're all sent again.
            HangWatch.label = "sync-after-rename"
            let stats = model.library.people
            if let person = model.activeSpeakers.filter({ !$0.isMe && $0.number != nil })
                .max(by: { (stats[$0.id]?.notes ?? 0) < (stats[$1.id]?.notes ?? 0) })
            {
                model.rename(person.id, to: (person.name ?? "Someone") + " Synced")
                await pause(3)
                let started = Date()
                await model.sharing.sync()
                log("sync after rename: took \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            }
            await pause(2)
        }

        // MARK: - Find in the transcript

        /// The transcript's find field in the note with the most lines: a
        /// common seven-letter word from it typed one key at a time, then ten
        /// steps through what it found.
        private static func findTranscript(_ model: AppModel) async {
            // Lines are counted once per note: `lines` gathers them each time.
            guard let navigation,
                let thread = model.library.threads.filter({ !$0.isUnsorted }).map({ ($0, $0.lines.count) })
                    .max(by: { $0.1 < $1.1 })?.0
            else { return }
            navigation.select(.note(thread.id))
            await pause(3)
            guard let find = navigation.find else {
                log("find-transcript: no find on the note page")
                return
            }
            var counts: [String: Int] = [:]
            for line in thread.lines {
                for word in line.text.lowercased().split(whereSeparator: { !$0.isLetter }) where word.count == 7 {
                    counts[String(word), default: 0] += 1
                }
            }
            let word = counts.max(by: { $0.value < $1.value })?.key ?? "meeting"
            log("find-transcript: \(thread.lines.count) lines, typing \"\(word)\"")
            find.open()
            await pause(1)
            for character in word {
                find.query.append(character)
                try? await Task.sleep(for: .milliseconds(140))
            }
            await pause(1)
            log("find-transcript: \(find.count ?? "nothing")")
            for _ in 0..<10 {
                find.step(1)
                try? await Task.sleep(for: .milliseconds(300))
            }
            find.close()
            await pause(2)
        }

        // MARK: - Moving a conversation

        /// Moves a conversation the way the note's Move menu does: the oldest
        /// one of the biggest note that has more than one, into the biggest
        /// other note.
        /// Then a note with one conversation, published to a space first, has
        /// that conversation moved away, so it's left empty and taken down.
        private static func moveConversation(_ model: AppModel) async {
            guard let navigation else { return }
            func movable(_ conversation: Library.Conversation) -> Bool {
                !conversation.isLive && conversation.lines.allSatisfy { model.topicAssignments[$0.segmentId] != nil }
            }
            // Lines are counted once per note: `lines` gathers them each time.
            let notes = model.library.threads.filter { !$0.isUnsorted }.map { ($0, $0.lines.count) }
                .sorted { $0.1 > $1.1 }.map(\.0)
            guard let big = notes.first(where: { $0.conversations.filter(movable).count >= 2 }),
                let conversation = big.conversations.first(where: movable),
                let next = notes.first(where: { $0.id != big.id })
            else {
                log("move-conversation: nothing to move")
                return
            }
            navigation.select(.note(big.id))
            await pause(3)
            HangWatch.label = "move-conversation-big"
            log("move-conversation: \(conversation.lines.count) lines from a note of \(big.lines.count) into one of \(next.lines.count)")
            let moved = await model.move(Set(conversation.lines.map(\.segmentId)), to: next.id)
            log("move-conversation: moved into \(moved.map(String.init) ?? "nothing")")
            await pause(5)

            // A note left empty by the move, published so it has to come down.
            guard
                let single = model.library.threads.first(where: {
                    !$0.isUnsorted && $0.conversations.count == 1 && $0.id != big.id && $0.id != next.id
                        && movable($0.conversations[0])
                }),
                let space = model.sharing.me?.spaces.first
            else {
                log("move-conversation: no one-conversation note or no space")
                return
            }
            HangWatch.label = "move-conversation-publish"
            await model.sharing.move(single, to: space.id, folderId: nil)
            log("move-conversation: published note \(single.id): \(model.sharing.published[single.id] != nil)")
            navigation.select(.note(single.id))
            await pause(3)
            HangWatch.label = "move-conversation-empty"
            let ids = Set(single.conversations[0].lines.map(\.segmentId))
            _ = await model.move(ids, to: next.id)
            // As the Move menu does once its note is gone.
            await pause(1)
            if model.library.thread(single.id) == nil { navigation.leave(.note(single.id)) }
            await pause(4)
            log(
                "move-conversation: emptied note gone=\(model.library.thread(single.id) == nil), "
                    + "unpublished=\(model.sharing.published[single.id] == nil)")
        }

        // MARK: - The panel's own controls

        /// The menu bar panel's controls, pressed the way a click does,
        /// through accessibility: Pause, which asks for how long, then
        /// 30 Minutes; Resume; and a clip played while recording, stopped
        /// from a line's menu.
        private static func panelControls(_ model: AppModel) async {
            guard let panel = openPanel(model) else {
                log("panel-controls: no panel window")
                return
            }
            panel.makeKeyAndOrderFront(nil)
            await pause(3)
            HangWatch.label = "panel-pause-menu"
            let pressedPause = press(help: "Pause", in: panel.contentView)
            await pause(1.5)
            HangWatch.label = "panel-pause"
            let menu = NSApp.windows.first { $0 is NSPanel && $0.isVisible && $0 !== panel }
            let pressedLength = press(label: PauseLength.halfHour.title, in: menu?.contentView)
            if !pressedLength { model.pause(for: .halfHour) }
            await pause(4)
            log("panel-controls: pause pressed=\(pressedPause), 30 minutes pressed=\(pressedLength), paused=\(model.isUserPaused)")
            HangWatch.label = "panel-resume"
            let pressedResume = press(help: "Resume", in: panel.contentView)
            if !pressedResume { model.resume() }
            _ = await wait(30) { model.status == .listening || model.status == .hearingSpeech }
            await pause(3)
            log("panel-controls: resume pressed=\(pressedResume), \(model.status)")

            HangWatch.label = "panel-stop-clip"
            guard let segment = model.segments.last(where: { $0.end.timeIntervalSince($0.start) > 3 && $0.track == nil }) else {
                log("panel-controls: no line to play")
                return
            }
            let line = TranscriptLine(segmentId: segment.id, turnIndex: 0, time: segment.start, speaker: nil, text: segment.text)
            model.play(segment.id, turnIndex: 0)
            await pause(1)
            let lineMenu = Hobola.lineMenu(line: line, model: model, editSpeaker: {})
            if let index = lineMenu.items.firstIndex(where: { $0.title == "Stop Clip" }) {
                lineMenu.performActionForItem(at: index)
                log("panel-controls: stopped the clip from the line's menu")
            } else {
                model.stopClip()
                log("panel-controls: no Stop Clip in the line's menu; stopped directly")
            }
            await pause(3)
            closePanel(model)
            await pause(1)
        }

        /// Presses the first element whose help or label matches, as
        /// VoiceOver would. False when there's none. SwiftUI's elements
        /// aren't all views, so they're asked through Objective-C.
        private static func press(help: String? = nil, label: String? = nil, in view: NSView?) -> Bool {
            func search(_ element: AnyObject, depth: Int) -> Bool {
                guard depth < 40 else { return false }
                let matches =
                    (help != nil && element.accessibilityHelp?() == help)
                    || (label != nil && (element.accessibilityLabel?() == label || element.accessibilityTitle?() == label))
                if matches, element.accessibilityPerformPress?() == true { return true }
                for child in element.accessibilityChildren?() ?? [] {
                    if search(child as AnyObject, depth: depth + 1) { return true }
                }
                return false
            }
            guard let view else { return false }
            return search(view, depth: 0)
        }

        // MARK: - Settings

        private static func settings(_ model: AppModel) async {
            guard let navigation else { return }
            for _ in 0..<2 {
                for section in SettingsSection.allCases {
                    navigation.openSettings(section)
                    await pause(1.5)
                }
            }
            navigation.select(.home)
            await pause(1)
        }

        // MARK: - Devices and power

        /// A second microphone: a private device made of the built-in one,
        /// which comes and goes as plugging one in does. A Mac with no
        /// built-in microphone, such as a Mac mini, uses its first input that
        /// isn't an aggregate, such as BlackHole.
        private static func makeMicrophone(_ name: String) -> (AudioObjectID, String)? {
            let inputs = InputDevice.all()
            guard
                let builtIn = inputs.first(where: { $0.transport == kAudioDeviceTransportTypeBuiltIn })
                    ?? inputs.first(where: { $0.transport != kAudioDeviceTransportTypeAggregate })
            else {
                return nil
            }
            log("mic-switch: second microphone made from \(builtIn.name)")
            let uid = "dev.moulik.hobola.perf.\(UUID().uuidString)"
            let description: [String: Any] = [
                kAudioAggregateDeviceNameKey: name,
                kAudioAggregateDeviceUIDKey: uid,
                kAudioAggregateDeviceIsPrivateKey: 1,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: builtIn.uid]],
                kAudioAggregateDeviceMainSubDeviceKey: builtIn.uid,
            ]
            var device = AudioObjectID(0)
            guard AudioHardwareCreateAggregateDevice(description as CFDictionary, &device) == noErr else { return nil }
            return (device, uid)
        }

        private static func micSwitch(_ model: AppModel) async {
            guard let (device, uid) = makeMicrophone("Hobola Perf Mic") else {
                log("mic-switch: couldn't make a second microphone")
                return
            }
            await pause(3)
            log("mic-switch: \(model.inputDevices.map(\.name))")
            HangWatch.label = "mic-switch-choose"
            for _ in 0..<2 {
                model.chooseInputDevice(uid)
                await pause(5)
                model.chooseInputDevice(nil)
                await pause(5)
            }
            // The chosen microphone goes away while it's recording.
            HangWatch.label = "mic-switch-unplug"
            model.chooseInputDevice(uid)
            await pause(5)
            AudioHardwareDestroyAggregateDevice(device)
            await pause(8)
            model.chooseInputDevice(nil)
            await pause(4)
        }

        private static func call(_ model: AppModel) async {
            for _ in 0..<2 {
                HangWatch.label = "call-start"
                model.debugCall(true)
                await pause(20)
                HangWatch.label = "call-end"
                model.debugCall(false)
                await pause(20)
            }
        }

        /// Transcribes two minutes of the speech file as if the iPhone had
        /// recorded it an hour ago.
        private static func iphoneRecording(_ model: AppModel) async {
            if let path = environment["HOBOLA_IPHONE_CLIP"] {
                let url = URL(fileURLWithPath: path)
                let duration = (try? AVAudioFile(forReading: url)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? 0
                let started = Date()
                log("iphone-recording: importing \(Int(duration / 60)) min, \(usage(model))")
                let added = try? await model.transcribeRecording(
                    at: url, id: "perf-\(UUID().uuidString)", startedAt: Date().addingTimeInterval(-duration - 900),
                    duration: duration)
                log("iphone-recording: added \(added ?? -1) lines in \(Int(Date().timeIntervalSince(started))) s, \(usage(model))")
                await pause(10)
                return
            }
            guard let samples = DebugAudioFeed.samples else { return }
            let clip = Array(samples.prefix(Int(AudioCapture.sampleRate) * 120))
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("hobola-perf-iphone.wav")
            do {
                let format = AVAudioFormat(standardFormatWithSampleRate: AudioCapture.sampleRate, channels: 1)!
                let file = try AVAudioFile(forWriting: url, settings: format.settings)
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(clip.count))!
                clip.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: clip.count) }
                buffer.frameLength = AVAudioFrameCount(clip.count)
                try file.write(from: buffer)
            } catch {
                log("iphone-recording: couldn't write the clip: \(error)")
                return
            }
            let started = Date()
            let added = try? await model.transcribeRecording(
                at: url, id: "perf-\(UUID().uuidString)", startedAt: Date().addingTimeInterval(-3600), duration: 120)
            log("iphone-recording: added \(added ?? -1) lines in \(Int(Date().timeIntervalSince(started))) s")
            await pause(3)
        }

        private static func forget(_ model: AppModel) async {
            model.forget(last: 120)
            await pause(8)
        }

        /// Adds and removes a private aggregate device, which tells every app
        /// the device list changed, as plugging in a microphone does.
        private static func deviceList(_ model: AppModel) async {
            for round in 0..<4 {
                let description: [String: Any] = [
                    kAudioAggregateDeviceNameKey: "Hobola Perf \(round)",
                    kAudioAggregateDeviceUIDKey: "dev.moulik.hobola.perf.\(UUID().uuidString)",
                    kAudioAggregateDeviceIsPrivateKey: 1,
                ]
                var device = AudioObjectID(0)
                let status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &device)
                guard status == noErr else {
                    log("device-list: couldn't make a device: \(status)")
                    return
                }
                await pause(3)
                AudioHardwareDestroyAggregateDevice(device)
                await pause(3)
            }
        }

        private static func sleepWake(_ model: AppModel) async {
            let center = NSWorkspace.shared.notificationCenter
            for _ in 0..<2 {
                center.post(name: NSWorkspace.willSleepNotification, object: nil)
                await pause(3)
                center.post(name: NSWorkspace.didWakeNotification, object: nil)
                await pause(6)
            }
        }
    }
#endif
