import SwiftUI
import UIKit

@main
struct HobolaPhoneApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var account: Account
    @State private var library: Library
    @State private var recordings: Recordings
    @State private var recorder: Recorder

    init() {
        Theme.styleNavigationBars()
        let account = Account()
        let recordings = Recordings()
        recordings.account = account
        _account = State(initialValue: account)
        _library = State(initialValue: Library(account: account))
        _recordings = State(initialValue: recordings)
        _recorder = State(initialValue: Recorder(recordings: recordings))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(account)
                .environment(library)
                .environment(recordings)
                .environment(recorder)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    /// iOS wakes the app when background uploads finish, and waits for this.
    func application(
        _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == Uploads.identifier else { return completionHandler() }
        Uploads.backgroundCompletion = completionHandler
    }
}

/// Pages Home can open.
enum Route: Hashable {
    case note(String)
    case places
    case mine
    case space(String)
    case folder(spaceId: String, folderId: String)
    case members(String)
}

extension View {
    /// Notes, spaces and folders open the same way from anywhere.
    func routes() -> some View {
        navigationDestination(for: Route.self) { route in
            switch route {
            case .note(let id): NoteScreen(id: id)
            case .places: PlacesView()
            case .mine: MyNotesView()
            case .space(let id): SpaceView(spaceId: id, folderId: nil)
            case .folder(let spaceId, let folderId): SpaceView(spaceId: spaceId, folderId: folderId)
            case .members(let id): MembersView(spaceId: id)
            }
        }
    }
}
