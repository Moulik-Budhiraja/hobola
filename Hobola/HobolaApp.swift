import Foundation
import SwiftUI

/// Starts the menu bar app, or runs a command-line mode:
///
///     Hobola topics <command> ...   the segmenter agent's ./topics tool
///     Hobola segment-now            run the segmenter until it has caught up, then exit
@main
enum Entry {
    static func main() {
        let arguments = Array(CommandLine.arguments.dropFirst())
        switch arguments.first {
        case "topics":
            exit(TopicsCLI.run(Array(arguments.dropFirst())))
        case "segment-now":
            // Detached: main() runs on the main thread, which the semaphore blocks.
            let done = DispatchSemaphore(value: 0)
            Task.detached {
                for outcome in await Segmenter().runUntilCaughtUp() { print(outcome) }
                done.signal()
            }
            done.wait()
            exit(0)
        default:
            HobolaApp.main()
        }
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
