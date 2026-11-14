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

        // The Live Activity follows the recorder and the uploads, the watch
        // follows the recorder, and the Mac beacon follows the account. These
        // closures keep them alive with the app.
        let live = LiveRecording()
        live.endStale()
        let watch = WatchLink(recordings: recordings)
        recorder.beaconKey = BeaconKey.load()
        recorder.onChange = { [weak recorder, weak recordings] in
            guard let recorder, let recordings else { return }
            live.update(recorder: recorder, recordings: recordings)
            watch.update(phoneRecording: recorder.state == .recording)
        }
        recordings.onChange = { [weak recorder, weak recordings] in
            guard let recorder, let recordings else { return }
            live.update(recorder: recorder, recordings: recordings)
        }
        // Recording keeps the app running, so uploads needn't ask iOS for time.
        recordings.staysAwake = { [weak recorder] in recorder?.state == .recording }
        recordings.beforeSleep = { await live.settle() }
        live.update(recorder: recorder, recordings: recordings)
        library.onBeaconKey = { [weak recorder] key in
            recorder?.beaconKey = key
        }
        RecordingControl.toggle = { [weak recorder] in await recorder?.toggle() }
        RecordingControl.stop = { [weak recorder] in recorder?.stop() }
        RecordingControl.togglePause = { [weak recorder] in recorder?.togglePause() }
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
    /// A note's transcript, at the line that started then.
    case said(noteId: String, at: Date)
    /// Search, with what's typed so far.
    case search(String)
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
            case .said(let id, let start): NoteScreen(id: id, focus: start)
            case .search(let query): SearchView(query: query)
            case .places: PlacesView()
            case .mine: MyNotesView()
            case .space(let id): SpaceView(spaceId: id, folderId: nil)
            case .folder(let spaceId, let folderId): SpaceView(spaceId: spaceId, folderId: folderId)
            case .members(let id): MembersView(spaceId: id)
            }
        }
    }
}
