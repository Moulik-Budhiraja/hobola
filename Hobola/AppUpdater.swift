import Foundation
import Observation
import Sparkle

/// Keeps an installed Hobola up to date with Sparkle. Sparkle checks hourly
/// and downloads new releases in the background. A menu bar app is hardly
/// ever quit, so rather than wait for that, a downloaded release is installed
/// once Hobola is idle (`UpdateIdleRule`) and Hobola relaunches into it.
/// Quitting still installs it too. The feed is also read every 10 minutes,
/// so the sidebar can offer a newer release sooner for anyone who wants it now.
///
/// Sparkle installs only the release it downloaded, and once one is waiting
/// it doesn't look for newer ones. When a newer one has come out since, the
/// relaunched Hobola goes straight on to it (`UpdateChain`).
@MainActor
@Observable
final class AppUpdater {
    static let shared = AppUpdater()

    private(set) var canCheckForUpdates = false
    /// A newer build is in the feed than the one running.
    private(set) var isUpdateAvailable = false
    /// The newest build in the feed when it was last read.
    @ObservationIgnored private var newestBuild = 0
    /// This launch is the relaunch into a release that was already behind,
    /// which the owner asked for, so the next one installs as soon as it's
    /// downloaded rather than waiting for Hobola to be idle. Only until then:
    /// a check that finds nothing ends it, and so does the time running out.
    @ObservationIgnored private var installsNextRightAwayUntil: Date?

    @ObservationIgnored private let sparkleDelegate: SparkleDelegate
    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observation: NSKeyValueObservation?
    @ObservationIgnored private var polling: Task<Void, Never>?

    @ObservationIgnored private weak var model: AppModel?
    /// A downloaded release waiting for Hobola to be idle, with Sparkle's
    /// handler that installs it and relaunches.
    @ObservationIgnored private var pending: (version: String, build: Int, since: Date, install: () -> Void)?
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
        guard Self.isInstalled,
            let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
            !key.isEmpty
        else { return }
        delegate.updater = self
        observation = controller.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            let canCheck = updater.canCheckForUpdates
            Task { @MainActor in self?.canCheckForUpdates = canCheck }
        }
        controller.startUpdater()
        let chained = UpdateChain.take()
        if let chained {
            print("Updater: relaunched into a release that's behind; getting the newest")
            if chained { installsNextRightAwayUntil = Date().addingTimeInterval(10 * 60) }
            controller.updater.checkForUpdatesInBackground()
        }
        #if DEBUG
            if Self.isUpdateTest && chained == nil { controller.updater.checkForUpdatesInBackground() }
        #endif
        polling = Task { [weak self] in
            while !Task.isCancelled {
                await self?.checkFeed()
                try? await Task.sleep(for: .seconds(UpdateIdleRule.readFeedEvery))
            }
        }
        #if DEBUG
            // For update tests: HOBOLA_UPDATE_CLICK_FILE=<path> appearing is a
            // click on the update button, and HOBOLA_UPDATE_CHECK_FILE=<path>
            // appearing is Sparkle's hourly check coming due.
            let environment = ProcessInfo.processInfo.environment
            if Self.isUpdateTest {
                let click = environment["HOBOLA_UPDATE_CLICK_FILE"]
                let check = environment["HOBOLA_UPDATE_CHECK_FILE"]
                Task { [weak self] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1))
                        if let click, (try? FileManager.default.removeItem(atPath: click)) != nil {
                            print("Updater: test click on the update button")
                            self?.checkForUpdates()
                        }
                        if let check, (try? FileManager.default.removeItem(atPath: check)) != nil {
                            print("Updater: test scheduled check")
                            self?.controller.updater.checkForUpdatesInBackground()
                        }
                    }
                }
            }
        #endif
    }

    /// Gives the updater what it needs to tell whether Hobola is idle.
    func attach(_ model: AppModel) {
        self.model = model
        print("Updater: Hobola \(Self.version), \(sparkleDelegate.updater == nil ? "not updating itself" : "updating itself")")
    }

    /// Compares the newest build in the feed with this one, without any UI.
    func checkFeed(timeout: TimeInterval = 60) async {
        guard let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
            let url = URL(string: feed),
            let current = Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""),
            let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: timeout)),
            let xml = String(data: data, encoding: .utf8)
        else { return }
        let builds = xml.matches(of: #/<sparkle:version>(\d+)</sparkle:version>/#).compactMap { Int($0.1) }
        newestBuild = builds.max() ?? 0
        isUpdateAvailable = newestBuild > current
    }

    /// The update button and Check for Updates. A release already downloaded
    /// is installed now: Sparkle would only offer that one, however old.
    /// Otherwise Sparkle checks and shows what it finds.
    func checkForUpdates() {
        guard pending != nil else {
            controller.checkForUpdates(nil)
            return
        }
        Task {
            // Briefly, so a slow server doesn't hold up what's already here.
            // Without an answer, what's newest is from the last read.
            await checkFeed(timeout: 3)
            guard let pending else { return }
            install(pending, asked: true)
        }
    }

    /// Sparkle has downloaded a release and would install it on quit. It's
    /// installed instead once Hobola is idle, checked every minute.
    fileprivate func downloaded(version: String, build: Int, install: @escaping () -> Void) {
        let since = pending?.since ?? Date()
        pending = (version, build, since, install)
        installAskedAt = nil
        lastBusyReason = nil
        let rightAway = installsNextRightAwayUntil.map { Date() < $0 } ?? false
        installsNextRightAwayUntil = nil
        if rightAway {
            print("Updater: \(version) is ready; installing it now, as asked")
            self.install(pending!, asked: true)
            return
        }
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
        // What's newest is from the feed's last read, at most 10 minutes old.
        install(pending, asked: false)
    }

    /// A check ended without downloading anything, so the one asked for isn't coming.
    fileprivate func checkFoundNothing() {
        installsNextRightAwayUntil = nil
    }

    private func install(_ pending: (version: String, build: Int, since: Date, install: () -> Void), asked: Bool) {
        let showWindow = UpdateRelaunch.isWindowShowing
        print("Updater: installing \(pending.version) and relaunching (window \(showWindow ? "showing" : "hidden"))")
        UpdateRelaunch.save(showWindow: showWindow)
        UpdateChain.save(installing: pending.build, newest: newestBuild, asked: asked)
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
            appUpdater.downloaded(
                version: "\(item.displayVersionString) (\(item.versionString))", build: Int(item.versionString) ?? 0,
                install: immediateInstallHandler)
            return true
        }
    }

    func updater(_ updater: SPUUpdater, didDownloadUpdate item: SUAppcastItem) {
        print("Updater: downloaded \(item.displayVersionString) (\(item.versionString))")
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { self.updater?.checkFoundNothing() }
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        MainActor.assumeIsolated { self.updater?.checkFoundNothing() }
        let code = (error as NSError).code
        guard code != Int(SUError.noUpdateError.rawValue) else { return }
        print("Updater: stopped: \(error.localizedDescription)")
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        print("Updater: Sparkle is relaunching Hobola")
    }
}
