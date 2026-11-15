import Foundation
import Observation
import Sparkle

/// Keeps an installed Hobola up to date with Sparkle. Sparkle checks hourly
/// and downloads new releases in the background. A menu bar app is hardly
/// ever quit, so rather than wait for that, a downloaded release is installed
/// once Hobola is idle (`UpdateIdleRule`) and Hobola relaunches into it.
/// Quitting still installs it too. The feed is also read every 10 minutes,
/// so the sidebar can offer a newer release sooner for anyone who wants it now.
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    private(set) var canCheckForUpdates = false
    /// A newer build is in the feed than the one running.
    private(set) var isUpdateAvailable = false

    @ObservationIgnored private let sparkleDelegate: SparkleDelegate
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private var polling: Task<Void, Never>?

    @ObservationIgnored private weak var model: AppModel?
    /// A downloaded release waiting for Hobola to be idle, with Sparkle's
    /// handler that installs it and relaunches.
    @ObservationIgnored private var pending: (version: String, since: Date, install: () -> Void)?
    @ObservationIgnored private var installAskedAt: Date?
    @ObservationIgnored private var lastBusyReason: String?
    @ObservationIgnored private var idleChecks: Task<Void, Never>?

    private init() {
        let delegate = SparkleDelegate()
        sparkleDelegate = delegate
        controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: delegate, userDriverDelegate: nil)
        #if DEBUG
            // HOBOLA_UPDATE_AVAILABLE=1 shows the update button, for screenshots.
            isUpdateAvailable = ProcessInfo.processInfo.environment["HOBOLA_UPDATE_AVAILABLE"] == "1"
        #endif
        #if DEBUG
            // Test runs are never updated, wherever they're copied, except
            // update tests (HOBOLA_UPDATE_TEST=1), which run a feed of their own.
            if DebugRun.usesTestData && !Self.isUpdateTest { return }
        #endif
        guard Self.isInstalled else { return }
        delegate.updater = self
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let canCheck = updater.canCheckForUpdates
            Task { @MainActor in self?.canCheckForUpdates = canCheck }
        }
        controller.startUpdater()
        #if DEBUG
            if Self.isUpdateTest { controller.updater.checkForUpdatesInBackground() }
        #endif
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkFeed()
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    /// Gives the updater what it needs to tell whether Hobola is idle.
    func attach(_ model: AppModel) {
        self.model = model
        print("Updater: Hobola \(Self.version), \(sparkleDelegate.updater == nil ? "not updating itself" : "updating itself")")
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

    /// Sparkle has downloaded a release and would install it on quit. It's
    /// installed instead once Hobola is idle, checked every minute.
    fileprivate func downloaded(version: String, install: @escaping () -> Void) {
        let since = pending?.since ?? Date()
        pending = (version, since, install)
        installAskedAt = nil
        lastBusyReason = nil
        print("Updater: \(version) is ready; installing once Hobola is idle")
        guard idleChecks == nil else { return }
        idleChecks = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(UpdateIdleRule.checkEvery))
                self?.installIfIdle()
            }
        }
    }

    private func installIfIdle() {
        guard let pending, let model else { return }
        // Sparkle quits Hobola to install. If something stopped that, it's
        // asked again later rather than every minute.
        if let installAskedAt, Date().timeIntervalSince(installAskedAt) < 5 * 60 { return }
        if let reason = UpdateIdleRule.busyReason(model, waitingSince: pending.since) {
            if reason != lastBusyReason { print("Updater: \(pending.version) waiting: \(reason)") }
            lastBusyReason = reason
            return
        }
        let showWindow = UpdateRelaunch.isWindowShowing
        print("Updater: idle, installing \(pending.version) and relaunching (window \(showWindow ? "showing" : "hidden"))")
        UpdateRelaunch.save(showWindow: showWindow)
        installAskedAt = Date()
        pending.install()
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
        let folder = Bundle.main.bundleURL.deletingLastPathComponent()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #if DEBUG
            // Update tests install into a scratch folder called Applications.
            if isUpdateTest { return folder.lastPathComponent == "Applications" }
        #endif
        return folder.path == "/Applications" || folder.path == "\(home)/Applications"
    }

    #if DEBUG
        static let isUpdateTest = ProcessInfo.processInfo.environment["HOBOLA_UPDATE_TEST"] == "1"
    #endif
}

/// Sparkle's delegate. Sparkle calls it on the main thread.
private final class SparkleDelegate: NSObject, SPUUpdaterDelegate {
    weak var updater: AppUpdater?

    /// Takes over installing a downloaded release, so it needn't wait for a quit.
    func updater(
        _ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock immediateInstallHandler: @escaping () -> Void
    ) -> Bool {
        MainActor.assumeIsolated {
            guard let appUpdater = self.updater else { return false }
            appUpdater.downloaded(version: "\(item.displayVersionString) (\(item.versionString))", install: immediateInstallHandler)
            return true
        }
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        print("Updater: downloaded \(item.displayVersionString) (\(item.versionString))")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        let code = (error as NSError).code
        guard code != Int(SUError.noUpdateError.rawValue) else { return }
        print("Updater: stopped: \(error.localizedDescription)")
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        print("Updater: Sparkle is relaunching Hobola")
    }
}
