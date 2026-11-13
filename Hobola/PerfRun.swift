#if DEBUG
    import AppKit
    import CoreAudio
    import Foundation

    /// Scripted steps for timing the app, run with `HangWatch` on:
    ///
    ///     HOBOLA_DATA_DIR=<copy> HOBOLA_HANGS=1 HOBOLA_HANG_LOG=<file>
    ///     HOBOLA_AUDIO_FILE=<speech> HOBOLA_SCENARIOS=all Hobola
    ///
    /// Each step sets `HangWatch.label`, so stalls are counted against what was
    /// happening, and the run quits after writing the totals. `HOBOLA_SCENARIOS`
    /// is `all` or a comma list of step names. `HOBOLA_LIVE_MINUTES` sets how
    /// long live speech runs (4 by default).
    @MainActor
    enum PerfRun {
        private static let environment = ProcessInfo.processInfo.environment

        static func start(_ model: AppModel) {
            guard let list = environment["HOBOLA_SCENARIOS"] else { return }
            let all = [
                "window-reopen", "pages", "big-note", "scroll-transcript", "select-text", "search", "menu-panel",
                "live", "speakers", "segmentation", "language-pass", "sync", "settings", "mic-switch",
                "device-list", "sleep-wake",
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
            case "settings": await settings(model)
            case "mic-switch": await micSwitch(model)
            case "device-list": await deviceList(model)
            case "sleep-wake": await sleepWake(model)
            case "idle": await pause(Double(environment["HOBOLA_IDLE_SECONDS"] ?? "60") ?? 60)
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

        private static func bigNote(_ model: AppModel) async {
            guard let navigation else { return }
            let threads = model.library.threads.filter { !$0.isUnsorted }
            guard let longest = threads.max(by: { $0.lines.count < $1.lines.count }) else { return }
            log("big-note: \(longest.lines.count) lines, \(longest.conversations.count) conversations")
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
            guard let longest = threads.max(by: { $0.lines.count < $1.lines.count }) else { return }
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

        private static func typeText(_ text: String, into navigation: Navigation) async {
            for character in text {
                navigation.query.append(character)
                try? await Task.sleep(for: .milliseconds(140))
            }
        }

        private static func search(_ model: AppModel) async {
            guard let navigation else { return }
            navigation.select(.home)
            await pause(1)
            for word in ["meeting", "the", "deck", "zqx"] {
                await typeText(word, into: navigation)
                await pause(1.5)
                while !navigation.query.isEmpty {
                    navigation.query.removeLast()
                    try? await Task.sleep(for: .milliseconds(90))
                }
                await pause(1)
            }
        }

        // MARK: - Menu bar

        /// Clicks Hobola's menu bar icon.
        private static func clickStatusItem() -> Bool {
            for window in NSApp.windows where String(describing: Swift.type(of: window)).contains("StatusBarWindow") {
                if let button = allViews(NSStatusBarButton.self, in: window.contentView).first {
                    button.performClick(nil)
                    return true
                }
            }
            return false
        }

        private static func menuPanel(_ model: AppModel) async {
            for round in 0..<3 {
                guard clickStatusItem() else {
                    log("menu-panel: no status item")
                    return
                }
                await pause(2)
                let panel = NSApp.windows.first { window in
                    window.isVisible && window !== self.window && !String(describing: Swift.type(of: window)).contains("StatusBar")
                }
                if round == 0 { log("menu-panel: \(NSApp.windows.filter(\.isVisible).map { String(describing: Swift.type(of: $0)) })") }
                if let panel {
                    for scrollView in allViews(NSScrollView.self, in: panel.contentView) {
                        await wheel(scrollView, pixels: 100, count: 90)
                        await wheel(scrollView, pixels: -100, count: 90)
                    }
                    for textView in allViews(NSTextView.self, in: panel.contentView) {
                        await dragSelect(textView, steps: 40)
                    }
                }
                await pause(4)
                _ = clickStatusItem()
                await pause(2)
            }
        }

        // MARK: - Live speech

        private static func live(_ model: AppModel) async {
            guard let navigation else { return }
            let minutes = Double(environment["HOBOLA_LIVE_MINUTES"] ?? "4") ?? 4
            let lines = model.segments.count
            HangWatch.label = "live-home"
            navigation.select(.home)
            await pause(minutes * 60 / 2)
            HangWatch.label = "live-note"
            if let live = model.library.live ?? model.library.threads.first {
                navigation.select(.note(live.id))
            }
            await pause(minutes * 60 / 2)
            log("live: \(model.segments.count - lines) new lines")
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
            let line = model.library.threads.lazy.flatMap(\.lines).first { $0.speaker?.id == big.id }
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
            await model.debugRunLanguagePass()
            log("language-pass: took \(Int(Date().timeIntervalSince(started))) s")
            await pause(3)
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

        private static func micSwitch(_ model: AppModel) async {
            let devices = model.inputDevices
            log("mic-switch: \(devices.map(\.name))")
            for device in devices + devices {
                model.chooseInputDevice(device.uid)
                await pause(4)
            }
            model.chooseInputDevice(nil)
            await pause(4)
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
