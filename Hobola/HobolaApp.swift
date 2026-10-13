import Foundation
import SwiftUI

/// Starts the menu bar app, or runs a command-line mode:
///
///     Hobola topics <command> ...   the segmenter agent's ./topics tool
///     Hobola notes <command> ...    the note writer agent's ./notes tool
///     Hobola segment-now            run the segmenter until it has caught up, then exit
///     Hobola write-notes-now        write notes for closed topics that have none, then exit
@main
enum Entry {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "topics":
            exit(TopicsCLI.run(Array(arguments.dropFirst())))
        case "notes":
            exit(NotesCLI.run(Array(arguments.dropFirst())))
        case "segment-now":
            runBlocking { for outcome in await Segmenter().runUntilCaughtUp() { print(outcome) } }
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
}

struct HobolaApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: delegate.model)
        } label: {
            Image(systemName: delegate.model.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView(model: delegate.model)
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { delegate.updater.checkForUpdates() }
                    .disabled(!delegate.updater.canCheckForUpdates)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    let updater = AppUpdater.shared

    /// Opening Hobola shows its window. Starting at login only puts it in the menu bar.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin =
            event?.eventID == AEEventID(kAEOpenApplication)
            && event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
                == OSType(keyAELaunchedAsLogInItem)
        if !atLogin {
            MainWindowController.shared.show(model)
        }
    }

    /// hobola://auth hands back the notes server token after signing in.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { model.sharing.handle(url) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainWindowController.shared.show(model)
        return false
    }
}
