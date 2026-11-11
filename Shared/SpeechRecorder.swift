import AVFoundation
import Accelerate
import os

/// Listens to the microphone all the time but keeps only the stretches where
/// someone is talking, as 16 kHz AAC files. Most of a day is quiet, so most of
/// the time nothing is encoded, written or sent, which is what lets the watch
/// record all day.
///
/// Loudness is measured against a noise floor that follows the room. A clip
/// starts once it's been louder than the floor for a moment, with the second
/// or two before it included so the first word isn't cut. Quiet within a
/// clip is kept, but a clip ends after `closeAfterQuiet` of it, and the quiet
/// tail is left out. Each clip has its own start time, so the Mac can place
/// it in the day.
///
/// The Mac does real speech detection afterwards, so this errs towards
/// keeping too much: anything it lets through is only a little wasted space.
final class SpeechRecorder: @unchecked Sendable {
    struct Clip: Sendable {
        let id: UUID
        let url: URL
        let startedAt: Date
        let duration: TimeInterval
    }

    struct Tuning {
        /// A clip ends after this long without talking.
        var closeAfterQuiet: TimeInterval = 20
        /// Longer clips are split, so a long conversation goes up in pieces.
        var maxClip: TimeInterval = 10 * 60
        /// Kept from before talking was detected.
        var preroll: TimeInterval = 2
        /// How long it must be loud before a clip starts.
        var startAfterLoud: TimeInterval = 0.3
        /// Decibels above the noise floor that count as talking.
        var margin: Float = 8
        /// Never treat anything quieter than this (dBFS) as talking.
        var minimumLevel: Float = -58
        var bitRate = 32_000
    }

    static let fileRate: Double = 16_000

    /// Called when a clip is finished: on a background thread while
    /// listening, and on the caller's thread, before it returns, from `stop`.
    var onClip: (@Sendable (Clip) -> Void)?
    /// 0 to 1, called on a background thread a few times a second, only
    /// while `reportsLevel` is on.
    var onLevel: (@Sendable (Float) -> Void)?
    /// Called on the main thread when the engine stopped by itself, such as
    /// when the microphone changed. Starting again usually works.
    var onStopped: (@Sendable () -> Void)?

    private let folder: URL
    private let tuning: Tuning
    private let lock = NSLock()
    private var engine: AVAudioEngine?
    private var configObserver: NSObjectProtocol?

    // Everything below is only touched from the tap, which runs serially,
    // or after the tap is removed.
    private var holding = false
    private var holdUntil: Date?
    private var levels = false
    private var floor: Float = -50
    private var loudFor: TimeInterval = 0
    private var quietFor: TimeInterval = 0
    private var preroll: [(buffer: AVAudioPCMBuffer, date: Date)] = []
    /// Quiet after talking, held back until talking resumes or the clip ends.
    private var tail: [AVAudioPCMBuffer] = []
    private var writer: Writer?
    private var lastLevel = Date.distantPast
    /// When the last buffer ended, to notice the system not delivering audio.
    private var lastEnd: Date?
    private var missedTotal: TimeInterval = 0

    private static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.moulik.hobola", category: "speech")

    private final class Writer {
        let id: UUID
        let url: URL
        let startedAt: Date
        let file: AVAudioFile
        var converter: AVAudioConverter?
        var frames: AVAudioFramePosition = 0
        /// Audio that couldn't be kept is logged once a clip, not once a buffer.
        private var hasFailed = false

        private func failed(_ reason: String) {
            guard !hasFailed else { return }
            hasFailed = true
            SpeechRecorder.log.error("Losing audio in \(self.id, privacy: .public): \(reason, privacy: .public)")
        }

        init(id: UUID, url: URL, startedAt: Date, bitRate: Int) throws {
            self.id = id
            self.url = url
            self.startedAt = startedAt
            file = try AVAudioFile(
                forWriting: url,
                settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: SpeechRecorder.fileRate,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: bitRate,
                ],
                commonFormat: .pcmFormatFloat32, interleaved: false)
        }

        var duration: TimeInterval { Double(frames) / SpeechRecorder.fileRate }

        func write(_ buffer: AVAudioPCMBuffer) {
            let target = file.processingFormat
            if converter?.inputFormat != buffer.format {
                converter = AVAudioConverter(from: buffer.format, to: target)
            }
            guard let converter else { return failed("no converter from \(buffer.format)") }
            let ratio = target.sampleRate / buffer.format.sampleRate
            let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
            guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
                return failed("no buffer")
            }
            var consumed = false
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }
            if status == .error { return failed("converting: \(error?.localizedDescription ?? "unknown")") }
            guard output.frameLength > 0 else { return }
            do {
                try file.write(from: output)
                frames += AVAudioFramePosition(output.frameLength)
            } catch {
                // A full disk, mostly.
                failed("writing: \(error.localizedDescription)")
            }
        }
    }

    init(folder: URL, tuning: Tuning = Tuning()) {
        self.folder = folder
        self.tuning = tuning
    }

    /// While holding, the microphone stays on but nothing is kept, such as
    /// when the Mac or the phone is already recording the same room.
    var isHolding: Bool {
        get { lock.withLock { holding } }
        set { lock.withLock { holding = newValue } }
    }

    /// Holds until this time, then keeps again by itself, so whoever sets it
    /// needn't wake up to undo it. Nil doesn't hold.
    var holdsUntil: Date? {
        get { lock.withLock { holdUntil } }
        set { lock.withLock { holdUntil = newValue } }
    }

    /// Whether `onLevel` is called. Off while nobody is looking, so the
    /// recorder doesn't wake anything else up.
    var reportsLevel: Bool {
        get { lock.withLock { levels } }
        set { lock.withLock { levels = newValue } }
    }

    var isRunning: Bool { engine != nil }

    /// Seconds the microphone was on but no audio arrived, such as when the
    /// system suspended the app. Counts up for the life of the recorder.
    var missed: TimeInterval { lock.withLock { missedTotal } }

    /// Starts listening. The audio session must already be active.
    func start() throws {
        stop()
        let engine = AVAudioEngine()
        var failure: Error?
        let exception = HBLCatchException {
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                failure = RecorderError.noMicrophone
                return
            }
            // Big buffers mean the watch wakes less often.
            input.installTap(onBus: 0, bufferSize: 8192, format: nil) { [weak self] buffer, _ in
                self?.process(buffer)
            }
            engine.prepare()
            do {
                try engine.start()
            } catch {
                failure = error
            }
        }
        if let error = exception.map({ RecorderError.engine($0.reason ?? $0.name.rawValue) }) ?? failure {
            Self.release(engine)
            throw error
        }
        self.engine = engine
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            guard let engine, !engine.isRunning else { return }
            self?.onStopped?()
        }
    }

    /// Stops listening and finishes the clip in progress.
    func stop() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        if let engine {
            _ = HBLCatchException {
                engine.inputNode.removeTap(onBus: 0)
                engine.stop()
            }
            Self.release(engine)
        }
        engine = nil
        // The tap has been removed, so nothing else touches the writer now.
        let last = lock.withLock {
            let clip = endClip()
            preroll = []
            loudFor = 0
            lastEnd = nil
            return clip
        }
        // Handed over without the lock, because whoever takes it on this
        // thread may ask the recorder something, which needs the lock.
        if let last { onClip?(last) }
    }

    /// Core Audio can still call into a stopped engine for a moment.
    private static func release(_ engine: AVAudioEngine) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { _ = engine }
    }

    // MARK: - Listening

    private func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }

        let rate = buffer.format.sampleRate
        let frames = Int(buffer.frameLength)
        guard rate > 0, frames > 0, let samples = buffer.floatChannelData?[0] else { return }
        let seconds = Double(frames) / rate
        let now = Date()
        let start = now.addingTimeInterval(-seconds)
        if let lastEnd, start.timeIntervalSince(lastEnd) > 1 {
            missedTotal += start.timeIntervalSince(lastEnd)
        }
        lastEnd = now

        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(frames))
        let level = 20 * log10(max(rms, 1e-7))
        // The floor drops to quiet at once and creeps up slowly, so talking
        // doesn't become the floor but a noisier room does, in a minute or two.
        floor = level < floor ? level : floor + Float(seconds) * 0.15
        let loud = level > max(floor + tuning.margin, tuning.minimumLevel)

        if levels, start.timeIntervalSince(lastLevel) > 0.2 {
            lastLevel = start
            onLevel?(max(0, min(1, (level + 60) / 60)))
        }

        if holding || holdUntil.map({ start < $0 }) == true {
            finishClip()
            preroll = []
            loudFor = 0
            return
        }

        guard let writer else {
            preroll.append((copy(buffer), start))
            while let first = preroll.first, start.timeIntervalSince(first.date) > tuning.preroll {
                preroll.removeFirst()
            }
            loudFor = loud ? loudFor + seconds : 0
            if loudFor >= tuning.startAfterLoud {
                startClip(at: preroll.first?.date ?? start)
            }
            return
        }

        if loud {
            tail.forEach(writer.write)
            tail = []
            quietFor = 0
            writer.write(buffer)
        } else {
            quietFor += seconds
            tail.append(copy(buffer))
            if quietFor >= tuning.closeAfterQuiet {
                finishClip()
                return
            }
        }
        if writer.duration >= tuning.maxClip {
            // Carry straight on in a new file, so nothing is lost at the cut.
            let next = Date()
            finishClip()
            startClip(at: next)
        }
    }

    private func startClip(at date: Date) {
        let id = UUID()
        let url = folder.appendingPathComponent("\(id.uuidString.lowercased()).m4a")
        guard let writer = try? Writer(id: id, url: url, startedAt: date, bitRate: tuning.bitRate) else { return }
        preroll.forEach { writer.write($0.buffer) }
        preroll = []
        tail = []
        quietFor = 0
        loudFor = 0
        self.writer = writer
    }

    /// Ends the clip without its quiet tail and hands it over.
    private func finishClip() {
        if let clip = endClip() { onClip?(clip) }
    }

    /// Ends the clip and returns it, unless it's too short to keep.
    private func endClip() -> Clip? {
        guard let writer else { return nil }
        self.writer = nil
        tail = []
        quietFor = 0
        // The file is finished once nothing holds the writer, which is now.
        let clip = Clip(id: writer.id, url: writer.url, startedAt: writer.startedAt, duration: writer.duration)
        if clip.duration < 0.5 {
            try? FileManager.default.removeItem(at: clip.url)
            return nil
        }
        return clip
    }

    private func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            return buffer
        }
        copy.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        if let source = buffer.floatChannelData, let target = copy.floatChannelData {
            for channel in 0..<channels {
                target[channel].update(from: source[channel], count: Int(buffer.frameLength))
            }
        }
        return copy
    }

    enum RecorderError: LocalizedError {
        case noMicrophone
        case engine(String)

        var errorDescription: String? {
            switch self {
            case .noMicrophone: "No microphone found"
            case .engine(let reason): "The microphone didn't start: \(reason)"
            }
        }
    }
}
