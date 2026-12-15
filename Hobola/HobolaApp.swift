import AppKit
import Foundation
import SwiftUI

/// Starts the menu bar app, or runs a command-line mode:
///
///     Hobola topics <command> ...   the segmenter agent's ./topics tool
///     Hobola notes <command> ...    the note writer agent's ./notes tool
///     Hobola segment-now            run the segmenter until it has caught up, then exit
///     Hobola write-notes-now        write notes for closed topics that have none, then exit
///     Hobola agent-access install|remove
///                                   add or remove the hobola command and agent skill
///     hobola <command> ...          the command for coding agents, Contents/Helpers/hobola,
///                                   when started through an older link to this binary
@main
enum Entry {
    static func main() {
        #if DEBUG
            // Test runs started through Launch Services keep their output here.
            if let path = ProcessInfo.processInfo.environment["HOBOLA_STDIO_LOG"] {
                freopen(path, "a", stdout)
                freopen(path, "a", stderr)
            }
        #endif
        // Log lines as they happen, even when output goes to a file.
        setlinebuf(stdout)
        let arguments = Array(CommandLine.arguments.dropFirst())
        // On-demand ML worker subprocesses run before XCTest/AppKit setup so they
        // never initialize NSApplication and exit cleanly to return 100% of CoreML RAM.
        if let mode = arguments.first, mode == MLWorkerClient.liveWorkerArg || mode == MLWorkerClient.speakerWorkerArg {
            let rest = Array(arguments.dropFirst())
            runBlockingWithCode { await MLWorkerProcess.run(mode: mode, arguments: rest) }
        }
        // Unit tests load into the app. Run nothing but the event loop, so
        // tests don't record or touch saved data.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            NSApplication.shared.run()
            exit(0)
        }
        if (CommandLine.arguments.first as NSString?)?.lastPathComponent == AgentAccess.commandName {
            AgentAccess.runCommand()
            FileHandle.standardError.write(Data("error: This copy of Hobola is missing the hobola command.\n".utf8))
            exit(1)
        }
        switch arguments.first {
        case "topics":
            exit(TopicsCLI.run(Array(arguments.dropFirst())))
        case "notes":
            exit(NotesCLI.run(Array(arguments.dropFirst())))
        case "agent-access":
            do {
                switch arguments.dropFirst().first {
                case "install": try AgentAccess.install()
                case "remove": try AgentAccess.uninstall()
                default:
                    print("Usage: Hobola agent-access install|remove")
                    exit(1)
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("error: \(error)\n".utf8))
                exit(1)
            }
        case "segment-now":
            #if DEBUG
                let pinnedNow = DebugRun.now
                let ticks: Int = {
                    let rest = Array(arguments.dropFirst())
                    if let idx = rest.firstIndex(of: "--ticks"), idx + 1 < rest.count, let n = Int(rest[idx + 1]), n > 0 {
                        return n
                    }
                    return 1
                }()
                runBlocking {
                    let segmenter = Segmenter()
                    for _ in 0..<ticks {
                        for outcome in await segmenter.runUntilCaughtUp(now: { pinnedNow ?? Date() }) { print(outcome) }
                    }
                }
            #else
                runBlocking { for outcome in await Segmenter().runUntilCaughtUp() { print(outcome) } }
            #endif
        #if DEBUG
            case "dump-segments":
                let countOnly = arguments.dropFirst().contains("--count")
                let showTiming = arguments.dropFirst().contains("--timing")
                runBlocking {
                    let started = DispatchTime.now().uptimeNanoseconds
                    let all = await TranscriptStore().loadAllSegments()
                    let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
                    if countOnly {
                        if showTiming {
                            print("\(all.count) segments in \(String(format: "%.2f", elapsedMs)) ms")
                        } else {
                            print(all.count)
                        }
                        return
                    }
                    let formatter = ISO8601DateFormatter()
                    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys]
                    encoder.dateEncodingStrategy = .custom { date, encoder in
                        var container = encoder.singleValueContainer()
                        try container.encode(formatter.string(from: date))
                    }
                    var out = Data()
                    for segment in all {
                        if let line = try? encoder.encode(segment) {
                            out.append(line)
                            out.append(0x0A)
                        }
                    }
                    FileHandle.standardOutput.write(out)
                }
            case "language-check":
                // Hobola language-check <audio file>...  what LanguagePass makes of each.
                let files = Array(arguments.dropFirst())
                runBlocking {
                    let pass = LanguagePass()
                    for file in files {
                        switch await pass.check(URL(fileURLWithPath: file)) {
                        case .rewrite(let rewrite): print("\(rewrite.language): \(rewrite.text)")
                        case .keep: print("keep")
                        case .unavailable: print("unavailable")
                        }
                    }
                }
            case "line-review":
                // Hobola line-review <yyyy-MM-dd> <HH:mm>  what LineReview changes
                // in the passage starting then. Saves nothing but its run folder.
                let arguments = Array(arguments.dropFirst())
                runBlocking {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd HH:mm"
                    guard arguments.count == 2, let from = formatter.date(from: arguments.joined(separator: " ")) else {
                        print("Usage: Hobola line-review <yyyy-MM-dd> <HH:mm>")
                        return
                    }
                    // Earlier lines count as read, so the passage starts at `from` with them before it.
                    let segments = await TranscriptStore().loadSegments(for: from).map { segment in
                        var segment = segment
                        segment.reviewed = segment.start < from ? true : nil
                        return segment
                    }
                    guard let chunk = LineReview.chunks(segments, pending: [], now: .distantFuture).first else {
                        print("No lines then.")
                        return
                    }
                    print("Fixing \(chunk.lines.count) lines with \(chunk.before.count) before and \(chunk.after.count) after.")
                    switch await LineReviewer().review(chunk, speakers: SpeakerDirectory.load()) {
                    case .reviewed(let edits):
                        for edit in edits { print("\(edit.old)\n  → \(edit.new)") }
                        print("\(edits.count) changes. Run folder: \(LineReviewer.runsURL.path)")
                    case .failed(let reason): print("Failed: \(reason)")
                    }
                }
        #endif
        case "write-notes-now":
            runBlocking { for outcome in await NoteWriter().writeDueNotes() { print(outcome) } }
        default:
            HobolaApp.main()
        }
    }

    /// Runs async work from the command line and exits. Detached, because
    /// main() runs on the main thread, which the semaphore blocks.
    private static func runBlocking(_ work: @escaping @Sendable () async -> Void) -> Never {
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await work()
            done.signal()
        }
        done.wait()
        exit(0)
    }

    private static func runBlockingWithCode(_ work: @escaping @Sendable () async -> Int32) -> Never {
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var code: Int32 = 0 }
        let box = Box()
        Task.detached {
            box.code = await work()
            done.signal()
        }
        done.wait()
        exit(box.code)
    }
}

struct HobolaApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    /// Quiet test runs leave the owner's menu bar alone.
    private static var showsMenuBarIcon: Bool {
        #if DEBUG
            !DebugRun.isQuiet || DebugRun.showsMenuIcon
        #else
            true
        #endif
    }

    var body: some Scene {
        MenuBarExtra(isInserted: .constant(Self.showsMenuBarIcon)) {
            MenuContentView(model: delegate.model)
        } label: {
            Image(systemName: delegate.model.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { delegate.updater.checkForUpdates() }
                    .disabled(!delegate.updater.canCheckForUpdates)
            }
            CommandGroup(replacing: .undoRedo) { UndoMenuItems(model: delegate.model) }
            CommandGroup(after: .pasteboard) { SearchMenuItems(model: delegate.model) }
            CommandGroup(before: .toolbar) { ViewMenuItems(model: delegate.model) }
            CommandMenu("Person") { PersonMenuItems(model: delegate.model) }
            CommandMenu("Controls") { ControlsMenuItems(model: delegate.model) }
            // Settings is a page in the main window.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { MainWindowController.shared.show(delegate.model, route: .settings(.general)) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            GoCommands(model: delegate.model)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let updater = AppUpdater.shared

    /// Opening Hobola shows its window. Starting at login only puts it in the
    /// menu bar, and so does the relaunch after an update installed while
    /// Hobola was idle, unless the window was showing before it.
    func applicationDidFinishLaunching(_ notification: Notification) {
        HangWatch.start()
        #if DEBUG
            if !DebugRun.isOffline && !DebugRun.usesTestData { AgentAccess.refresh() }
            PerfRun.start(model)
        #else
            AgentAccess.refresh()
        #endif
        updater.attach(model)
        let event = NSAppleEventManager.shared().currentAppleEvent
        var showWindow =
            !(event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                == OSType(keyAELaunchedAsLogInItem))
        #if DEBUG
            // HOBOLA_LAUNCH_HIDDEN=1 starts as if at login, for update tests.
            if ProcessInfo.processInfo.environment["HOBOLA_LAUNCH_HIDDEN"] == "1" { showWindow = false }
        #endif
        if let wasShowing = UpdateRelaunch.take() {
            print("Updater: relaunched after an update; the window was \(wasShowing ? "showing" : "hidden")")
            showWindow = wasShowing
            if !wasShowing { UpdateRelaunch.stayInBackground() }
        }
        print("Main window \(showWindow ? "shown" : "not shown") at launch")
        if showWindow {
            let pairing = CommandLine.arguments.contains("--server-settings")
            MainWindowController.shared.show(model, route: pairing ? .settings(.account) : nil)
        }
    }

    /// hobola://auth hands back the notes server token after signing in, and
    /// hobola://note/42 and hobola://shared-note/<id> links from agents open that note.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme == "hobola", url.host == "note", let id = Int(url.lastPathComponent) {
                MainWindowController.shared.show(model, route: .note(id))
            } else if url.scheme == "hobola", url.host == "shared-note", !url.lastPathComponent.isEmpty {
                MainWindowController.shared.show(model, route: .sharedNote(url.lastPathComponent))
            } else {
                model.sharing.handle(url)
            }
        }
    }

    /// Quitting during a call finishes it first, so its audio files are
    /// complete. Gives up after 10 seconds rather than hold up quitting.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isRecordingCall else { return .terminateNow }
        var replied = false
        let reply = {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            await model.finishCallBeforeQuitting()
            reply()
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            reply()
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdownWorkers()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowController.shared.show(model)
        return false
    }
}
