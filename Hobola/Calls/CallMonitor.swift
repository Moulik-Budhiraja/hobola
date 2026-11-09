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
    }

    /// Processes of the apps on the call, whose audio is the other side.
    func tapTargets(for call: CallDetection.Call) -> [AudioProcess] {
        CallDetection.tapTargets(processes, apps: call.activeApps, excludingPID: ownPID)
    }

    /// What to call the call in notes: `Zoom`, or `Google Meet` when a
    /// browser's window title gives the site away.
    func label(for call: CallDetection.Call) -> String {
        let names = call.apps.map { app -> String in
            guard app.kind == .browser else { return app.name }
            let pids = Set(processes.filter { $0.callApp == app }.map(\.pid))
            let owners = Set(pids.map { Self.responsiblePID(for: $0) })
            return app.label(windowTitles: Self.windowTitles(pids: pids.union(owners)))
        }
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

    private func refresh() {
        processes = Self.currentProcesses()
        // A new process can start using the microphone before its listener is
        // in place, so read everything again once it is.
        if watchProcesses() { scheduleRefresh() }
        let apps = CallDetection.appsOnCall(processes, excludingPID: ownPID)
        if apps != lastApps {
            print("Call apps using the microphone: \(apps.isEmpty ? "none" : apps.map(\.name).joined(separator: ", "))")
            lastApps = apps
        }
        for event in detection.update(apps: apps, now: Date()) {
            onEvent?(event)
        }
        onProcessesChanged?()
        scheduleDeadline()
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

    static func currentProcesses() -> [AudioProcess] {
        var address = address(kAudioHardwarePropertyProcessObjectList)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids.compactMap { id in
            guard let pid: pid_t = value(id, kAudioProcessPropertyPID) else { return nil }
            let bundleID = string(id, kAudioProcessPropertyBundleID) ?? ""
            let owner = responsiblePID(for: pid)
            let appBundleID = owner != pid ? bundleIdentifier(of: owner) : nil
            return AudioProcess(
                objectID: id, pid: pid, bundleID: bundleID, appBundleID: appBundleID,
                isRunningInput: (value(id, kAudioProcessPropertyIsRunningInput) as UInt32? ?? 0) != 0,
                isRunningOutput: (value(id, kAudioProcessPropertyIsRunningOutput) as UInt32? ?? 0) != 0)
        }
    }

    private typealias ResponsibleFunction = @convention(c) (pid_t) -> pid_t
    /// The app a helper process works for, such as Chrome for its audio
    /// service or Safari for WebKit's. macOS has no public call for this, so
    /// it's looked up at runtime and helpers count as themselves without it.
    private static let responsibleFunction: ResponsibleFunction? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsibleFunction.self)
    }()

    static func responsiblePID(for pid: pid_t) -> pid_t {
        guard let responsibleFunction else { return pid }
        let owner = responsibleFunction(pid)
        return owner > 0 ? owner : pid
    }

    private static func bundleIdentifier(of pid: pid_t) -> String? {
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

    /// Titles of the processes' on-screen windows. Without screen recording
    /// access macOS leaves the titles out, and this returns nothing.
    private static func windowTitles(pids: Set<pid_t>) -> [String] {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]]
        else { return [] }
        return windows.compactMap { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid) else { return nil }
            return window[kCGWindowName as String] as? String
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    private static func value<T: FixedWidthInteger>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
        var address = address(selector)
        var result: T = 0
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr ? result : nil
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var result: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &result) == noErr, let result else { return nil }
        return result.takeRetainedValue() as String
    }
}
