import Foundation
import Network
import Observation
import UIKit
import os

/// What the iPhone recorded, on its way to the home Mac. Each file goes to
/// the server's holding zone as soon as it's finished, without the app being
/// opened: the app sends it while it's still running, which it is while
/// recording and for half a minute after. The phone deletes each file as soon
/// as the server has it, and the server deletes its copy once the Mac has
/// transcribed it.
@MainActor
@Observable
final class Recordings {
    /// One file of a few minutes.
    struct Clip: Codable, Identifiable, Hashable {
        let id: UUID
        /// The recording it's part of, from pressing record to pressing stop.
        let sessionId: UUID
        let startedAt: Date
        let duration: TimeInterval
        var uploaded = false
        var server: ServerState?
        /// Nil for the iPhone's own recordings, from before there was a watch app.
        var source: Source?

        var serverId: String { id.uuidString.lowercased() }
    }

    enum ServerState: String, Codable {
        case waiting, transcribing, done
    }

    enum Source: String, Codable {
        case phone, watch
    }

    /// Everything recorded between pressing record and stop.
    struct Session: Identifiable, Hashable {
        let id: UUID
        let clips: [Clip]

        var startedAt: Date { clips.map(\.startedAt).min() ?? .distantPast }
        var duration: TimeInterval { clips.reduce(0) { $0 + $1.duration } }
        var isDone: Bool { clips.allSatisfy { $0.server == .done } }
        var isFromWatch: Bool { clips.first?.source == .watch }
    }

    struct HomeMac: Decodable, Hashable {
        let id: String
        let name: String
    }

    private(set) var clips: [Clip] = []
    /// Clips going up right now.
    private(set) var uploading: Set<UUID> = []
    /// The Mac that transcribes them, as of the last check. Nil when there's none.
    private(set) var homeMac: HomeMac?
    private(set) var hasChecked = false

    @ObservationIgnored weak var account: Account?
    /// Whether something else keeps the app running, such as recording.
    @ObservationIgnored var staysAwake: () -> Bool = { false }
    /// Called when a clip is added or sent, or sending starts or stops.
    @ObservationIgnored var onChange: (() -> Void)?
    /// Waited for before iOS is told the app can be suspended.
    @ObservationIgnored var beforeSleep: (() async -> Void)?

    @ObservationIgnored private let uploads = Uploads()
    /// The uploads under way, by clip.
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    /// Tried and failed since there was last a reason to try, so they
    /// aren't tried over and over.
    @ObservationIgnored private var failed: Set<UUID> = []
    /// Whether the app is sending clips itself right now.
    @ObservationIgnored private(set) var isSending = false
    private static let atOnce = 3
    /// Keeps the app running while clips go up.
    @ObservationIgnored private var awake = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private let network = NWPathMonitor()
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private static let log = Logger(subsystem: "dev.moulik.hobola.ios", category: "uploads")

    nonisolated static let folderURL: URL = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let url = support.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        // Recordings leave the phone once the Mac has them, so they're not backed up.
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var mutable = url
        try? mutable.setResourceValues(values)
        return url
    }()

    private static let indexURL = folderURL.appendingPathComponent("index.json")

    nonisolated static func fileURL(for id: UUID) -> URL {
        folderURL.appendingPathComponent("\(id.uuidString.lowercased()).m4a")
    }

    init() {
        if let data = try? Data(contentsOf: Self.indexURL),
            let saved = try? JSONDecoder().decode([Clip].self, from: data)
        {
            clips = saved
        }
        // Connected at launch, so iOS can hand over uploads it finished
        // while the app wasn't running.
        uploads.connect(
            onFinish: { [weak self] id, status in
                Task { @MainActor in self?.finished(id, status: status, sentHere: false) }
            },
            beforeSleep: { [weak self] in await self?.beforeSleep?() })
        // Reports the network once at launch and whenever it changes, which
        // sends what's left from last time and what failed without one.
        network.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in self?.uploadWaiting() }
        }
        network.start(queue: .global(qos: .utility))
        observers.append(
            NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                // One more try, and what fails is left with iOS.
                MainActor.assumeIsolated { self?.uploadWaiting() }
            })
    }

    var hasUnsent: Bool { clips.contains { !$0.uploaded } }

    /// Sessions newest first.
    var sessions: [Session] {
        Dictionary(grouping: clips, by: \.sessionId)
            .map { Session(id: $0.key, clips: $0.value.sorted { $0.startedAt < $1.startedAt }) }
            .sorted { $0.startedAt > $1.startedAt }
    }

    private func save() {
        try? JSONEncoder().encode(clips).write(to: Self.indexURL, options: .atomic)
    }

    // MARK: Adding

    /// A finished file from the recorder or the watch, already in the folder.
    func add(id: UUID, sessionId: UUID, startedAt: Date, duration: TimeInterval, source: Source = .phone) {
        let url = Self.fileURL(for: id)
        guard duration >= 1, FileManager.default.fileExists(atPath: url.path) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        guard !clips.contains(where: { $0.id == id }) else { return }
        clips.append(Clip(id: id, sessionId: sessionId, startedAt: startedAt, duration: duration, source: source))
        save()
        uploadWaiting()
        onChange?()
    }

    /// Deletes a recording here and on the server, before the Mac has it or after.
    func discard(_ session: Session) {
        let ids = Set(session.clips.map(\.id))
        clips.removeAll { ids.contains($0.id) }
        save()
        for clip in session.clips {
            stop(clip.id)
            uploads.cancel(clip.id)
            try? FileManager.default.removeItem(at: Self.fileURL(for: clip.id))
        }
        if isSending { advance() }
        forget(session.clips.filter { $0.server != .done }.map(\.serverId))
        onChange?()
    }

    // MARK: Uploading

    /// Sends every clip that hasn't gone up, from the app itself, which
    /// starts at once. Called whenever the app is running and there may be
    /// something to send: a clip finishing, recording stopping, the network
    /// coming back, the app opening.
    func uploadWaiting() {
        failed = []
        advance()
    }

    /// Starts as many uploads as there's room for, oldest first, and notices
    /// when the last one ends.
    private func advance() {
        if let token = ServerToken.load() {
            for clip in clips where !clip.uploaded && tasks[clip.id] == nil && !failed.contains(clip.id) {
                guard tasks.count < Self.atOnce else { break }
                start(clip, token: token)
            }
        }
        if !tasks.isEmpty {
            stayAwake()
            if !isSending {
                isSending = true
                onChange?()
            }
        } else if isSending {
            isSending = false
            settled()
        }
    }

    private func start(_ clip: Clip, token: String) {
        let id = clip.id
        uploading.insert(id)
        tasks[id] = Task { [weak self, uploads] in
            // One left with iOS last time starts when iOS likes, so it comes back.
            await uploads.takeBack(id)
            let status = await uploads.send(clip, file: Self.fileURL(for: id), token: token)
            guard let self else { return }
            let succeeded = status.map { (200..<300).contains($0) } == true
            // Stopped part way, to be left with iOS or because it was deleted.
            // One that got there all the same still counts.
            if Task.isCancelled {
                if succeeded { self.finished(id, status: status, sentHere: true) }
                return
            }
            self.tasks[id] = nil
            self.uploading.remove(id)
            self.finished(id, status: status, sentHere: true)
            self.advance()
        }
    }

    private func stop(_ id: UUID) {
        tasks.removeValue(forKey: id)?.cancel()
        uploading.remove(id)
    }

    private func finished(_ id: UUID, status: Int?, sentHere: Bool) {
        let succeeded = status.map { (200..<300).contains($0) } == true
        guard let index = clips.firstIndex(where: { $0.id == id }) else {
            // Deleted while it was going up, so it goes from the server too.
            if succeeded { forget([id.uuidString.lowercased()]) }
            return
        }
        if succeeded {
            clips[index].uploaded = true
            clips[index].server = clips[index].server ?? .waiting
            save()
            // The server only answers once the file is saved there.
            try? FileManager.default.removeItem(at: Self.fileURL(for: id))
            Self.log.info("Uploaded \(id, privacy: .public)\(sentHere ? "" : " by iOS", privacy: .public)")
            if !sentHere {
                // The app may be sending it too, which needn't carry on.
                stop(id)
                if isSending { advance() } else { onChange?() }
            }
            return
        }
        if sentHere {
            // Not again until there's a reason to think it would work.
            failed.insert(id)
            Self.log.error("Upload of \(id, privacy: .public) failed: \(status ?? 0)")
        }
        if status == 401 { account?.signedOut() }
    }

    /// The uploads ended. What's left failed, mostly for want of a network.
    private func settled() {
        // Out of sight and not recording, the app is about to be suspended,
        // so iOS keeps trying the rest without it.
        if hasUnsent, !staysAwake(), UIApplication.shared.applicationState == .background {
            leaveWithSystem()
        }
        onChange?()
        letSleep()
    }

    // MARK: Staying awake

    /// iOS suspends the app a few seconds after recording stops or the app
    /// leaves the screen. This asks for the half minute it allows instead,
    /// which is enough for the last clip.
    private func stayAwake() {
        guard awake == .invalid else { return }
        awake = UIApplication.shared.beginBackgroundTask(withName: "Uploading recordings") { [weak self] in
            MainActor.assumeIsolated { self?.outOfTime() }
        }
    }

    private func outOfTime() {
        // While recording the app keeps running anyway, and so do the uploads.
        if !staysAwake(), isSending {
            Self.log.info("Out of time, leaving uploads with iOS")
            tasks.values.forEach { $0.cancel() }
            tasks = [:]
            uploading = []
            isSending = false
            leaveWithSystem()
            onChange?()
        }
        letSleep()
    }

    private func letSleep() {
        guard awake != .invalid else { return }
        let task = awake
        awake = .invalid
        Task {
            await beforeSleep?()
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    /// Hands what hasn't gone up to iOS, which sends it without the app,
    /// though only when it chooses to.
    private func leaveWithSystem() {
        guard let token = ServerToken.load() else { return }
        for clip in clips where !clip.uploaded {
            uploads.leave(clip, file: Self.fileURL(for: clip.id), token: token)
        }
    }

    /// Deletes recordings from the server.
    private func forget(_ serverIds: [String]) {
        guard let server = account?.server, !serverIds.isEmpty else { return }
        Task {
            for id in serverIds {
                _ = try? await server.send(
                    "DELETE", "/api/recordings/\(id)", body: nil as NotesServer.Empty?, as: NotesServer.Empty.self)
            }
        }
    }

    // MARK: Checking

    private struct Status: Decodable {
        struct Row: Decodable {
            let id: String
            let claimedAt: Date?
            let processedAt: Date?
        }
        let homeMac: HomeMac?
        let recordings: [Row]
    }

    /// Asks the server how far each clip has got, deletes the ones the Mac
    /// has, and retries uploads that failed.
    func check() async {
        guard let server = account?.server else { return }
        uploadWaiting()
        let status: Status
        do {
            status = try await server.get("/api/recordings")
        } catch NotesServer.Failure.signedOut {
            account?.signedOut()
            return
        } catch {
            return
        }
        homeMac = status.homeMac
        hasChecked = true
        let rows = Dictionary(status.recordings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in clips.indices {
            guard let row = rows[clips[index].serverId] else { continue }
            clips[index].uploaded = true
            clips[index].server = row.processedAt != nil ? .done : row.claimedAt != nil ? .transcribing : .waiting
            try? FileManager.default.removeItem(at: Self.fileURL(for: clips[index].id))
        }
        // Finished recordings stay listed for a week, like on the server.
        let weekAgo = Date().addingTimeInterval(-7 * 24 * 60 * 60)
        clips.removeAll { $0.server == .done && $0.startedAt < weekAgo }
        save()
    }
}

/// The two ways a clip goes up. While the app is running it sends the clip
/// itself, which starts at once. When iOS is about to suspend the app, what's
/// left goes to a background URLSession, which carries on without the app but
/// starts when iOS chooses: it treats every transfer begun out of sight as
/// one that can wait, often until the app is next opened.
final class Uploads: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let identifier = (Bundle.main.bundleIdentifier ?? "local.hobola.ios") + ".uploads"

    /// Set by the app delegate when iOS wakes the app for finished uploads.
    nonisolated(unsafe) static var backgroundCompletion: (() -> Void)?

    /// Called for the uploads left with iOS: the clip, and the status the server gave.
    private var onFinish: (@Sendable (UUID, Int?) -> Void)?
    /// Waited for before iOS is told its finished uploads have been dealt with.
    private var beforeSleep: (@MainActor @Sendable () async -> Void)?

    private let direct: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        // A stalled upload gives up, so it's tried again rather than waited on.
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 10 * 60
        return URLSession(configuration: configuration)
    }()

    private lazy var system: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    /// Joins the uploads iOS has, which is when it reports the ones that finished.
    func connect(
        onFinish: @escaping @Sendable (UUID, Int?) -> Void,
        beforeSleep: @escaping @MainActor @Sendable () async -> Void
    ) {
        self.onFinish = onFinish
        self.beforeSleep = beforeSleep
        _ = system
    }

    private func request(for clip: Recordings.Clip, token: String) -> URLRequest {
        var components = URLComponents(
            url: NotesServer.url("/api/recordings/\(clip.serverId)"), resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "startedAt", value: String(Int64(clip.startedAt.timeIntervalSince1970 * 1000))),
            URLQueryItem(name: "durationSeconds", value: String(format: "%.2f", clip.duration)),
        ]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        return request
    }

    /// Sends a clip now. Returns the server's status, or nil if it didn't get there.
    func send(_ clip: Recordings.Clip, file: URL, token: String) async -> Int? {
        do {
            let (_, response) = try await direct.upload(for: request(for: clip, token: token), fromFile: file)
            return (response as? HTTPURLResponse)?.statusCode
        } catch {
            return nil
        }
    }

    /// Leaves a clip for iOS to send.
    func leave(_ clip: Recordings.Clip, file: URL, token: String) {
        let task = system.uploadTask(with: request(for: clip, token: token), fromFile: file)
        task.taskDescription = clip.id.uuidString
        task.resume()
    }

    /// Stops the upload of a clip left with iOS, for the app to send itself.
    func takeBack(_ id: UUID) async {
        await system.allTasks.filter { $0.taskDescription == id.uuidString }.forEach { $0.cancel() }
    }

    func cancel(_ id: UUID) {
        system.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == id.uuidString }.forEach { $0.cancel() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let status = error == nil ? (task.response as? HTTPURLResponse)?.statusCode : nil
        onFinish?(id, status)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        // After the main actor has dealt with the uploads reported just before this.
        Task { @MainActor in
            await beforeSleep?()
            Self.backgroundCompletion?()
            Self.backgroundCompletion = nil
        }
    }
}
