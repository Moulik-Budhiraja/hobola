import SwiftUI

/// The watch records, and hands each file to the iPhone to upload for the
/// home Mac. Notes are read on the iPhone.
@main
struct HobolaWatchApp: App {
    @State private var recordings: Recordings
    @State private var recorder: Recorder

    init() {
        let recordings = Recordings()
        _recordings = State(initialValue: recordings)
        _recorder = State(initialValue: Recorder(recordings: recordings))
    }

    var body: some Scene {
        WindowGroup {
            RecordView()
                .environment(recordings)
                .environment(recorder)
        }
    }
}
