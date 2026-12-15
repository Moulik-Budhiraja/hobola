import AVFoundation
import AppKit
import CryptoKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// Recordings brought in by hand: audio files chosen in Settings or dropped
/// on the window. Each is copied in, transcribed like a recording from the
/// iPhone, and sorted into notes with everything else. Every utterance keeps
/// its own audio, so the file can be deleted afterwards.
@MainActor
@Observable
final class RecordingImports {
    enum Status: Equatable {
        case idle
        /// Which of the files it's on, and how far through that one.
        case importing(file: Int, of: Int, progress: Double)
        /// Lines added, and files that were already here.
        case done(lines: Int, alreadyImported: Int)
        case failed(String)
    }

    private(set) var status: Status = .idle
    @ObservationIgnored private var queue: [URL] = []
    @ObservationIgnored private var task: Task<Void, Never>?

    var isImporting: Bool {
        if case .importing = status { true } else { false }
    }

    /// "40%", "2 of 3 · 40%", "12 lines", or what went wrong.
    var summary: String? { Self.summary(status) }

    nonisolated static func summary(_ status: Status) -> String? {
        switch status {
        case .idle: nil
        case .importing(let file, let count, let progress):
            (count > 1 ? "\(file) of \(count) · " : "") + "\(Int((min(max(progress, 0), 1) * 100).rounded(.down)))%"
        case .done(let lines, let alreadyImported):
            lines == 0 ? (alreadyImported > 0 ? "Already imported" : "No new lines") : "\(lines) line\(lines == 1 ? "" : "s")"
        case .failed(let reason): reason
        }
    }

    nonisolated static func isAudio(_ url: URL) -> Bool {
        url.isFileURL && UTType(filenameExtension: url.pathExtension)?.conforms(to: .audio) == true
    }

    /// Asks for audio files, as a sheet on the window in front.
    func choose(for model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        let chosen = { [weak self] (response: NSApplication.ModalResponse) in
            guard response == .OK else { return }
            MainActor.assumeIsolated { self?.add(panel.urls, to: model) }
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: chosen) } else { panel.begin(completionHandler: chosen) }
    }

    /// Imports these files one after another, after any already waiting.
    func add(_ urls: [URL], to model: AppModel) {
        queue += urls.filter(Self.isAudio)
        guard task == nil, !queue.isEmpty else { return }
        task = Task { [weak self] in
            await self?.work(model)
            self?.task = nil
        }
    }

    private func work(_ model: AppModel) async {
        var lines = 0
        var alreadyImported = 0
        var failure: String?
        var file = 0
        while !queue.isEmpty {
            let url = queue.removeFirst()
            file += 1
            let count = file + queue.count
            status = .importing(file: file, of: count, progress: 0)
            do {
                let added = try await importFile(url, into: model) { [weak self] progress in
                    // Only whole percents, so the row isn't redrawn for every chunk.
                    let next = Status.importing(file: file, of: count, progress: (progress * 100).rounded(.down) / 100)
                    if self?.status != next { self?.status = next }
                }
                if let added { lines += added } else { alreadyImported += 1 }
            } catch {
                failure = error.localizedDescription
            }
        }
        // Nothing is waiting, so a copy still here was left by a run that was cut off.
        try? FileManager.default.removeItem(at: Self.folderURL)
        status = failure.map(Status.failed) ?? .done(lines: lines, alreadyImported: alreadyImported)
    }

    /// Lines added, or nil when this recording was imported before and its
    /// lines are still here.
    private func importFile(_ url: URL, into model: AppModel, progress: @escaping @MainActor (Double) -> Void) async throws
        -> Int?
    {
        guard let hash = await Task.detached(operation: { Self.hash(of: url) }).value else {
            throw AppModel.RecordingError.unreadable
        }
        let id = "import-\(hash)"
        var done = Set(UserDefaults.standard.stringArray(forKey: Self.doneKey) ?? [])
        // Transcribing it again would replace its lines with new ones, which
        // the notes they were sorted into wouldn't know. One that was cut off
        // partway isn't marked done, and is transcribed again from the start.
        if done.contains(id), model.segments.contains(where: { $0.recordingId == id }) { return nil }

        let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let created = values?.creationDate ?? values?.contentModificationDate ?? Date()
        let duration = (try? AVAudioFile(forReading: url)).map { Double($0.length) / $0.fileFormat.sampleRate } ?? 0

        // Copied in, so the original can go at any time. Not beside the
        // iPhone's recordings: Forget empties that folder, which would take
        // a recording waiting its turn here. What Forget covers is left out
        // of an import as it's transcribed.
        try FileManager.default.createDirectory(at: Self.folderURL, withIntermediateDirectories: true)
        let local = Self.folderURL.appendingPathComponent("\(id).\(url.pathExtension)")
        try? FileManager.default.removeItem(at: local)
        do {
            try FileManager.default.copyItem(at: url, to: local)
        } catch {
            throw AppModel.RecordingError.unreadable
        }
        defer { try? FileManager.default.removeItem(at: local) }

        let added = try await model.transcribeRecording(
            at: local, id: id, startedAt: Self.startDate(created: created, duration: duration), duration: duration,
            progress: progress)
        done.insert(id)
        UserDefaults.standard.set(done.sorted(), forKey: Self.doneKey)
        print("Imported recording \(url.lastPathComponent): \(added) utterances")
        return added
    }

    /// Where a recording is kept while it's imported.
    static let folderURL = TranscriptStore.dataURL.appendingPathComponent("Imports", isDirectory: true)

    /// Recordings imported in full, by ID.
    private static let doneKey = ServerProfile.current.key("importedRecordings")

    /// When the recording started: when its file was made. A file made as
    /// the recording ended, or copied since, would run into the future, so
    /// it ends now at the latest.
    nonisolated static func startDate(created: Date, duration: TimeInterval, now: Date = Date()) -> Date {
        min(created, now.addingTimeInterval(-max(duration, 0)))
    }

    /// Tells one recording from another by what's in the file, so the same
    /// file under another name is the same recording.
    nonisolated static func hash(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let data = try? handle.read(upToCount: 1 << 20), !data.isEmpty {
            hasher.update(data: data)
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

extension View {
    /// Audio files dropped on the window are imported, with Settings opened
    /// to where the progress shows.
    func importsDroppedRecordings(_ model: AppModel, navigation: Navigation) -> some View {
        dropDestination(for: URL.self) { urls, _ in
            let audio = urls.filter(RecordingImports.isAudio)
            guard !audio.isEmpty else { return false }
            model.imports.add(audio, to: model)
            navigation.openSettings(.advanced)
            return true
        }
    }
}
