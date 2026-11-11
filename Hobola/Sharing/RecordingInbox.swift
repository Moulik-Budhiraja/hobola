import Foundation
import Observation

/// Recordings from the iPhone, waiting on the server for the home Mac. When
/// this is the home Mac it downloads each one, transcribes it like audio it
/// heard itself, and tells the server, which then deletes its copy. The audio
/// stays here with the rest.
@MainActor
@Observable
final class RecordingInbox {
    struct Waiting: Decodable, Hashable {
        let id: String
        let startedAt: Date
        let durationSeconds: Double
        let bytes: Int
    }

    struct HomeMac: Decodable, Hashable {
        let id: String
        let name: String
    }

    private struct Inbox: Decodable {
        let home: Bool
        let homeMac: HomeMac?
        let recordings: [Waiting]
    }

    /// Whether this Mac transcribes the iPhone's recordings. Nil until the server says.
    private(set) var isHome: Bool?
    private(set) var homeMac: HomeMac?
    /// Recordings on the server this Mac hasn't finished.
    private(set) var waiting: [Waiting] = []
    private(set) var current: Waiting?
    private(set) var lastError: String?

    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var task: Task<Void, Never>?

    static let folderURL = TranscriptStore.dataURL.appendingPathComponent("Incoming", isDirectory: true)
    /// Recordings transcribed here whose server copy may not be deleted yet.
    private static let doneURL = TranscriptStore.dataURL.appendingPathComponent("recordings-done.json")

    private var done: Set<String> = {
        guard let data = try? Data(contentsOf: doneURL),
            let ids = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return Set(ids)
    }()

    private func saveDone() {
        try? JSONEncoder().encode(done.sorted()).write(to: Self.doneURL, options: .atomic)
    }

    /// Asks the server for recordings and starts on them, unless it's busy.
    func check(_ server: NotesServer) async {
        guard task == nil else { return }
        let inbox: Inbox
        do {
            inbox = try await server.get("/api/mac/recordings")
        } catch {
            lastError = error.localizedDescription
            return
        }
        isHome = inbox.home
        homeMac = inbox.homeMac
        waiting = inbox.recordings
        guard !waiting.isEmpty else { return }
        task = Task { [weak self] in
            await self?.work(through: inbox.recordings, server: server)
            self?.task = nil
        }
    }

    /// Makes this Mac the one that transcribes the iPhone's recordings.
    func makeHome(_ server: NotesServer) async {
        do {
            _ = try await server.send("POST", "/api/mac/home", body: NotesServer.Empty(), as: NotesServer.Empty.self)
            await check(server)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func work(through recordings: [Waiting], server: NotesServer) async {
        for recording in recordings {
            current = recording
            defer { current = nil }
            do {
                if !done.contains(recording.id) {
                    try await transcribe(recording, server: server)
                    done.insert(recording.id)
                    saveDone()
                }
                _ = try await server.send(
                    "POST", "/api/mac/recordings/\(recording.id)/done", body: NotesServer.Empty(),
                    as: NotesServer.Empty.self)
                done.remove(recording.id)
                saveDone()
                waiting.removeAll { $0.id == recording.id }
                lastError = nil
            } catch AppModel.RecordingError.modelsLoading {
                return
            } catch {
                lastError = error.localizedDescription
                return
            }
        }
    }

    /// Deletes recordings left here by a run that was cut off, for Forget.
    /// The one being transcribed now deletes itself when it finishes.
    func removeLeftovers() {
        let fm = FileManager.default
        for file in (try? fm.contentsOfDirectory(at: Self.folderURL, includingPropertiesForKeys: nil)) ?? []
        where file.deletingPathExtension().lastPathComponent != current?.id {
            try? fm.removeItem(at: file)
        }
    }

    private func transcribe(_ recording: Waiting, server: NotesServer) async throws {
        guard let model else { throw AppModel.RecordingError.modelsLoading }
        try FileManager.default.createDirectory(at: Self.folderURL, withIntermediateDirectories: true)
        let local = Self.folderURL.appendingPathComponent("\(recording.id).m4a")
        if !FileManager.default.fileExists(atPath: local.path) {
            let downloaded = try await server.download("/api/mac/recordings/\(recording.id)/audio")
            try FileManager.default.moveItem(at: downloaded, to: local)
        }
        // Each utterance keeps its own audio, like the ones heard here, so
        // the whole recording goes whether or not this works. A failed one
        // is fetched again.
        defer { try? FileManager.default.removeItem(at: local) }
        let added = try await model.transcribeRecording(
            at: local, id: recording.id, startedAt: recording.startedAt, duration: recording.durationSeconds)
        print("iPhone recording \(recording.id): \(added) utterances")
    }
}
