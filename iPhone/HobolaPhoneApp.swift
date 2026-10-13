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
        _recordings = State(initialValue: recordings)
        let recorder = Recorder(recordings: recordings)
        _recorder = State(initialValue: recorder)
        let library = Library(account: account)
        _library = State(initialValue: library)

        // The Live Activity, the watch and the Mac beacon follow the recorder
        // and the account. These closures keep them alive with the app.
        let live = LiveRecording()
        live.endStale()
        let watch = WatchLink(recordings: recordings)
        recorder.accountId = Library.storedAccountId
        watch.update(phoneRecording: false, account: recorder.accountId)
        recorder.onChange = { [weak recorder] in
            guard let recorder else { return }
            live.update(for: recorder)
            watch.update(phoneRecording: recorder.state == .recording, account: recorder.accountId)
        }
        library.onAccount = { [weak recorder] id in
            guard let recorder else { return }
            recorder.accountId = id
            watch.update(phoneRecording: recorder.state == .recording, account: id)
        }
        RecordingControl.stop = { [weak recorder] in recorder?.stop() }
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
