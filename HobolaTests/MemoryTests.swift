import AVFoundation
import AppKit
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

    func testAFileThatIsntAudioCantBeRead() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("reader-\(UUID().uuidString).m4a")
        try Data("not audio".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertThrowsError(try RecordingReader(url: url))
    }
}
