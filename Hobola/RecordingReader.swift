import AVFoundation

/// Reads an audio file as 16 kHz mono a piece at a time, so a long recording
/// is never all in memory at once. Decoding a whole hour at 48 kHz would take
/// over a gigabyte. The samples come out as FluidAudio's `resampleAudioFile`
/// gives them: the channels mixed down, then resampled at its quality. One
/// task reads it at a time.
final class RecordingReader: @unchecked Sendable {
    enum ReadError: Error {
        case unsupportedFormat
        case conversionFailed(Error?)
    }

    private let file: AVAudioFile
    /// The file's own rate, one channel.
    private let mono: AVAudioFormat
    private let output: AVAudioFormat
    /// Mixes the file's channels down, when it has more than one.
    private let mixer: AVAudioConverter?
    /// Resamples to 16 kHz, when the file is at another rate.
    private let resampler: AVAudioConverter?
    private var pending: [Float] = []
    private var readAny = false
    private var fileEnded = false
    private var finished = false

    /// About how many samples the whole file gives.
    let expectedCount: Int

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        guard
            let mono = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate, channels: 1, interleaved: false),
            let output = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: AudioCapture.sampleRate, channels: 1, interleaved: false)
        else { throw ReadError.unsupportedFormat }
        self.mono = mono
        self.output = output
        if format.channelCount == 1 && format.commonFormat == .pcmFormatFloat32 && !format.isInterleaved {
            mixer = nil
        } else {
            guard let mixer = AVAudioConverter(from: format, to: mono) else { throw ReadError.unsupportedFormat }
            self.mixer = mixer
        }
        if format.sampleRate == AudioCapture.sampleRate {
            resampler = nil
        } else {
            guard let resampler = AVAudioConverter(from: mono, to: output) else { throw ReadError.unsupportedFormat }
            resampler.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering
            resampler.sampleRateConverterQuality = AVAudioQuality.max.rawValue
            self.resampler = resampler
        }
        expectedCount = Int((Double(file.length) * AudioCapture.sampleRate / format.sampleRate).rounded())
    }

    /// The next `count` samples, fewer at the end of the file, and none after it.
    func read(_ count: Int) throws -> [Float] {
        while pending.count < count && !finished {
            pending += try nextPiece()
        }
        let taken = Array(pending.prefix(count))
        pending.removeFirst(taken.count)
        return taken
    }

    /// The whole file, for short recordings.
    static func samples(of url: URL) throws -> [Float] {
        let reader = try RecordingReader(url: url)
        var all: [Float] = []
        all.reserveCapacity(reader.expectedCount)
        while true {
            let piece = try reader.read(Int(AudioCapture.sampleRate) * 60)
            if piece.isEmpty { return all }
            all += piece
        }
    }

    /// About a second of 16 kHz audio.
    private func nextPiece() throws -> [Float] {
        guard let resampler else {
            guard let buffer = try readMono() else {
                finished = true
                return []
            }
            return Self.floats(buffer)
        }
        let ratio = AudioCapture.sampleRate / file.processingFormat.sampleRate
        let capacity = AVAudioFrameCount((Double(Self.readFrames(file.processingFormat)) * ratio).rounded(.up)) + 1024
        guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else {
            throw ReadError.unsupportedFormat
        }
        var readError: Error?
        var error: NSError?
        let status = resampler.convert(to: out, error: &error) { _, inputStatus in
            do {
                if let buffer = try self.readMono() {
                    inputStatus.pointee = .haveData
                    return buffer
                }
            } catch {
                readError = error
            }
            inputStatus.pointee = .endOfStream
            return nil
        }
        if let readError { throw readError }
        switch status {
        case .error: throw ReadError.conversionFailed(error)
        case .endOfStream: finished = true
        default: break
        }
        return Self.floats(out)
    }

    /// The next piece of the file at its own rate, mixed to one channel, or
    /// nil at the end.
    private func readMono() throws -> AVAudioPCMBuffer? {
        guard !fileEnded, file.framePosition < file.length else {
            fileEnded = true
            return nil
        }
        let format = file.processingFormat
        let frames = AVAudioFrameCount(min(Self.readFrames(format), Int(file.length - file.framePosition)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw ReadError.unsupportedFormat
        }
        do {
            try file.read(into: buffer)
        } catch {
            // The length of AAC and MP3 files is an estimate, and reading the
            // last few hundred frames it promises can throw. Whatever came
            // before is the whole recording.
            if !readAny { throw error }
            fileEnded = true
            return nil
        }
        readAny = true
        guard buffer.frameLength > 0 else {
            fileEnded = true
            return nil
        }
        guard let mixer else { return buffer }
        guard let mixed = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: buffer.frameLength) else {
            throw ReadError.unsupportedFormat
        }
        var given = false
        var error: NSError?
        let status = mixer.convert(to: mixed, error: &error) { _, inputStatus in
            guard !given else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            given = true
            inputStatus.pointee = .haveData
            return buffer
        }
        // Ready for the next piece, as a new converter would be.
        mixer.reset()
        if status == .error { throw ReadError.conversionFailed(error) }
        return mixed
    }

    private static func readFrames(_ format: AVAudioFormat) -> Int { max(4096, Int(format.sampleRate)) }

    private static func floats(_ buffer: AVAudioPCMBuffer) -> [Float] {
        guard let data = buffer.floatChannelData, buffer.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: data[0], count: Int(buffer.frameLength)))
    }
}
