import AVFoundation
import AudioToolbox

/// Captures the chosen microphone, or the system default, and delivers 16 kHz mono Float32 chunks of
/// `chunkSize` samples, which is what the VAD and ASR models expect.
final class AudioCapture {
    static let sampleRate: Double = 16_000

    private let chunkSize: Int
    private var engine: AVAudioEngine?
    private var converter: AVAudioConverter?
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var configObserver: NSObjectProtocol?

    /// Called when the input device or its format changes (e.g. AirPods connect).
    /// The engine stops itself in that case, so the owner should restart capture.
    var onConfigurationChange: (() -> Void)?

    init(chunkSize: Int) {
        self.chunkSize = chunkSize
    }

    /// `device` nil follows the system's default input.
    func start(device: AudioDeviceID? = nil) throws -> AsyncStream<[Float]> {
        stop()

        let engine = AVAudioEngine()
        let input = engine.inputNode
        if var device, let unit = input.audioUnit {
            // Has to be set before the input's format is read or a tap installed.
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                UInt32(MemoryLayout<AudioDeviceID>.size))
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw CaptureError.noInputDevice
        }
        guard
            let targetFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: Self.sampleRate,
                channels: 1, interleaved: false),
            let converter = AVAudioConverter(from: inputFormat, to: targetFormat)
        else {
            throw CaptureError.unsupportedFormat
        }

        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        let chunkSize = self.chunkSize
        var pending: [Float] = []
        pending.reserveCapacity(chunkSize * 2)

        // The tap block runs serially on one audio thread, so `pending` needs no lock.
        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { buffer, _ in
            guard let samples = Self.convert(buffer, with: converter, to: targetFormat) else { return }
            pending.append(contentsOf: samples)
            while pending.count >= chunkSize {
                continuation.yield(Array(pending.prefix(chunkSize)))
                pending.removeFirst(chunkSize)
            }
        }

        engine.prepare()
        try engine.start()

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self, weak engine] _ in
            // Choosing a device makes the engine report a change it has
            // already handled, and restarting for that would choose it again,
            // forever. The engine stops itself when the hardware really
            // changes, so only a stopped engine needs a restart.
            guard let engine, !engine.isRunning else { return }
            self?.onConfigurationChange?()
        }

        self.engine = engine
        self.converter = converter
        self.continuation = continuation
        return stream
    }

    func stop() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
        }
        configObserver = nil
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            // Core Audio can still call back into a stopped engine for a
            // moment, which crashes if it's already freed.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { _ = engine }
        }
        engine = nil
        converter = nil
        continuation?.finish()
        continuation = nil
    }

    private static func convert(
        _ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat
    ) -> [Float]? {
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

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
        guard status != .error, let channel = output.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }

    enum CaptureError: LocalizedError {
        case noInputDevice
        case unsupportedFormat

        var errorDescription: String? {
            switch self {
            case .noInputDevice: "No microphone found"
            case .unsupportedFormat: "Microphone format not supported"
            }
        }
    }
}
