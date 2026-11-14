import AppKit
import CoreAudio
import Foundation

/// Watches which processes use the microphone and reports calls starting,
/// changing app and ending. Core Audio tells it when the process list or a
/// process's input changes, so it does nothing between those.
@MainActor
final class CallMonitor {
    /// Called with every start, change and end.
    var onEvent: ((CallDetection.Event) -> Void)?
    /// Called whenever processes come and go or start and stop using audio.
    var onProcessesChanged: (() -> Void)?

    private var detection = CallDetection()
    private(set) var processes: [AudioProcess] = []
    private var watched: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var listListener: AudioObjectPropertyListenerBlock?
    private var deadlineTask: Task<Void, Never>?
    private var pendingRefresh = false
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
    /// Goes up with every refresh, so a poll's read that took a while knows
    /// when a newer one has been used since it started.
    private var refreshes = 0
    /// Each process's bundle ID and app, which don't change while it runs.
    private var identities: [pid_t: (bundleID: String, appBundleID: String?)] = [:]

    var call: CallDetection.Call? { detection.call }

    func start() {
        guard listListener == nil else { return }
        var address = Self.address(kAudioHardwarePropertyProcessObjectList)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleRefresh() }
        }
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr {
            listListener = block
        }
        refresh()
        // Core Audio doesn't always say when a process starts using the
        // microphone, such as a browser's audio service that was already
        // playing. So the list is also read four times a second, which keeps
        // a missed change from delaying a call's start. It's read off the
        // main thread: with many audio processes a read takes long enough,
        // this often, to make the app stutter.
        pollTask = Task { [weak self] in
            var lastTick = Date()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                let started = Date()
                if Self.debug, started.timeIntervalSince(lastTick) > 0.45 {
                    print("Poll ran \(Int(started.timeIntervalSince(lastTick) * 1000)) ms after the last one")
                }
                lastTick = started
                let known = self.identities
                let refreshesBefore = self.refreshes
                let (current, identities) = await Task.detached(priority: .utility) {
                    var identities = known
                    let processes = Self.currentProcesses(identities: &identities)
                    return (processes, identities)
                }.value
                guard !Task.isCancelled else { return }
                // A refresh ran while this was being read, so it's the newer one.
                guard self.refreshes == refreshesBefore else { continue }
                self.identities = identities
                if current != self.processes {
                    if Self.debug {
                        print("Poll saw a change (read in \(Int(Date().timeIntervalSince(started) * 1000)) ms)")
                    }
                    self.refresh(current)
                }
            }
        }
    }

    func stop() {
        if let listListener {
            var address = Self.address(kAudioHardwarePropertyProcessObjectList)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listListener)
        }
        listListener = nil
        for (id, block) in watched { Self.unwatch(id, block) }
        watched = [:]
        deadlineTask?.cancel()
        pollTask?.cancel()
        recheckTask?.cancel()
    }

    /// Processes of the apps on the call, whose audio is the other side.
    func tapTargets(for call: CallDetection.Call) -> [AudioProcess] {
        CallDetection.tapTargets(processes, apps: call.activeApps, excludingPID: ownPID)
    }

    /// Every other process playing sound now.
    var playing: [AudioProcess] {
        processes.filter { $0.isRunningOutput && $0.pid != ownPID }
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

    /// Several changes arrive together, such as a call app starting both
    /// input and output, so they're handled once on the next turn.
    private func scheduleRefresh() {
        guard !pendingRefresh else { return }
        pendingRefresh = true
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                self?.pendingRefresh = false
                self?.refresh()
            }
        }
    }

    private func refresh(_ current: [AudioProcess]? = nil) {
        refreshes += 1
        processes = current ?? Self.currentProcesses(identities: &identities)
        // A new process can start using the microphone before its listener is
        // in place, so read everything again once it is.
        if watchProcesses() { scheduleRefresh() }
        let onMic = CallDetection.appsOnCall(processes, excludingPID: ownPID)
        if Self.debug, onMic.map(\.id) != lastOnMic {
            print("On the microphone: \(onMic.map(\.name))")
            lastOnMic = onMic.map(\.id)
        }
        let apps = confirmedApps(onMic)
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
    private func confirmedApps(_ onMic: [CallApp]) -> [CallApp] {
        let ids = Set(onMic.map(\.id))
        confirmed = confirmed.filter { ids.contains($0.key) }
        rejected = rejected.intersection(ids)
        var waiting = false
        let apps = onMic.filter { app in
            if confirmed[app.id] != nil { return true }
            let label = CallDetection.confirm(app, processes: processes, excludingPID: ownPID) {
                self.browserTabs(app)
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
                self?.refresh()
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

    /// The tabs of the browser behind this app's processes.
    private func browserTabs(_ app: CallApp) -> [MeetingPages.Tab] {
        let pids = Set(processes.filter { $0.callApp == app && $0.isRunningInput }.map { Self.responsiblePID(for: $0.pid) })
        return pids.flatMap { BrowserTabs.tabs(pid: $0) }
    }

    /// Each process says when it starts or stops using the microphone.
    /// Returns whether it started watching any new ones.
    private func watchProcesses() -> Bool {
        var added = false
        let ids = Set(processes.map(\.objectID))
        for (id, block) in watched where !ids.contains(id) {
            Self.unwatch(id, block)
            watched.removeValue(forKey: id)
        }
        for id in ids where watched[id] == nil {
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated { self?.scheduleRefresh() }
            }
            var ok = false
            for selector in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
                var address = Self.address(selector)
                ok = AudioObjectAddPropertyListenerBlock(id, &address, .main, block) == noErr || ok
            }
            if ok {
                watched[id] = block
                added = true
            }
        }
        return added
    }

    private static func unwatch(_ id: AudioObjectID, _ block: @escaping AudioObjectPropertyListenerBlock) {
        for selector in [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput] {
            var address = address(selector)
            AudioObjectRemovePropertyListenerBlock(id, &address, .main, block)
        }
    }

    private func scheduleDeadline() {
        deadlineTask?.cancel()
        guard let deadline = detection.nextDeadline else { return }
        deadlineTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(deadline.timeIntervalSinceNow, 0) + 0.05))
            guard !Task.isCancelled else { return }
            self?.refresh()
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
