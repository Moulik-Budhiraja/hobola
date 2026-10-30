import Foundation
import Observation

/// What the iPhone and the watch recorded, on its way to the home Mac. Each file uploads to
/// the server's holding zone in the background, even after the app is closed.
/// The phone deletes each file as soon as the server has it, and the server
/// deletes its copy once the Mac has transcribed it.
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

        var serverId: String { id.uuidString.lowercased() }
    }

    enum ServerState: String, Codable {
        case waiting, transcribing, done
    }

    /// Everything recorded between pressing record and stop.
    struct Session: Identifiable, Hashable {
        let id: UUID
        let clips: [Clip]

        var startedAt: Date { clips.map(\.startedAt).min() ?? .distantPast }
        var duration: TimeInterval { clips.reduce(0) { $0 + $1.duration } }
        var isDone: Bool { clips.allSatisfy { $0.server == .done } }
    }

    struct HomeMac: Decodable, Hashable {
        let id: String
        let name: String
    }

    private(set) var clips: [Clip] = []
    /// Clips uploading right now.
    private(set) var uploading: Set<UUID> = []
    /// The Mac that transcribes them, as of the last check. Nil when there's none.
    private(set) var homeMac: HomeMac?
    private(set) var hasChecked = false

    @ObservationIgnored weak var account: Account?
    @ObservationIgnored private var watch: WatchLink?
    @ObservationIgnored private lazy var uploads = Uploads { [weak self] id, status in
        Task { @MainActor in self?.finished(id, status: status) }
    }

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
        watch = WatchLink { [weak self] clip in
            Task { @MainActor in
                self?.add(id: clip.id, sessionId: clip.sessionId, startedAt: clip.startedAt, duration: clip.duration)
            }
        }
    }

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

    /// A finished file from the recorder or the watch.
    func add(id: UUID, sessionId: UUID, startedAt: Date, duration: TimeInterval) {
        let url = Self.fileURL(for: id)
        // The watch can send a file twice. Once the first has gone up, the second isn't needed.
        if let clip = clips.first(where: { $0.id == id }) {
            if clip.uploaded { try? FileManager.default.removeItem(at: url) }
            return
        }
        guard duration >= 1, FileManager.default.fileExists(atPath: url.path) else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        clips.append(Clip(id: id, sessionId: sessionId, startedAt: startedAt, duration: duration))
        save()
        uploadWaiting()
    }

    /// Deletes a recording here and on the server, before the Mac has it or after.
    func discard(_ session: Session) {
        let ids = Set(session.clips.map(\.id))
        clips.removeAll { ids.contains($0.id) }
        save()
        for clip in session.clips {
            uploads.cancel(clip.id)
            try? FileManager.default.removeItem(at: Self.fileURL(for: clip.id))
        }
        guard let server = account?.server else { return }
        Task {
            for clip in session.clips where clip.server != .done {
                _ = try? await server.send(
                    "DELETE", "/api/recordings/\(clip.serverId)", body: nil as NotesServer.Empty?,
                    as: NotesServer.Empty.self)
            }
        }
    }

    // MARK: Uploading

    /// Starts uploads for every clip that hasn't gone up and isn't going now.
    func uploadWaiting() {
        guard let token = ServerToken.load() else { return }
        uploads.inFlight { [weak self] ids in
            Task { @MainActor in
                guard let self else { return }
                self.uploading = ids
                for clip in self.clips where !clip.uploaded && !ids.contains(clip.id) {
                    self.uploads.start(clip, file: Self.fileURL(for: clip.id), token: token)
                    self.uploading.insert(clip.id)
                }
            }
        }
    }

    private func finished(_ id: UUID, status: Int?) {
        uploading.remove(id)
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return }
        if status.map({ (200..<300).contains($0) }) == true {
            clips[index].uploaded = true
            clips[index].server = clips[index].server ?? .waiting
            save()
            // The server only answers once the file is saved there.
            try? FileManager.default.removeItem(at: Self.fileURL(for: id))
        } else if status == 401 {
            account?.signedOut()
        }
        // Anything else is tried again on the next check.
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

    func removeAll() {
        for clip in clips {
            uploads.cancel(clip.id)
            try? FileManager.default.removeItem(at: Self.fileURL(for: clip.id))
        }
        clips = []
        save()
    }
}

/// A background URLSession, so uploads carry on after the app is suspended.
/// The clip ID rides along as the task's description.
final class Uploads: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let identifier = "dev.moulik.hobola.ios.uploads"

    private let onFinish: @Sendable (UUID, Int?) -> Void
    /// Set by the app delegate when iOS wakes the app for finished uploads.
    nonisolated(unsafe) static var backgroundCompletion: (() -> Void)?

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.allowsCellularAccess = true
        return URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }()

    init(onFinish: @escaping @Sendable (UUID, Int?) -> Void) {
        self.onFinish = onFinish
        super.init()
        _ = session
    }

    func start(_ clip: Recordings.Clip, file: URL, token: String) {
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
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = clip.id.uuidString
        task.resume()
    }

    func cancel(_ id: UUID) {
        session.getAllTasks { tasks in
            tasks.filter { $0.taskDescription == id.uuidString }.forEach { $0.cancel() }
        }
    }

    /// The clips uploading now.
    func inFlight(_ handler: @escaping @Sendable (Set<UUID>) -> Void) {
        session.getAllTasks { tasks in
            handler(Set(tasks.filter { $0.state == .running || $0.state == .suspended }.compactMap {
                $0.taskDescription.flatMap(UUID.init(uuidString:))
            }))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let id = task.taskDescription.flatMap(UUID.init(uuidString:)) else { return }
        let status = error == nil ? (task.response as? HTTPURLResponse)?.statusCode : nil
        onFinish(id, status)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            Self.backgroundCompletion?()
            Self.backgroundCompletion = nil
        }
    }
}
