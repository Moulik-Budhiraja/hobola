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
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuContentView(model: model)
        } label: {
            Image(systemName: model.menuBarSymbol)
        }
        .menuBarExtraStyle(.window)
    }
}
