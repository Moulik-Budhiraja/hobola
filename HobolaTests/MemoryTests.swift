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
