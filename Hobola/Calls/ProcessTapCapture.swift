import AVFoundation
import CoreAudio
import Foundation
import os

/// Captures what the call apps play, the other side of a call, with a Core
/// Audio process tap, and delivers it as 16 kHz mono chunks like
/// `AudioCapture`. Only the call apps' processes are tapped, so music or
/// notifications from other apps stay out, and the speakers keep playing as
/// normal.
///
/// The stream runs for the whole call. `retarget` moves the tap onto other
/// processes, such as when a browser starts a new audio process or the call
/// moves to another app, and the stream is padded with silence over the gap
/// so its sample positions keep following the clock.
///
/// Needs the "System Audio Recording Only" permission. Without it the tap
/// still runs but only delivers silence.
///
/// Making, moving and removing the tap and its device wait on the audio
/// server, sometimes for seconds when it's busy, so `start`, `retarget` and
/// `stop` only queue that work on `control` and return. The queue is serial,
/// so the work happens in the order it was asked for: a start, its retargets
/// and its stop take effect in that order, and a stop always ends the stream
/// of the start before it.
final class ProcessTapCapture: @unchecked Sendable {
    private let chunkSize: Int
    private let control = DispatchQueue(label: "dev.moulik.hobola.tap.control", qos: .userInitiated)
    /// Where the tap's audio arrives. Core Audio hands over each buffer by
    /// waiting for this queue, and stopping the device waits for the buffer
    /// in progress, so the work on `control` can't run here: it would wait
    /// on itself. Nothing on this queue waits on another.
    private let queue = DispatchQueue(label: "dev.moulik.hobola.tap", qos: .userInitiated)

    // Only touched on `control`.
    private var resampler: ChunkResampler?
    private var continuation: AsyncStream<[Float]>.Continuation?
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var targets: [AudioObjectID] = []
    /// The live tap's description, which can take new processes in place.
    private var description: CATapDescription?
    private var clockStart = Date()

    /// Whether anything louder than silence came through, for telling a
    /// missing permission apart from a quiet call afterwards. Set on the
    /// tap's queue and read from anywhere. Once the stream has ended the
    /// tap is gone, so it won't change again.
    private let sound = OSAllocatedUnfairLock(initialState: false)
    var heardSound: Bool { sound.withLock { $0 } }

    init(chunkSize: Int) {
        self.chunkSize = chunkSize
    }

    /// Starts the stream, tapping `processes` if there are any yet.
    func start(processes: [AudioObjectID], clockStart: Date) -> AsyncStream<[Float]> {
        let (stream, continuation) = AsyncStream<[Float]>.makeStream()
        control.async { [self] in
            stopTap()
            self.continuation = continuation
            self.clockStart = clockStart
            // After the stop, so a tap from before can't set it again.
            sound.withLock { $0 = false }
            moveTap(processes)
        }
        return stream
    }

    /// Moves the tap onto these processes. Does nothing if they're the same.
    func retarget(_ processes: [AudioObjectID]) {
        control.async { [self] in moveTap(processes) }
    }

    /// Stops tapping. The stream ends after any audio already captured.
    func stop() {
        control.async { [self] in stopTap() }
    }

    private func moveTap(_ processes: [AudioObjectID]) {
        let sorted = processes.sorted()
        guard sorted != targets || (tap == kAudioObjectUnknown && !sorted.isEmpty) else { return }
        // Browsers start and stop audio processes all the time, so a running
        // tap takes the new list in place rather than being rebuilt.
        if tap != kAudioObjectUnknown, !sorted.isEmpty, let description {
            description.processes = sorted
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioTapPropertyDescription, mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            var reference = description
            let status = withUnsafeMutablePointer(to: &reference) { pointer in
                AudioObjectSetPropertyData(tap, &address, 0, nil, UInt32(MemoryLayout<CATapDescription>.size), pointer)
            }
            if status == noErr {
                targets = sorted
                return
            }
            print("Couldn't move the call tap (\(status)); rebuilding it")
        }
        teardownTap()
        targets = sorted
        guard !sorted.isEmpty, let continuation else { return }
        do {
            try createTap(sorted, continuation: continuation)
        } catch {
            print("Couldn't tap call audio: \(error)")
            teardownTap()
        }
    }

    private func stopTap() {
        // The device stops before the stream is told to end, so no buffer
        // arrives after the end, and `heardSound` is final once it has ended.
        teardownTap()
        targets = []
        resampler?.finish()
        if resampler == nil { continuation?.finish() }
        resampler = nil
        continuation = nil
    }

    private func createTap(_ processes: [AudioObjectID], continuation: AsyncStream<[Float]>.Continuation) throws {
        #if DEBUG
            // A test run never asks for anything on the owner's screen, and
            // making a tap without the permission asks for it.
            if DebugRun.usesTestData && SystemAudioPermission.status() != .authorized {
                throw TapError("test run without System Audio Recording permission; no tap made")
            }
        #endif
        let description = CATapDescription(monoMixdownOfProcesses: processes)
        description.name = "Ebola call audio"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        var tapID = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateProcessTap(description, &tapID), "create the tap")
        tap = tapID
        self.description = description

        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        try check(AudioObjectGetPropertyData(tapID, &address, 0, nil, &size, &format), "read the tap's format")
        guard format.mSampleRate > 0, format.mFormatID == kAudioFormatLinearPCM,
            format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32
        else { throw TapError("unsupported tap format \(format)") }

        // One resampler for the whole call, so it keeps counting samples
        // from the start of the call across taps.
        if let resampler {
            guard resampler.setInputRate(format.mSampleRate) else {
                throw TapError("no converter for \(format.mSampleRate) Hz")
            }
        } else {
            guard
                let made = ChunkResampler(
                    inputRate: format.mSampleRate, chunkSize: chunkSize, continuation: continuation,
                    clockStart: clockStart)
            else { throw TapError("no converter for \(format.mSampleRate) Hz") }
            resampler = made
        }

        let uid = UUID().uuidString
        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Ebola call audio",
            kAudioAggregateDeviceUIDKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [
                [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
            ],
        ]
        var aggregateID = AudioObjectID(kAudioObjectUnknown)
        try check(AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregateID), "create the device")
        aggregate = aggregateID

        let channels = Int(max(format.mChannelsPerFrame, 1))
        let interleaved = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        guard let resampler else { return }
        var procID: AudioDeviceIOProcID?
        try check(
            AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateID, queue) { [weak self] _, input, _, _, _ in
                let samples = Self.mono(input, channels: channels, interleaved: interleaved)
                guard !samples.isEmpty else { return }
                if let self, !self.heardSound, samples.contains(where: { abs($0) > 0.0001 }) {
                    self.sound.withLock { $0 = true }
                }
                resampler.receive(samples)
            }, "listen to it")
        ioProc = procID
        try check(AudioDeviceStart(aggregateID, procID), "start it")
    }

    /// The first channel, or the average of all of them.
    private static func mono(
        _ list: UnsafePointer<AudioBufferList>, channels: Int, interleaved: Bool
    ) -> [Float] {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: list))
        guard let first = buffers.first, let data = first.mData else { return [] }
        let floats = data.assumingMemoryBound(to: Float.self)
        let count = Int(first.mDataByteSize) / MemoryLayout<Float>.size
        if channels == 1 || !interleaved {
            return Array(UnsafeBufferPointer(start: floats, count: count))
        }
        let frames = count / channels
        return (0..<frames).map { frame in
            var sum: Float = 0
            for channel in 0..<channels { sum += floats[frame * channels + channel] }
            return sum / Float(channels)
        }
    }

    private func teardownTap() {
        if aggregate != kAudioObjectUnknown {
            if let ioProc {
                AudioDeviceStop(aggregate, ioProc)
                AudioDeviceDestroyIOProcID(aggregate, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }
        ioProc = nil
        description = nil
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    struct TapError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private func check(_ status: OSStatus, _ action: String) throws {
        guard status == noErr else { throw TapError("couldn't \(action) (\(status))") }
    }
}
