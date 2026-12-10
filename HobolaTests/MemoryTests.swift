import AVFoundation
import AppKit
import FluidAudio
import XCTest

@testable import Hobola

/// A voice's speech is passed around as pieces of a conversation's audio
/// rather than copied into one array; windows read across them must match
/// the same windows of the copy.
final class SpeechPiecesTests: XCTestCase {
    func testWindowsAcrossPiecesMatchTheJoinedSamples() {
        let audio = (0..<1000).map(Float.init)
        let parts = [audio[10..<50], audio[100..<100], audio[200..<260], audio[300..<301], audio[500..<700]]
        let joined = parts.flatMap { $0 }
        for range in [0..<joined.count, 0..<1, 39..<41, 40..<101, 100..<102, 5..<250, joined.count - 3..<joined.count] {
            XCTAssertEqual(SpeakerRegistry.samples(range, of: parts), Array(joined[range]), "\(range)")
        }
        XCTAssertEqual(SpeakerRegistry.samples(0..<0, of: parts), [])
        XCTAssertEqual(SpeakerRegistry.samples(0..<0, of: []), [])
    }
}

/// Contact pictures are kept small.
final class ContactPhotoTests: XCTestCase {
    func testLargePhotosAreShrunk() throws {
        let side = 1200
        let context = try XCTUnwrap(CGContext(
            data: nil, width: side, height: side / 2, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side / 2))
        let big = try XCTUnwrap(NSBitmapImageRep(cgImage: try XCTUnwrap(context.makeImage()))
            .representation(using: .png, properties: [:]))
        let small = try XCTUnwrap(ContactsBook.small(big))
        let image = try XCTUnwrap(NSBitmapImageRep(data: small))
        XCTAssertEqual(image.pixelsWide, ContactsBook.photoPixels)
        XCTAssertEqual(image.pixelsHigh, ContactsBook.photoPixels / 2)
        XCTAssertNil(ContactsBook.small(Data("not a picture".utf8)))
    }
}

/// Recordings are read a piece at a time rather than decoded whole.
final class RecordingReaderTests: XCTestCase {
    private func write(rate: Double, channels: AVAudioChannelCount, seconds: Double) throws -> (URL, [Float]) {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reader-\(UUID().uuidString).wav")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let frames = AVAudioFrameCount(rate * seconds)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let tone = (0..<Int(frames)).map { Float(sin(Double($0) * 2 * .pi * 220 / rate) * 0.5) }
        for channel in 0..<Int(channels) {
            tone.withUnsafeBufferPointer { buffer.floatChannelData![channel].update(from: $0.baseAddress!, count: tone.count) }
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return (url, tone)
    }

    func testAudioAlreadyAt16kHzComesBackAsItIs() throws {
        let (url, tone) = try write(rate: 16_000, channels: 1, seconds: 3.3)
        defer { try? FileManager.default.removeItem(at: url) }
        let reader = try RecordingReader(url: url)
        XCTAssertEqual(reader.expectedCount, tone.count)
        var read: [Float] = []
        while case let piece = try reader.read(4096), !piece.isEmpty {
            XCTAssertLessThanOrEqual(piece.count, 4096)
            read += piece
        }
        XCTAssertEqual(read.count, tone.count)
        XCTAssertEqual(zip(read, tone).map { abs($0 - $1) }.max() ?? 1, 0, accuracy: 1e-6)
        XCTAssertEqual(try reader.read(4096), [])
    }

    func testOtherRatesAndChannelsComeBackAs16kHzMono() throws {
        let (url, _) = try write(rate: 48_000, channels: 2, seconds: 2.5)
        defer { try? FileManager.default.removeItem(at: url) }
        let samples = try RecordingReader.samples(of: url)
        XCTAssertLessThanOrEqual(abs(samples.count - 40_000), 16)
        // Both channels carry the same tone, so mixing them keeps its level.
        let rms = sqrt(samples[4000..<36000].map { $0 * $0 }.reduce(0, +) / 32000)
        XCTAssertEqual(rms, Float(0.5 / 2.0.squareRoot()), accuracy: 0.02)
    }

    /// A sweep with a little noise, different in each channel, so a dropped,
    /// repeated or shifted sample shows.
    private func writeVaried(_ settings: [String: Any], rate: Double, channels: AVAudioChannelCount, ext: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reader-\(UUID().uuidString).\(ext)")
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels))
        let file = try AVAudioFile(forWriting: url, settings: settings)
        var generator = SystemRandomNumberGenerator()
        for block in 0..<7 {
            let frames = AVAudioFrameCount(rate * 0.73)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            for channel in 0..<Int(channels) {
                for i in 0..<Int(frames) {
                    let t = (Double(block) * Double(frames) + Double(i)) / rate
                    let tone = sin(2 * .pi * (150 + 400 * t) * t + Double(channel))
                    buffer.floatChannelData![channel][i] = Float(0.4 * tone) + Float.random(in: -0.05...0.05, using: &generator)
                }
            }
            try file.write(from: buffer)
        }
        return url
    }

    func testPiecesMatchFluidAudiosWholeFileDecoding() throws {
        let files = [
            try writeVaried(
                [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000],
                rate: 48_000, channels: 2, ext: "m4a"),
            try writeVaried(
                [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
                 AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false],
                rate: 44_100, channels: 1, ext: "wav"),
            try writeVaried(
                [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32_000],
                rate: 16_000, channels: 1, ext: "m4a"),
        ]
        defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
        for url in files {
            let whole = try AudioConverter().resampleAudioFile(url)
            XCTAssertGreaterThan(whole.count, 16_000, url.lastPathComponent)
            for size in [4096, 1000, 77_777] {
                let reader = try RecordingReader(url: url)
                var read: [Float] = []
                while case let piece = try reader.read(size), !piece.isEmpty { read += piece }
                XCTAssertEqual(read.count, whole.count, "\(url.pathExtension) in pieces of \(size)")
                // The resampler works through different block sizes, which moves
                // a few samples by a rounding step (under 1e-6). A dropped,
                // repeated or shifted sample moves them by about 0.1.
                let differing = zip(read, whole).enumerated().filter { abs($0.element.0 - $0.element.1) > 1e-5 }
                XCTAssertTrue(
                    differing.isEmpty,
                    "\(url.pathExtension) in pieces of \(size): \(differing.count) samples differ, first at "
                        + "\(differing.first?.offset ?? -1), largest by \(differing.map { abs($0.element.0 - $0.element.1) }.max() ?? 0)")
            }
        }
    }

    func testAFileThatIsntAudioCantBeRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reader-\(UUID().uuidString).m4a")
        try Data("not audio".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try RecordingReader(url: url))
    }
}

final class AcousticGateTests: XCTestCase {
    private func chunk(amplitude: Float, count: Int = Transcriber.chunkSize) -> [Float] {
        (0..<count).map { i in amplitude * sin(Float(i) * 0.1) }
    }

    func testSilenceStaysClosedAndBuffersPreroll() {
        var gate = AcousticGate(prerollChunks: 4, hangoverChunks: 3, minThreshold: 0.01)
        for _ in 0..<10 {
            if case .silent = gate.process(chunk(amplitude: 0.0001)) {
                // expected
            } else {
                XCTFail("Expected silent")
            }
        }
        XCTAssertFalse(gate.opened)

        // Loud speech opens the gate and replays all 4 preroll chunks.
        let loud = chunk(amplitude: 0.2)
        if case .opened(let preroll, let current) = gate.process(loud) {
            XCTAssertEqual(preroll.count, 4)
            XCTAssertEqual(current.count, loud.count)
        } else {
            XCTFail("Expected gate to open with preroll")
        }
        XCTAssertTrue(gate.opened)
    }

    func testHangoverAndForceOpenPreventCuttingMidUtterance() {
        var gate = AcousticGate(prerollChunks: 2, hangoverChunks: 2, minThreshold: 0.01)
        _ = gate.process(chunk(amplitude: 0.2))
        XCTAssertTrue(gate.opened)

        // While forceOpen is true (VAD says speaking), silence never closes the gate.
        for _ in 0..<5 {
            if case .active = gate.process(chunk(amplitude: 0.0), forceOpen: true) {
                // expected
            } else {
                XCTFail("Expected active while forceOpen is true")
            }
        }

        // Once forceOpen is false, hangover keeps 2 chunks active then closes on the 3rd.
        for _ in 0..<2 {
            if case .active = gate.process(chunk(amplitude: 0.0), forceOpen: false) {} else {
                XCTFail("Expected active during hangover")
            }
        }
        if case .closed = gate.process(chunk(amplitude: 0.0), forceOpen: false) {} else {
            XCTFail("Expected gate to close after hangover")
        }
        XCTAssertFalse(gate.opened)
    }
}

final class CompactStorageTests: XCTestCase {
    func testLibraryLineIsCompact() {
        // SpeakerProfile is boxed behind an 8-byte reference so each Line stays small.
        XCTAssertLessThanOrEqual(MemoryLayout<Library.Line>.stride, 80)
    }

    func testCompactTopicAssignmentRoundTrips() {
        let cases: [(TopicAssignment.Kind, Int?)] = [
            (.topic, 42), (.aside, 7), (.noise, nil), (.topic, 0), (.aside, 999_999),
        ]
        for (kind, topic) in cases {
            let compact = CompactTopicAssignment(kind: kind, topic: topic)
            XCTAssertEqual(compact.kind, kind)
            XCTAssertEqual(compact.topic, topic)
        }
        XCTAssertEqual(MemoryLayout<CompactTopicAssignment>.stride, 8)
    }

    func testFastCompactTopicParserMatchesStandardDecoder() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("compact-topics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let t0 = Date(timeIntervalSince1970: 1_796_455_772)
        let id1 = UUID()
        let id2 = UUID()
        let id3 = UUID()
        let stored = TopicStore.Stored(
            nextTopicId: 3,
            topics: [
                Topic(
                    id: 1, title: "Standup", description: "Daily sync",
                    continues: nil, isClosed: true, firstLineAt: t0, lastLineAt: t0.addingTimeInterval(300),
                    createdAt: t0, updatedAt: t0),
            ],
            assignments: [
                id1.uuidString: TopicAssignment(kind: .topic, topic: 1, note: nil, isManual: true),
                id2.uuidString: TopicAssignment(kind: .aside, topic: 1, note: "Escaped \"quote\" \\ here", isManual: false),
                id3.uuidString: TopicAssignment(kind: .noise, topic: nil, note: "Background", isManual: nil),
            ],
            cuts: [t0.addingTimeInterval(100)],
            lastCut: t0.addingTimeInterval(100))

        let url = dir.appendingPathComponent("topics.json")
        try TopicStore.encoder.encode(stored).write(to: url, options: .atomic)

        let compact = try XCTUnwrap(TopicStore.parseFastCompact(path: url.path))
        XCTAssertEqual(compact.topics, stored.topics)
        XCTAssertEqual(compact.cuts, stored.cuts ?? [])
        XCTAssertEqual(compact.assignments.count, 3)
        XCTAssertEqual(compact.assignments[id1]?.kind, .topic)
        XCTAssertEqual(compact.assignments[id1]?.topic, 1)
        XCTAssertEqual(compact.assignments[id2]?.kind, .aside)
        XCTAssertEqual(compact.assignments[id2]?.topic, 1)
        XCTAssertEqual(compact.assignments[id3]?.kind, .noise)
        XCTAssertNil(compact.assignments[id3]?.topic)
    }

    func testMLWorkerSpawnsProcessesVadAndExitsOnIdle() async throws {
        // Only run when local FluidAudio VAD model is cached on disk.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let vadPath = support.appendingPathComponent(
            "FluidAudio/Models/silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc").path
        guard FileManager.default.fileExists(atPath: vadPath) else {
            throw XCTSkip("Silero VAD model not cached locally")
        }

        setenv("HOBOLA_WORKER_IDLE_SECONDS", "2", 1)
        defer { unsetenv("HOBOLA_WORKER_IDLE_SECONDS") }

        let client = MLWorkerClient()
        let silence = [Float](repeating: 0, count: Transcriber.chunkSize)
        let result = await client.vadProcess(
            streamId: "test", chunk: silence, minSpeech: 0.25, minSilence: 0.8, padding: 0.2)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.wasReset, true)
        XCTAssertLessThan(result?.probability ?? 1, 0.5)
        let runningNow = await client.isLiveWorkerRunning
        XCTAssertTrue(runningNow)

        // Wait past the 2-second idle timeout and verify the worker exits automatically.
        try await Task.sleep(for: .seconds(3))
        let runningAfterIdle = await client.isLiveWorkerRunning
        XCTAssertFalse(runningAfterIdle)
    }

    func testEndToEndSpeechTranscriptionAndSpeakerPassViaWorkers() async throws {
        guard MLWorkerClient.hasLocalLiveModels() else {
            throw XCTSkip("Local FluidAudio live models not cached on disk")
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("e2e-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Synthesize a deterministic English speech clip with macOS `say` and convert to 16 kHz mono Float32 WAV.
        let aiffURL = dir.appendingPathComponent("speech.aiff")
        let wavURL = dir.appendingPathComponent("speech.wav")
        let say = Process()
        say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        say.arguments = ["-o", aiffURL.path, "Hello world, this is a clear voice test for Hobola transcription."]
        try say.run()
        say.waitUntilExit()
        guard say.terminationStatus == 0 else { throw XCTSkip("macOS say command unavailable") }

        let convert = Process()
        convert.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
        convert.arguments = ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", aiffURL.path, wavURL.path]
        try convert.run()
        convert.waitUntilExit()
        XCTAssertEqual(convert.terminationStatus, 0)

        let speechSamples = try AudioConverter().resampleAudioFile(wavURL)
        XCTAssertGreaterThan(speechSamples.count, 16_000)

        setenv("HOBOLA_WORKER_IDLE_SECONDS", "3", 1)
        setenv("HOBOLA_SPEAKER_WORKER_IDLE_SECONDS", "3", 1)
        defer {
            unsetenv("HOBOLA_WORKER_IDLE_SECONDS")
            unsetenv("HOBOLA_SPEAKER_WORKER_IDLE_SECONDS")
        }

        let client = MLWorkerClient()
        let registry = SpeakerRegistry(backend: client, fileURL: dir.appendingPathComponent("speakers.json"))
        let transcriber = Transcriber(
            streamId: "e2e", backend: client, speakers: registry, emitsPartials: false, usesAcousticGate: true)
        await transcriber.reset(streamStartDate: Date())

        // 1. Feed 3 seconds of silence: acoustic gate must stay closed and NEVER spawn ml-worker.
        let silenceChunk = [Float](repeating: 0, count: Transcriber.chunkSize)
        for _ in 0..<12 {
            let events = await transcriber.process(silenceChunk)
            XCTAssertTrue(events.isEmpty)
        }
        let runningDuringSilence = await client.isLiveWorkerRunning
        XCTAssertFalse(runningDuringSilence, "ml-worker must not spawn during silence")

        // 2. Feed real speech + 2 seconds of trailing silence so VAD closes the utterance.
        var utterances: [Utterance] = []
        let paddedSpeech = speechSamples + [Float](repeating: 0, count: 32_000)
        var offset = 0
        while offset < paddedSpeech.count {
            let end = min(offset + Transcriber.chunkSize, paddedSpeech.count)
            let events = await transcriber.process(Array(paddedSpeech[offset..<end]))
            for event in events {
                if case .utterance(let u) = event { utterances.append(u) }
            }
            offset = end
        }
        let flushed = await transcriber.flush()
        for event in flushed {
            if case .utterance(let u) = event { utterances.append(u) }
        }

        let combinedText = utterances.map(\.text).joined(separator: " ").lowercased()
        XCTAssertFalse(utterances.isEmpty, "Expected at least one transcribed utterance from speech audio")
        XCTAssertTrue(
            combinedText.contains("hello") || combinedText.contains("world") || combinedText.contains("voice"),
            "Unexpected transcription output: \(combinedText)")

        // 3. Wait past the 3-second idle timeout and verify ml-worker exits cleanly.
        try await Task.sleep(for: .seconds(4))
        let runningAfterSpeechIdle = await client.isLiveWorkerRunning
        XCTAssertFalse(runningAfterSpeechIdle, "ml-worker should exit after idle timeout")

        // 4. Verify SpeakerPass runs in speaker-worker and exits cleanly after idle timeout.
        let pass = SpeakerPass(backend: client, registry: registry)
        let seg = TranscriptSegment(
            id: UUID(), start: Date().addingTimeInterval(-5), end: Date(),
            text: combinedText, confidence: 0.9, audioFile: wavURL.lastPathComponent,
            words: utterances.first?.words)
        let heard = await pass.listen([seg], audio: [seg.id: wavURL])
        XCTAssertNotNil(heard, "speaker-worker should return diarization output")
        XCTAssertFalse(heard?.voices.isEmpty ?? true, "Expected at least one voice from SpeakerPass")

        try await Task.sleep(for: .seconds(4))
        let speakerRunningAfterIdle = await client.isSpeakerWorkerRunning
        XCTAssertFalse(speakerRunningAfterIdle, "speaker-worker should exit after idle timeout")
    }
}
