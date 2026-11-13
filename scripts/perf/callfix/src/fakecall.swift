// fakecall: behaves like a call app as Core Audio sees it. It records from
// one input device and plays to one output device, both chosen by UID and
// never the system default, until --seconds pass or it gets SIGTERM/SIGINT.
// The recorded samples are thrown away. What it plays is uniform noise at
// about -74 dBFS peak (2e-4), identical on every channel, so a process tap
// hears samples above 1e-4 while nobody hears anything.
//
// Start the executable directly from a shell that already has microphone
// access. It never asks for access: unless it's already authorized it exits.
//
//   fakecall --seconds 60
//   fakecall --seconds 0                     run until SIGTERM
//   fakecall --mic-uid UID --speaker-uid UID
//   fakecall --no-output                     microphone only
//   fakecall --amplitude 2e-4
//
// Exit codes: 0 done, 2 usage, 3 no microphone access, 4 device missing,
// 5 Core Audio error.

import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

func log(_ message: String) {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    print("[fakecall \(getpid()) \(formatter.string(from: Date()))] \(message)")
}

func fail(_ message: String, _ code: Int32) -> Never {
    FileHandle.standardError.write("fakecall: \(message)\n".data(using: .utf8)!)
    exit(code)
}

func check(_ status: OSStatus, _ what: String) {
    if status != noErr { fail("couldn't \(what) (\(status))", 5) }
}

// MARK: - Arguments

var seconds: Double = 30
var micUID = "BuiltInMicrophoneDevice"
var speakerUID = "BuiltInSpeakerDevice"
var playOutput = true
var amplitude: Float = 2e-4
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    func value() -> String {
        guard let value = arguments.next() else { fail("\(argument) needs a value", 2) }
        return value
    }
    switch argument {
    case "--seconds":
        guard let parsed = Double(value()), parsed >= 0 else { fail("--seconds needs a number >= 0", 2) }
        seconds = parsed
    case "--mic-uid": micUID = value()
    case "--speaker-uid": speakerUID = value()
    case "--no-output": playOutput = false
    case "--amplitude":
        guard let parsed = Float(value()), parsed >= 0, parsed <= 1e-3 else { fail("--amplitude must be 0...0.001", 2) }
        amplitude = parsed
    case "-h", "--help":
        print("usage: fakecall [--seconds N] [--mic-uid UID] [--speaker-uid UID] [--no-output] [--amplitude A]")
        exit(0)
    default: fail("unknown argument \(argument)", 2)
    }
}

// MARK: - Permission

// Never request: started from a shell, the request would be made on behalf
// of the shell's app, and a prompt is exactly what this must not cause.
switch AVCaptureDevice.authorizationStatus(for: .audio) {
case .authorized: break
case .notDetermined: fail("microphone access hasn't been decided for this shell's app; not asking", 3)
case .denied: fail("microphone access is denied for this shell's app", 3)
case .restricted: fail("microphone access is restricted", 3)
@unknown default: fail("unknown microphone authorization status", 3)
}

// MARK: - Devices

func device(uid: String) -> AudioObjectID? {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyTranslateUIDToDevice, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var cfUID = uid as CFString
    var id = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    let status = withUnsafePointer(to: &cfUID) { pointer in
        AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<CFString>.size), pointer, &size, &id)
    }
    return status == noErr && id != kAudioObjectUnknown ? id : nil
}

func name(of device: AudioObjectID) -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr, let value else { return "?" }
    return value.takeRetainedValue() as String
}

func sampleRate(of device: AudioObjectID) -> Double {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var rate: Float64 = 0
    var size = UInt32(MemoryLayout<Float64>.size)
    guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return 48000 }
    return rate
}

guard let micDevice = device(uid: micUID) else { fail("no input device with UID \(micUID)", 4) }
let speakerDevice: AudioObjectID? = playOutput ? device(uid: speakerUID) : nil
if playOutput, speakerDevice == nil { fail("no output device with UID \(speakerUID)", 4) }

// MARK: - Units

/// State the render callbacks touch. Counters are only read for logging, so
/// torn reads don't matter.
final class State {
    var input: AudioUnit?
    var output: AudioUnit?
    var buffer: UnsafeMutablePointer<Float>
    let capacity = 8192
    var inputFrames: UInt64 = 0
    var outputFrames: UInt64 = 0
    var inputPeak: Float = 0
    var amplitude: Float
    var seed: UInt32 = 0x1234_5678
    init(amplitude: Float) {
        self.amplitude = amplitude
        buffer = .allocate(capacity: capacity)
    }
}

let state = State(amplitude: amplitude)
let context = Unmanaged.passUnretained(state).toOpaque()

func makeHAL() -> AudioUnit {
    var description = AudioComponentDescription(
        componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
        componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
    guard let component = AudioComponentFindNext(nil, &description) else { fail("no HAL output unit", 5) }
    var unit: AudioUnit?
    check(AudioComponentInstanceNew(component, &unit), "make a HAL unit")
    return unit!
}

func set<T>(_ unit: AudioUnit, _ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement, _ value: T, _ what: String) {
    var value = value
    let status = withUnsafeBytes(of: &value) { bytes in
        AudioUnitSetProperty(unit, property, scope, element, bytes.baseAddress, UInt32(bytes.count))
    }
    check(status, what)
}

func floatFormat(rate: Double, channels: UInt32) -> AudioStreamBasicDescription {
    AudioStreamBasicDescription(
        mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
        mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
        mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: channels,
        mBitsPerChannel: 32, mReserved: 0)
}

let inputCallback: AURenderCallback = { refCon, flags, timeStamp, bus, frames, _ in
    let state = Unmanaged<State>.fromOpaque(refCon).takeUnretainedValue()
    guard let unit = state.input, Int(frames) <= state.capacity else { return noErr }
    var list = AudioBufferList(
        mNumberBuffers: 1,
        mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: UnsafeMutableRawPointer(state.buffer)))
    let status = AudioUnitRender(unit, flags, timeStamp, bus, frames, &list)
    if status == noErr {
        var peak: Float = 0
        for index in 0..<Int(frames) { peak = max(peak, abs(state.buffer[index])) }
        state.inputPeak = max(state.inputPeak, peak)
        state.inputFrames &+= UInt64(frames)
    }
    // The samples are dropped here.
    return status
}

let outputCallback: AURenderCallback = { refCon, _, _, _, frames, data in
    let state = Unmanaged<State>.fromOpaque(refCon).takeUnretainedValue()
    guard let data else { return noErr }
    let buffers = UnsafeMutableAudioBufferListPointer(data)
    guard let first = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
    // xorshift noise, uniform in -amplitude...amplitude.
    let scale = state.amplitude / Float(UInt32.max) * 2
    for index in 0..<Int(frames) {
        state.seed ^= state.seed << 13
        state.seed ^= state.seed >> 17
        state.seed ^= state.seed << 5
        first[index] = Float(state.seed) * scale - state.amplitude
    }
    // Every channel gets the same samples, so a mono mixdown keeps the level.
    for buffer in buffers.dropFirst() {
        guard let channel = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        channel.update(from: first, count: Int(frames))
    }
    state.outputFrames &+= UInt64(frames)
    return noErr
}

// Input: a HAL unit with input on and output off, pointed at the microphone.
let input = makeHAL()
set(input, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, UInt32(1), "enable input")
set(input, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, UInt32(0), "disable output on the input unit")
set(input, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, micDevice, "select the microphone")
let micRate = sampleRate(of: micDevice)
set(input, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, floatFormat(rate: micRate, channels: 1), "set the input format")
set(
    input, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
    AURenderCallbackStruct(inputProc: inputCallback, inputProcRefCon: context), "set the input callback")
state.input = input
check(AudioUnitInitialize(input), "initialize the input unit")

// Output: a HAL unit pointed at the speakers, fed noise.
var output: AudioUnit?
if let speakerDevice {
    let unit = makeHAL()
    set(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, speakerDevice, "select the speakers")
    set(
        unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
        floatFormat(rate: sampleRate(of: speakerDevice), channels: 2), "set the output format")
    set(
        unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
        AURenderCallbackStruct(inputProc: outputCallback, inputProcRefCon: context), "set the render callback")
    check(AudioUnitInitialize(unit), "initialize the output unit")
    output = unit
    state.output = unit
}

func shutdown(_ reason: String) -> Never {
    if let output {
        AudioOutputUnitStop(output)
        AudioUnitUninitialize(output)
        AudioComponentInstanceDispose(output)
    }
    AudioOutputUnitStop(input)
    AudioUnitUninitialize(input)
    AudioComponentInstanceDispose(input)
    log("stopped (\(reason)); input frames \(state.inputFrames), output frames \(state.outputFrames)")
    exit(0)
}

// MARK: - Run

log(
    "mic \(name(of: micDevice)) [\(micUID)] at \(Int(micRate)) Hz; "
        + (speakerDevice.map { "speakers \(name(of: $0)) [\(speakerUID)], noise ±\(amplitude)" } ?? "no output")
        + "; " + (seconds > 0 ? "\(seconds) s" : "until SIGTERM"))
check(AudioOutputUnitStart(input), "start the input unit")
if let output { check(AudioOutputUnitStart(output), "start the output unit") }
log("started")

for signalNumber in [SIGTERM, SIGINT] {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler { shutdown(signalNumber == SIGTERM ? "SIGTERM" : "SIGINT") }
    source.resume()
    // Kept alive for the life of the process.
    _ = Unmanaged.passRetained(source as AnyObject)
}

// Says once when audio is really flowing both ways, then every 10 s.
var announced = false
let ticker = DispatchSource.makeTimerSource(queue: .main)
var ticks = 0
ticker.schedule(deadline: .now() + 0.05, repeating: 0.05)
ticker.setEventHandler {
    ticks += 1
    let flowing = state.inputFrames > 0 && (output == nil || state.outputFrames > 0)
    if flowing, !announced {
        announced = true
        log("audio flowing: input frames \(state.inputFrames), output frames \(state.outputFrames)")
    }
    if ticks % 200 == 0 {
        log(String(format: "input frames %llu (peak %.4f), output frames %llu", state.inputFrames, state.inputPeak, state.outputFrames))
        state.inputPeak = 0
    }
}
ticker.resume()

if seconds > 0 {
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { shutdown("\(seconds) s elapsed") }
}
dispatchMain()
