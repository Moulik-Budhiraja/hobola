import AVFoundation
import AudioToolbox
import CoreAudio

/// Captures one microphone and delivers 16 kHz mono Float32 chunks of
/// `chunkSize` samples, which is what the VAD and ASR models expect.
///
/// This is an input-only audio unit bound to that one microphone, not
/// AVAudioEngine. When the system default changes, such as AirPods
/// connecting, AVAudioEngine moves itself onto a device that joins the default
/// input and output, whatever microphone it was given, and sets the AirPods'
/// format. That records from the AirPods and switches them into call mode,
/// so everything playing through them sounds terrible.
///
/// Sendable because its state is split between two owners and never shared:
/// the audio unit and what reads from it belong to `queue`, and everything
/// else belongs to the main thread, which is where `start` and `stop` run and
/// where the listeners hand their news.
final class AudioCapture: @unchecked Sendable {
    static let sampleRate: Double = 16_000

    private let chunkSize: Int

    /// Setting up, starting and stopping the audio unit can take more than a
    /// second, waiting on the audio server and the microphone, so it happens
    /// here instead of on the main thread. The queue is serial, so starts and
    /// stops run in the order they were asked for, and a stop asked for while
    /// a start is still running stops what that start made.
    private let queue = DispatchQueue(label: "dev.moulik.hobola.capture.unit", qos: .userInitiated)
    /// Only touched on `queue`.
    private var unit: AudioUnit?
    private var reader: Unmanaged<Reader>?
    #if DEBUG
        private var feed: DebugAudioFeed?
    #endif

    /// The rest is only touched on the main thread, where the device's
    /// listeners run.
    private var device = AudioDeviceID(kAudioObjectUnknown)
    private var deviceRate: Double = 0
    private var listeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var reportedChange = false
    /// Goes up with every start and stop. A start that finishes after a
    /// later stop leaves the device unwatched, since it's no longer recorded.
    private var generation = 0

    /// Called on the main queue when the microphone disconnects or changes
    /// sample rate, such as when a call app switches AirPods into call mode.
    /// Capture has stopped working, so the owner should restart it.
    var onConfigurationChange: (() -> Void)?

    init(chunkSize: Int) {
        self.chunkSize = chunkSize
    }

    @MainActor
    func start(device: AudioDeviceID?) async throws -> AsyncStream<[Float]> {
        stop()
        guard let device else { throw CaptureError.noInputDevice }
        generation += 1
        let started = generation

        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        var readerContinuation = continuation
        #if DEBUG
            // HOBOLA_AUDIO_FILE: the microphone still runs, but what it hears
            // is thrown away and the file is heard instead.
            var feed: DebugAudioFeed?
            if let samples = DebugAudioFeed.samples {
                readerContinuation = AsyncStream<[Float]>.makeStream().continuation
                feed = DebugAudioFeed(samples: samples, chunkSize: chunkSize, continuation: continuation)
            }
        #endif
        let chunkSize = chunkSize
        let rate: Double = try await withCheckedThrowingContinuation { done in
            queue.async { [self] in
                do {
                    let (unit, reader) = try Self.open(
                        device: device, chunkSize: chunkSize, continuation: readerContinuation)
                    self.unit = unit
                    self.reader = reader
                    #if DEBUG
                        self.feed = feed
                        feed?.start()
                    #endif
                    done.resume(returning: Self.nominalRate(device))
                } catch {
                    continuation.finish()
                    done.resume(throwing: error)
                }
            }
        }
        // Stopped while starting: the stop runs after this start on the queue
        // and ends the stream, so there's nothing to watch.
        guard generation == started else { return stream }
        self.device = device
        deviceRate = rate
        reportedChange = false
        watch(device)
        return stream
    }

    /// Makes, sets up and starts an input unit on `device`.
    private static func open(
        device: AudioDeviceID, chunkSize: Int, continuation: AsyncStream<[Float]>.Continuation
    ) throws -> (AudioUnit, Unmanaged<Reader>) {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var instance: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
            AudioComponentInstanceNew(component, &instance) == noErr, let unit = instance
        else { throw CaptureError.failed("no audio unit") }

        let reader: Unmanaged<Reader>
        do {
            reader = try configure(unit, device: device, chunkSize: chunkSize, continuation: continuation)
        } catch {
            AudioComponentInstanceDispose(unit)
            throw error
        }
        do {
            try check(AudioUnitInitialize(unit), "couldn't set it up")
            try check(AudioOutputUnitStart(unit), "couldn't start it")
        } catch {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            reader.release()
            throw error
        }
        return (unit, reader)
    }

    private static func configure(
        _ unit: AudioUnit, device: AudioDeviceID, chunkSize: Int,
        continuation: AsyncStream<[Float]>.Continuation
    ) throws -> Unmanaged<Reader> {
        // Element 1 is the input side and element 0 the output side. Output
        // stays off, so Hobola never opens or changes a speaker or headphones.
        var on: UInt32 = 1
        var off: UInt32 = 0
        try check(
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, UInt32(MemoryLayout<UInt32>.size)),
            "couldn't turn on input")
        try check(
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, UInt32(MemoryLayout<UInt32>.size)),
            "couldn't turn off output")
        var device = device
        try check(
            AudioUnitSetProperty(
                unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                UInt32(MemoryLayout<AudioDeviceID>.size)),
            "couldn't select it")

        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(
            AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size),
            "couldn't read its format")
        guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0 else { throw CaptureError.noInputDevice }

        // The unit can't change the sample rate of input, so it delivers the
        // microphone's own rate, mono, and Reader converts to 16 kHz.
        guard
            let deviceFormat = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: hardware.mSampleRate, channels: 1, interleaved: false),
            let resampler = ChunkResampler(
                inputRate: hardware.mSampleRate, chunkSize: chunkSize, continuation: continuation)
        else { throw CaptureError.unsupportedFormat }
        var client = deviceFormat.streamDescription.pointee
        try check(
            AudioUnitSetProperty(
                unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client,
                UInt32(MemoryLayout<AudioStreamBasicDescription>.size)),
            "couldn't set its format")

        var maxFrames: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, &size)

        let batchFrames = max(Int((hardware.mSampleRate * Double(chunkSize) / AudioCapture.sampleRate).rounded(.up)), Int(max(maxFrames, 8192)))
        let reader = Unmanaged.passRetained(
            Reader(unit: unit, capacity: max(maxFrames, 8192), batchTarget: batchFrames, resampler: resampler))
        var callback = AURenderCallbackStruct(inputProc: inputCallback, inputProcRefCon: reader.toOpaque())
        do {
            try check(
                AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
                    UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                "couldn't listen to it")
        } catch {
            reader.release()
            throw error
        }
        return reader
    }

    /// Stops capture. The stream ends once the unit has stopped, which
    /// happens on `queue` after any start still running there.
    @MainActor
    func stop() {
        generation += 1
        for (address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(device, &address, Self.listenerQueue, block)
        }
        listeners = []
        device = AudioDeviceID(kAudioObjectUnknown)
        queue.async { [self] in
            if let unit {
                // Once disposed, the unit makes no more callbacks, so the reader can go.
                AudioOutputUnitStop(unit)
                AudioUnitUninitialize(unit)
                AudioComponentInstanceDispose(unit)
            }
            unit = nil
            if let reader {
                let r = reader.takeUnretainedValue()
                r.flush()
                r.resampler.finish()
                reader.release()
            }
            reader = nil
            #if DEBUG
                feed?.stop()
                feed = nil
            #endif
        }
    }

    /// Where Core Audio tells capture about its microphone. Never the main
    /// queue: Core Audio delivers a listener by waiting for its queue, and a
    /// microphone that disappeared while the main thread was stopping a unit
    /// on it, which waits for that same delivery to finish, froze the app for
    /// good. Listeners here only queue a read and return, without calling
    /// Core Audio or waiting on anything, so a delivery always finishes and
    /// removing a listener never waits long.
    private static let listenerQueue = DispatchQueue(label: "dev.moulik.hobola.capture.listeners", qos: .userInitiated)
    /// Reads the device after a listener fires, then hands over to the main thread.
    private static let readQueue = DispatchQueue(label: "dev.moulik.hobola.capture.reads", qos: .userInitiated)

    /// Reports the microphone disconnecting or changing sample rate. These
    /// also fire for changes that leave it the same, so it's checked first.
    @MainActor
    private func watch(_ device: AudioDeviceID) {
        // A read queued for an earlier start, even one on the same device,
        // is dropped once a stop or another start bumps the generation.
        let watching = generation
        let check: @Sendable () -> Void = { [weak self] in
            Self.readQueue.async {
                let alive = Self.isAlive(device)
                let rate = Self.nominalRate(device)
                DispatchQueue.main.async {
                    guard let self, self.generation == watching, !self.reportedChange else { return }
                    guard !alive || rate != self.deviceRate else { return }
                    self.reportedChange = true
                    self.onConfigurationChange?()
                }
            }
        }
        for selector in [kAudioDevicePropertyDeviceIsAlive, kAudioDevicePropertyNominalSampleRate] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { _, _ in check() }
            if AudioObjectAddPropertyListenerBlock(device, &address, Self.listenerQueue, block) == noErr {
                listeners.append((address, block))
            }
        }
        // The microphone may have gone or changed between the unit starting
        // and these listeners going in, which no listener would report.
        check()
    }

    private static func isAlive(_ device: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var alive: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &alive) == noErr && alive != 0
    }

    private static func nominalRate(_ device: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate)
        return rate
    }

    enum CaptureError: LocalizedError {
        case noInputDevice
        case unsupportedFormat
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noInputDevice: "No microphone found"
            case .unsupportedFormat: "Microphone format not supported"
            case .failed(let reason): "The microphone didn't start: \(reason)"
            }
        }
    }
}

private func check(_ status: OSStatus, _ failure: String) throws {
    guard status == noErr else { throw AudioCapture.CaptureError.failed("\(failure) (\(status))") }
}

/// Runs on Core Audio's real-time thread, so it renders into the preallocated
/// buffer and batches ~256 ms of frames before waking the resampler queue.
private let inputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
    let reader = Unmanaged<Reader>.fromOpaque(refCon).takeUnretainedValue()
    guard frames <= reader.capacity else { return kAudioUnitErr_TooManyFramesToProcess }
    var list = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(
            mNumberChannels: 1, mDataByteSize: frames * UInt32(MemoryLayout<Float>.size),
            mData: UnsafeMutableRawPointer(reader.samples)))
    let status = AudioUnitRender(reader.unit, flags, timeStamp, bus, frames, &list)
    guard status == noErr else { return status }
    reader.append(frames: Int(frames))
    return noErr
}

/// The audio unit and the buffers it renders into. `samples` and the batch
/// accumulator are only touched on Core Audio's thread (and on `queue` after
/// the unit has stopped).
private final class Reader {
    let unit: AudioUnit
    let capacity: UInt32
    let samples: UnsafeMutablePointer<Float>
    let resampler: ChunkResampler

    private let batchCapacity: Int
    private let batchTarget: Int
    private let batch: UnsafeMutablePointer<Float>
    private var batchCount = 0

    init(unit: AudioUnit, capacity: UInt32, batchTarget: Int, resampler: ChunkResampler) {
        self.unit = unit
        self.capacity = capacity
        samples = .allocate(capacity: Int(capacity))
        self.batchTarget = batchTarget
        self.batchCapacity = batchTarget + Int(capacity)
        self.batch = .allocate(capacity: batchCapacity)
        self.resampler = resampler
    }

    func append(frames: Int) {
        if batchCount + frames > batchCapacity {
            flush()
        }
        (batch + batchCount).update(from: samples, count: frames)
        batchCount += frames
        if batchCount >= batchTarget {
            flush()
        }
    }

    func flush() {
        guard batchCount > 0 else { return }
        let copy = Array(UnsafeBufferPointer(start: batch, count: batchCount))
        batchCount = 0
        resampler.receive(copy)
    }

    deinit {
        samples.deallocate()
        batch.deallocate()
    }
}

/// Converts mono audio at a device's rate to 16 kHz and cuts it into chunks.
/// `receive` can be called from any thread; the work happens on `queue`.
final class ChunkResampler: @unchecked Sendable {
    let queue = DispatchQueue(label: "dev.moulik.hobola.capture", qos: .userInitiated)
    private var converter: AVAudioConverter
    private var inputBuffer: AVAudioPCMBuffer?
    private var outputBuffer: AVAudioPCMBuffer?
    private let chunkSize: Int
    private let continuation: AsyncStream<[Float]>.Continuation
    private var pending: [Float] = []
    /// When set, silence is added wherever the input stopped for a while, so
    /// sample positions keep following the clock from this date. A process
    /// tap goes quiet while it's being rebuilt, and the transcript times
    /// count samples.
    private let clockStart: Date?
    private var delivered = 0

    init?(
        inputRate: Double, chunkSize: Int, continuation: AsyncStream<[Float]>.Continuation, clockStart: Date? = nil
    ) {
        guard let converter = Self.converter(from: inputRate) else { return nil }
        self.converter = converter
        self.chunkSize = chunkSize
        self.continuation = continuation
        self.clockStart = clockStart
        pending.reserveCapacity(chunkSize * 2)
    }

    private static func converter(from inputRate: Double) -> AVAudioConverter? {
        guard
            let input = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
            let output = AVAudioFormat(
                commonFormat: .pcmFormatFloat32, sampleRate: AudioCapture.sampleRate, channels: 1, interleaved: false)
        else { return nil }
        return AVAudioConverter(from: input, to: output)
    }

    /// Takes input at another rate from now on, such as a new process tap.
    func setInputRate(_ rate: Double) -> Bool {
        guard rate != queue.sync(execute: { converter.inputFormat.sampleRate }) else { return true }
        guard let converter = Self.converter(from: rate) else { return false }
        queue.async {
            self.converter = converter
            self.inputBuffer = nil
            self.outputBuffer = nil
        }
        return true
    }

    func receive(_ samples: [Float]) {
        let arrived = Date()
        queue.async { self.process(samples, arrived: arrived) }
    }

    /// Ends the stream after any audio already handed over.
    func finish() {
        queue.async { self.continuation.finish() }
    }

    private func process(_ input: [Float], arrived: Date) {
        guard !input.isEmpty, let converted = convert(input) else { return }
        if let clockStart {
            let expected = Int(arrived.timeIntervalSince(clockStart) * AudioCapture.sampleRate) - converted.count
            let have = delivered + pending.count
            // Gaps longer than an IO buffer or two, not the jitter of when
            // buffers arrive.
            if expected - have > Int(AudioCapture.sampleRate / 5) {
                pending.append(contentsOf: repeatElement(0, count: expected - have))
            }
        }
        pending.append(contentsOf: converted)
        while pending.count >= chunkSize {
            continuation.yield(Array(pending.prefix(chunkSize)))
            pending.removeFirst(chunkSize)
            delivered += chunkSize
        }
    }

    private func convert(_ input: [Float]) -> [Float]? {
        let neededIn = AVAudioFrameCount(input.count)
        let buffer: AVAudioPCMBuffer
        if let existing = inputBuffer, existing.frameCapacity >= neededIn {
            buffer = existing
        } else {
            guard let made = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: max(neededIn, 16_384))
            else { return nil }
            inputBuffer = made
            buffer = made
        }
        guard let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = neededIn
        input.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: input.count) }

        let ratio = converter.outputFormat.sampleRate / converter.inputFormat.sampleRate
        let neededOut = AVAudioFrameCount((Double(input.count) * ratio).rounded(.up)) + 32
        let output: AVAudioPCMBuffer
        if let existing = outputBuffer, existing.frameCapacity >= neededOut {
            output = existing
        } else {
            guard let made = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: max(neededOut, 8192))
            else { return nil }
            outputBuffer = made
            output = made
        }
        output.frameLength = 0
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
        guard status != .error, let result = output.floatChannelData?[0] else { return nil }
        return Array(UnsafeBufferPointer(start: result, count: Int(output.frameLength)))
    }
}
