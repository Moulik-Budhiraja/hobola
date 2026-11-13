import Foundation
import Observation
import Sparkle

/// Keeps an installed Hobola up to date with Sparkle. Sparkle checks hourly
/// and installs when the app quits. The feed is also read every 10 minutes,
/// so the sidebar can offer a newer release sooner for anyone who wants it now.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    private(set) var canCheckForUpdates = false
    /// A newer build is in the feed than the one running.
    private(set) var isUpdateAvailable = false

    @ObservationIgnored private let controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private var polling: Task<Void, Never>?

    private init() {
        #if DEBUG
            // HOBOLA_UPDATE_AVAILABLE=1 shows the update button, for screenshots.
            isUpdateAvailable = ProcessInfo.processInfo.environment["HOBOLA_UPDATE_AVAILABLE"] == "1"
        #endif
        #if DEBUG
            // Test runs are never updated, wherever they're copied.
            if DebugRun.usesTestData { return }
        #endif
        guard Self.isInstalled else { return }
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let canCheck = updater.canCheckForUpdates
            Task { @MainActor in self?.canCheckForUpdates = canCheck }
        }
        controller.startUpdater()
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkFeed()
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    /// Compares the newest build in the feed with this one, without any UI.
    func checkFeed() async {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            let url = URL(string: feed),
            let current = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""),
            let (data, _) = try? await URLSession.shared.data(from: url),
            let xml = String(data: data, encoding: .utf8)
        else { return }
        let builds = xml.matches(of: #/<sparkle:version>(\d+)</sparkle:version>/#).compactMap { Int($0.1) }
        isUpdateAvailable = (builds.max() ?? 0) > current
    }

    func checkForUpdates() {
        controller.checkForUpdates(nil)
    }

    /// "0.1.0 (3)".
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? "?"
        let build = info["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    /// Only a copy in an Applications folder updates itself. Development
    /// builds run from a build folder, which a release must not replace.
    static var isInstalled: Bool {
        let path = Bundle.main.bundleURL.deletingLastPathComponent().path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path == "/Applications" || path == "\(home)/Applications"
    }
}
