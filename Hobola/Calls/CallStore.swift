import AVFoundation
import Foundation

/// Which side of a call an utterance came from.
enum CallTrack: String, Codable, Sendable {
    /// The owner's microphone.
    case mic
    /// What the call apps played: everyone else on the call.
    case remote
}

/// One recorded call. Its two tracks are saved whole, apart from the
/// per-utterance clips the transcript uses:
///
///     Calls/2026-11-09/101502-1a2b3c4d/mic.m4a
///     Calls/2026-11-09/101502-1a2b3c4d/remote.m4a
///
/// Both start at `startedAt`, so they line up when played together.
struct CallRecord: Codable, Identifiable, Hashable, Sendable {
    let id: String
    /// What the call was on, such as `Zoom` or `Google Meet`.
    var title: String
    /// Bundle IDs of the apps on the call.
    var appIDs: [String]
    let startedAt: Date
    /// Nil while the call is being recorded.
    var endedAt: Date?
    /// Where the call played when it started.
    var output: OutputRoute
    /// The call's folder, relative to the data folder.
    let folder: String
    /// Whether the call's audio ever had sound in it. A call with none
    /// usually means the system audio permission is missing.
    var heardRemoteAudio: Bool?
    /// Microphone lines dropped as the call's own audio heard through the speakers.
    var echoesDropped: Int = 0
    /// How many times recording started on this call. Pausing during a call
    /// and resuming continues the same call, in new files: `mic-2.m4a` and
    /// `remote-2.m4a`, which still start at `startedAt`.
    var parts: Int? = nil
    /// Set once the conversation pass has labelled the call's speakers, so
    /// its note waits for the final labels.
    var speakersSettled: Bool? = nil

    /// A call where the microphone was held this briefly and nobody said
    /// anything was an app trying the microphone, not a call, and is thrown
    /// away when it ends. Measured to the last time the app held the
    /// microphone, not to the end of the grace period after it.
    static let blipSeconds: TimeInterval = 10

    static func isBlip(duration: TimeInterval, lines: Int) -> Bool {
        lines == 0 && duration < blipSeconds
    }

    var folderURL: URL { TranscriptStore.dataURL.appendingPathComponent(folder, isDirectory: true) }
    var micURL: URL { file("mic") }
    var remoteURL: URL { file("remote") }

    private func file(_ name: String) -> URL {
        let part = parts ?? 1
        return folderURL.appendingPathComponent(part > 1 ? "\(name)-\(part).m4a" : "\(name).m4a")
    }

    static func new(title: String, appIDs: [String], output: OutputRoute, at date: Date = Date()) -> CallRecord {
        let id = UUID().uuidString
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd/HHmmss"
        return CallRecord(
            id: id, title: title, appIDs: appIDs, startedAt: date, endedAt: nil, output: output,
            folder: "Calls/\(formatter.string(from: date))-\(id.prefix(8).lowercased())")
    }
}

/// Every recorded call, in `calls.json` next to the recordings.
actor CallStore {
    static let fileURL = TranscriptStore.dataURL.appendingPathComponent("calls.json")

    private(set) var calls: [CallRecord] = CallStore.load()

    func save(_ call: CallRecord) throws {
        if let index = calls.firstIndex(where: { $0.id == call.id }) {
            calls[index] = call
        } else {
            calls.append(call)
        }
        try FileManager.default.createDirectory(
            at: Self.fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.encoder.encode(calls).write(to: Self.fileURL, options: .atomic)
    }

    /// Forgets a call and deletes its audio.
    func remove(_ call: CallRecord) throws {
        calls.removeAll { $0.id == call.id }
        try? FileManager.default.removeItem(at: call.folderURL)
        try Self.encoder.encode(calls).write(to: Self.fileURL, options: .atomic)
    }

    /// Read straight from disk, for the segmenter and note writer.
    nonisolated static func load() -> [CallRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        return (try? decoder.decode([CallRecord].self, from: data)) ?? []
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

/// Writes one side of a call to a 16 kHz mono .m4a as it's recorded. A
/// track whose capture restarted, such as the microphone after a device
/// change, is padded with silence over the gap so it stays in line with the
/// clock and the other track.
final class CallTrackWriter {
    private var file: AVAudioFile?
    private let start: Date
    private(set) var written = 0

    init(url: URL, start: Date) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: AudioCapture.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 32_000,
        ]
        file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        self.start = start
    }

    /// Silence to add before a chunk that began at `chunkStart`. Small
    /// differences are clock drift, not gaps, and are left alone.
    static func padding(written: Int, chunkStart: Date, trackStart: Date, rate: Double = AudioCapture.sampleRate) -> Int {
        let expected = Int(chunkStart.timeIntervalSince(trackStart) * rate)
        let gap = expected - written
        return gap > Int(rate / 2) ? gap : 0
    }

    /// How many samples of a chunk that began at `chunkStart` came before
    /// the track did. They are left out, so the track stays in line with the other.
    static func early(chunkStart: Date, trackStart: Date, rate: Double = AudioCapture.sampleRate) -> Int {
        max(Int((trackStart.timeIntervalSince(chunkStart) * rate).rounded()), 0)
    }

    func append(_ samples: [Float], at date: Date) {
        let early = Self.early(chunkStart: date, trackStart: start)
        if early > 0 {
            write(Array(samples.dropFirst(early)))
            return
        }
        let silence = Self.padding(written: written, chunkStart: date, trackStart: start)
        if silence > 0 { write([Float](repeating: 0, count: silence)) }
        write(samples)
    }

    private func write(_ samples: [Float]) {
        guard let file, !samples.isEmpty,
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count)),
            let channel = buffer.floatChannelData?[0]
        else { return }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        do {
            try file.write(from: buffer)
            written += samples.count
        } catch {
            print("Couldn't write call audio: \(error)")
        }
    }

    /// Finishes the file. Releasing it writes the end of the .m4a.
    func close() {
        file = nil
    }
}
