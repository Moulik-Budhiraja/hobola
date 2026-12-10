import AppKit
import CoreAudio
import Foundation
import os

/// Watches which processes use the microphone and reports calls starting,
/// changing app and ending. Core Audio tells it when the process list or a
/// process's input changes, so it does nothing between those.
///
/// Nothing here that can wait on another process runs on the main thread.
/// `Reader` keeps Core Audio's listeners and reads the process list on
/// queues of its own, and browsers' tabs are read on `tabQueue`. The main
/// thread only gets their results, and owns everything else here. Each list
/// is numbered in the order it was read, and a list is only used if its
/// number is higher than the one in use, so a read that finishes late never
/// replaces a newer one.
@MainActor
final class CallMonitor {
    /// Called with every start, change and end.
    var onEvent: ((CallDetection.Event) -> Void)?
    /// Called whenever processes come and go or start and stop using audio.
    var onProcessesChanged: (() -> Void)?

    private var detection = CallDetection()
    private(set) var processes: [AudioProcess] = []
    private let reader = Reader()
    private var running = false
    /// The newest list taken up, which may still be waiting for a browser's
    /// tabs, and its number. The poll's lists are compared with it.
    private var newest: (number: Int, processes: [AudioProcess]) = (0, [])
    /// The number of the list in `processes`.
    private var used = 0
    private var deadlineTask: Task<Void, Never>?
    private let ownPID = ProcessInfo.processInfo.processIdentifier
    private var lastApps: [CallApp] = []
    private var lastOnMic: [String] = []
    /// Set `HOBOLA_DEBUG_TABS=1` to log what detection sees.
    private static let debug = ProcessInfo.processInfo.environment["HOBOLA_DEBUG_TABS"] != nil
    /// What each confirmed app's call is called, by app ID. An app stays
    /// confirmed while it keeps the microphone, so switching tabs mid-call
    /// doesn't end the call.
    private var confirmed: [String: String] = [:]
    /// Apps using the microphone that aren't on a call, already logged.
    private var rejected: Set<String> = []
    /// Tabs change without Core Audio noticing, such as a Meet page that
    /// finishes loading after taking the microphone, so a browser holding the
    /// microphone off a meeting page is checked again twice a second.
    private var recheckTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    /// Where browsers' tabs are read. Each read asks the browser through
    /// Accessibility, and a busy browser can take seconds to answer.
    private static let tabQueue = DispatchQueue(label: "dev.moulik.hobola.calls.tabs", qos: .userInitiated)
    /// Tabs are read for one list at a time, so a browser that's slow to
    /// answer doesn't pile reads up behind it. A list that needs tabs while
    /// they're being read waits here, and a newer one takes its place, since
    /// only the newest matters.
    private var readingTabs = false
    private var waitingForTabs: Reader.Reading?

    var call: CallDetection.Call? { detection.call }

    func start() {
        guard !running else { return }
        running = true
        // Each list comes back to the main thread without the reader
        // waiting for it.
        reader.start { [weak self] reading in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.received(reading) }
            }
        }
        // Core Audio doesn't always say when a process starts using the
        // microphone, such as a browser's audio service that was already
        // playing. Poll only call-app processes that Core Audio already knows
        // about, and sleep longer when nothing is active (listeners wake us
        // immediately when new audio processes appear).
        pollTask = Task { [weak self] in
            var lastTick = Date()
            while !Task.isCancelled {
                let intervalMs = self?.pollIntervalMilliseconds() ?? 2000
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard let self else { return }
                let now = Date()
                if Self.debug, now.timeIntervalSince(lastTick) > Double(intervalMs) / 1000.0 + 0.2 {
                    print("Poll ran \(Int(now.timeIntervalSince(lastTick) * 1000)) ms after the last one")
                }
                lastTick = now
                self.reader.pollCallApps()
            }
        }
    }

    /// Adaptive poll cadence: fast while a call or call-app audio is active,
    /// slow while a call app sits idle, and very slow when none is present
    /// (Core Audio's process-list listener handles new processes immediately).
    private func pollIntervalMilliseconds() -> Int {
        if detection.call != nil || detection.nextDeadline != nil { return 500 }
        var hasCallApp = false
        for process in processes where process.pid != ownPID && process.callApp != nil {
            hasCallApp = true
            if process.isRunningInput || process.isRunningOutput { return 500 }
        }
        return hasCallApp ? 2000 : 10_000
    }

    func stop() {
        running = false
        reader.stop()
        waitingForTabs = nil
        deadlineTask?.cancel()
        pollTask?.cancel()
        recheckTask?.cancel()
    }

    /// Processes of the apps on the call, whose audio is the other side.
    func tapTargets(for call: CallDetection.Call) -> [AudioProcess] {
        CallDetection.tapTargets(processes, apps: call.activeApps, excludingPID: ownPID)
    }

    /// Processes to listen to ahead of a call (`CallDetection.leadTargets`).
    var leadTargets: [AudioProcess] {
        CallDetection.leadTargets(processes, excludingPID: ownPID)
    }

    /// What to call the call in notes: `Zoom`, or `Google Meet` for a
    /// browser on a Meet.
    func label(for call: CallDetection.Call) -> String {
        let names = call.apps.map { confirmed[$0.id] ?? $0.name }
        var unique: [String] = []
        for name in names where !unique.contains(name) { unique.append(name) }
        return unique.joined(separator: " and ")
    }

    /// A list from the reader. The poll's lists only matter when something
    /// changed since the newest one.
    private func received(_ reading: Reader.Reading) {
        guard running, reading.number > newest.number else { return }
        guard reading.force || reading.processes != newest.processes else { return }
        if Self.debug, !reading.force {
            print("Poll saw a change (read in \(Int(reading.duration * 1000)) ms)")
        }
        newest = (reading.number, reading.processes)
        consider(reading, tabs: [:])
    }

    /// Uses a list once every browser on the microphone that isn't confirmed
    /// yet has had its tabs read, so detection never counts a browser as off
    /// a call only because its tabs aren't in yet.
    ///
    /// Which browsers need their tabs depends on `confirmed`, which only
    /// changes when a list is used. A list used while these tabs were being
    /// read is newer, so this one is dropped on their return. The check is
    /// made again then anyway, and anything newly needed is read.
    private func consider(_ reading: Reader.Reading, tabs: [String: [MeetingPages.Tab]]) {
        // A newer list has been used since this one was read.
        guard running, reading.number > used else { return }
        let unread = CallDetection.appsOnCall(reading.processes, excludingPID: ownPID).filter {
            $0.check == .meetingPage && confirmed[$0.id] == nil && tabs[$0.id] == nil
        }
        guard unread.isEmpty else {
            guard !readingTabs else {
                if reading.number > waitingForTabs?.number ?? 0 { waitingForTabs = reading }
                return
            }
            readingTabs = true
            readTabs(of: unread, in: reading.processes) { [weak self] read in
                guard let self else { return }
                self.readingTabs = false
                // The list that was being read for goes first, so detection
                // moves on even while lists keep arriving.
                self.consider(reading, tabs: tabs.merging(read) { $1 })
                if let next = self.waitingForTabs {
                    self.waitingForTabs = nil
                    self.consider(next, tabs: [:])
                }
            }
            return
        }
        used = reading.number
        refresh(reading.processes, tabs: tabs)
    }

    private func refresh(_ current: [AudioProcess], tabs: [String: [MeetingPages.Tab]]) {
        processes = current
        let onMic = CallDetection.appsOnCall(processes, excludingPID: ownPID)
        if Self.debug, onMic.map(\.id) != lastOnMic {
            print("On the microphone: \(onMic.map(\.name))")
            lastOnMic = onMic.map(\.id)
        }
        let apps = confirmedApps(onMic, tabs: tabs)
        if apps != lastApps {
            print("Calls: \(apps.isEmpty ? "none" : apps.map { confirmed[$0.id] ?? $0.name }.joined(separator: ", "))")
            lastApps = apps
        }
        for event in detection.update(apps: apps, now: Date()) {
            onEvent?(event)
        }
        onProcessesChanged?()
        scheduleDeadline()
    }

    /// The apps on the microphone that are on a call. Each is confirmed
    /// once, then stays confirmed until it lets go of the microphone.
    /// `tabs` has the tabs of every browser here that isn't confirmed yet.
    private func confirmedApps(_ onMic: [CallApp], tabs: [String: [MeetingPages.Tab]]) -> [CallApp] {
        let ids = Set(onMic.map(\.id))
        confirmed = confirmed.filter { ids.contains($0.key) }
        rejected = rejected.intersection(ids)
        var waiting = false
        let apps = onMic.filter { app in
            if confirmed[app.id] != nil { return true }
            let label = CallDetection.confirm(app, processes: processes, excludingPID: ownPID) {
                tabs[app.id] ?? []
            }
            guard let label else {
                if app.check == .meetingPage { waiting = true }
                if rejected.insert(app.id).inserted {
                    print("\(app.name) is using the microphone but isn't on a call (\(Self.reason(app.check)))")
                }
                return false
            }
            confirmed[app.id] = label
            rejected.remove(app.id)
            print("\(app.name) is on a call: \(label)")
            return true
        }
        recheckTask?.cancel()
        recheckTask = nil
        if waiting {
            recheckTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { return }
                self?.reader.read(force: true)
            }
        }
        return apps
    }

    private static func reason(_ check: CallApp.Check) -> String {
        switch check {
        case .micAlone: ""
        case .twoWayAudio: "it isn't playing audio, as when recording a voice message"
        case .meetingPage:
            BrowserTabs.isTrusted ? "no meeting page is using it" : "Hobola needs Accessibility access to see its tabs"
        }
    }

    /// Reads the tabs of the browser behind each app's processes on
    /// `tabQueue`, then hands them to `then` on the main thread.
    private func readTabs(
        of apps: [CallApp], in processes: [AudioProcess], then: @escaping ([String: [MeetingPages.Tab]]) -> Void
    ) {
        let browsers = apps.map { app in
            (app.id, processes.filter { $0.callApp == app && $0.isRunningInput }.map(\.pid))
        }
        Self.tabQueue.async {
            var tabs: [String: [MeetingPages.Tab]] = [:]
            for (id, pids) in browsers {
                tabs[id] = Set(pids.map { Self.responsiblePID(for: $0) }).flatMap { BrowserTabs.tabs(pid: $0) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { then(tabs) }
            }
        }
    }

    private func scheduleDeadline() {
        deadlineTask?.cancel()
        guard let deadline = detection.nextDeadline else { return }
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(deadline.timeIntervalSinceNow, 0) + 0.05))
            guard !Task.isCancelled else { return }
            self?.reader.read(force: true)
        }
    }

    // MARK: - Listening to Core Audio

    /// Core Audio's side: a listener on the process list and one on each
    /// process, and reads of the list. None of it runs on the main thread.
    ///
    /// Core Audio can deliver a listener by waiting for the listener's
    /// queue, and removing a listener waits for any delivery in progress.
    /// With the listeners on the main queue, a process going away while the
    /// main thread removed a listener froze the app for good. So listeners
    /// run on `listenerQueue` and only ask for a read, which never waits.
    /// Adding and removing them, and reading, happen on `queue`. That has to
    /// be a different queue: removing a listener on the queue it's delivered
    /// on would wait on itself the same way.
    private final class Reader: @unchecked Sendable {
        struct Reading: Sendable {
            /// Counts up in the order the reads ran.
            let number: Int
            let processes: [AudioProcess]
            /// Asked for by a listener, a deadline or a recheck, which need
            /// the list used even if it's the same. The poll's aren't.
            let force: Bool
            let duration: TimeInterval
        }

        private let queue = DispatchQueue(label: "dev.moulik.hobola.calls", qos: .userInitiated)
        private let listenerQueue = DispatchQueue(label: "dev.moulik.hobola.calls.listeners", qos: .userInitiated)
        /// A read that's been asked for and hasn't begun, and whether it's
        /// forced. Asking while one waits joins it, so a burst of changes is
        /// read once. Asking after it began queues another, since the one
        /// already running may have missed the change. Any thread takes the
        /// lock, only long enough to flip it.
        private let asked = OSAllocatedUnfairLock<Bool?>(initialState: nil)

        // The rest is only touched on `queue`.
        private var deliver: (@Sendable (Reading) -> Void)?
        private var listListener: AudioObjectPropertyListenerBlock?
        private var watched: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
        /// Each process's bundle ID and app, which don't change while it runs.
        private var identities: [pid_t: (bundleID: String, appBundleID: String?)] = [:]
        /// Last delivered process list, used by lightweight call-app polls so
        /// unchanged ticks do almost no Core Audio IPC and never wake main.
        private var lastProcesses: [AudioProcess] = []
        private var reads = 0

        /// Starts listening, and reads the list for the first time.
        /// `deliver` gets every list, on `queue`.
        func start(deliver: @escaping @Sendable (Reading) -> Void) {
            queue.async { [self] in
                guard self.deliver == nil else { return }
                self.deliver = deliver
                var address = CallMonitor.address(kAudioHardwarePropertyProcessObjectList)
                let block = listener()
                if AudioObjectAddPropertyListenerBlock(
                    AudioObjectID(kAudioObjectSystemObject), &address, listenerQueue, block) == noErr
                {
                    listListener = block
                }
            }
            read(force: true)
        }

        /// Stops listening. Reads asked for before this still deliver; none after.
        func stop() {
            queue.async { [self] in
                deliver = nil
                if let listListener {
                    var address = CallMonitor.address(kAudioHardwarePropertyProcessObjectList)
                    AudioObjectRemovePropertyListenerBlock(
                        AudioObjectID(kAudioObjectSystemObject), &address, listenerQueue, listListener)
                }
                listListener = nil
                for (id, block) in watched { unwatch(id, block) }
                watched = [:]
            }
        }

        /// Reads the list soon on `queue` and delivers it. Safe from any thread.
        func read(force: Bool) {
            let waiting = asked.withLock { asked -> Bool in
                defer { asked = (asked ?? false) || force }
                return asked != nil
            }
            guard !waiting else { return }
            queue.async { [self] in
                let force = asked.withLock { asked -> Bool? in
                    defer { asked = nil }
                    return asked
                }
                guard let force, let deliver else { return }
                let started = Date()
                var processes = CallMonitor.currentProcesses(identities: &identities)
                // A new process can start using the microphone before its
                // listener is in place, so the list is read again once it is.
                // A few times at most: with processes starting all the time
                // this would never end, and nothing else on this queue, a
                // stop included, could run. Another read is queued instead.
                var rereads = 0
                var stillAdding = watch(processes)
                while stillAdding, rereads < 3 {
                    processes = CallMonitor.currentProcesses(identities: &identities)
                    stillAdding = watch(processes)
                    rereads += 1
                }
                reads += 1
                lastProcesses = processes
                deliver(
                    Reading(
                        number: reads, processes: processes, force: force,
                        duration: Date().timeIntervalSince(started)))
                if stillAdding { read(force: force) }
            }
        }

        /// Lightweight poll that only re-reads `IsRunningInput`/`IsRunningOutput`
        /// on known call-app processes. Avoids scanning all Core Audio processes
        /// and avoids waking the main thread when nothing changed.
        func pollCallApps() {
            queue.async { [self] in
                guard let deliver else { return }
                // If we haven't seen any call apps yet, listeners notify us when
                // new audio processes appear; do nothing on idle ticks.
                let callIndices = lastProcesses.indices.filter { lastProcesses[$0].callApp != nil }
                guard !callIndices.isEmpty else { return }
                var changed = false
                var updated = lastProcesses
                let started = Date()
                for idx in callIndices {
                    let proc = lastProcesses[idx]
                    let input = (CallMonitor.value(proc.objectID, kAudioProcessPropertyIsRunningInput) as UInt32? ?? 0) != 0
                    let output = (CallMonitor.value(proc.objectID, kAudioProcessPropertyIsRunningOutput) as UInt32? ?? 0) != 0
                    if input != proc.isRunningInput || output != proc.isRunningOutput {
                        updated[idx] = AudioProcess(
                            objectID: proc.objectID, pid: proc.pid, bundleID: proc.bundleID,
                            appBundleID: proc.appBundleID, isRunningInput: input, isRunningOutput: output)
                        changed = true
                    }
                }
                guard changed else { return }
                reads += 1
                lastProcesses = updated
                deliver(
                    Reading(
                        number: reads, processes: updated, force: false,
                        duration: Date().timeIntervalSince(started)))
            }
        }

        private func listener() -> AudioObjectPropertyListenerBlock {
            { [weak self] _, _ in self?.read(force: true) }
        }

        /// Watches only call-app processes for input/output changes so unrelated
        /// apps playing audio don't wake CallMonitor.
        private func watch(_ processes: [AudioProcess]) -> Bool {
            var added = false
            let ids = Set(processes.lazy.filter { $0.callApp != nil }.map(\.objectID))
            for (id, block) in watched where !ids.contains(id) {
                unwatch(id, block)
                watched.removeValue(forKey: id)
            }
            for id in ids where watched[id] == nil {
                let block = listener()
                var ok = false
                for selector in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                    var address = CallMonitor.address(selector)
                    ok = AudioObjectAddPropertyListenerBlock(id, &address, listenerQueue, block) == noErr || ok
                }
                if ok {
                    watched[id] = block
                    added = true
                }
            }
            return added
        }

        private func unwatch(_ id: AudioObjectID, _ block: @escaping AudioObjectPropertyListenerBlock) {
            for selector in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                var address = CallMonitor.address(selector)
                AudioObjectRemovePropertyListenerBlock(id, &address, listenerQueue, block)
            }
        }
    }

    // MARK: - Reading Core Audio

    /// The processes now. `identities` caches who each process is between calls.
    nonisolated static func currentProcesses(identities: inout [pid_t: (bundleID: String, appBundleID: String?)]) -> [AudioProcess] {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        var seen: Set<pid_t> = []
        let processes = ids.compactMap { id -> AudioProcess? in
            guard let pid: pid_t = value(id, kAudioProcessPropertyPID) else { return nil }
            seen.insert(pid)
            let identity = identities[pid] ?? {
                let owner = responsiblePID(for: pid)
                return (string(id, kAudioProcessPropertyBundleID) ?? "", owner != pid ? bundleIdentifier(of: owner) : nil)
            }()
            identities[pid] = identity
            let (bundleID, appBundleID) = identity
            return AudioProcess(
                objectID: id, pid: pid, bundleID: bundleID, appBundleID: appBundleID,
                isRunningInput: (value(id, kAudioProcessPropertyIsRunningInput) as UInt32? ?? 0) != 0,
                isRunningOutput: (value(id, kAudioProcessPropertyIsRunningOutput) as UInt32? ?? 0) != 0)
        }
        identities = identities.filter { seen.contains($0.key) }
        return processes
    }

    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t
    /// The app a helper process works for, such as Chrome for its audio
    /// service or Safari for WebKit's. macOS has no public call for this, so
    /// it's looked up at runtime and helpers count as themselves without it.
    nonisolated private static let responsibleFunction: ResponsibleFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    nonisolated static func responsiblePID(for pid: pid_t) -> pid_t {
        guard let responsibleFunction else { return pid }
        let owner = responsibleFunction(pid)
        return owner > 0 ? owner : pid
    }

    nonisolated private static func bundleIdentifier(of pid: pid_t) -> String? {
        if let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier { return id }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return nil }
        // The innermost .app the executable is inside.
        var url = URL(fileURLWithPath: String(cString: path))
        while url.pathComponents.count > 1 {
            url.deleteLastPathComponent()
            if url.pathExtension == "app" { return Bundle(url: url)?.bundleIdentifier }
        }
        return nil
    }

    nonisolated private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    nonisolated private static func value<T: FixedWidthInteger>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = address(selector)
        var result: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr ? result : nil
    }

    nonisolated private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr, let result else { return nil }
        return result.takeRetainedValue() as String
    }
}
