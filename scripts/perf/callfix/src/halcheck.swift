// halcheck: lists Core Audio's process objects (or audio devices) with the
// flags Hobola's call detector reads.
//
//   halcheck                         every process object
//   halcheck --pid 123 --pid 456     only these pids
//   halcheck --bundle net.imput.helium   bundle ID equal to it, or starting with it plus "."
//   halcheck --active                only processes running input or output
//   halcheck --devices               audio devices with their UIDs
//   halcheck --tap PID [--tap-seconds S]
//                                    taps that pid's processes like Hobola's
//                                    ProcessTapCapture (mono mixdown, private,
//                                    unmuted) and counts samples above 1e-4.
//                                    Only runs if System Audio Recording is
//                                    already allowed for this shell's app; it
//                                    never asks.
//
// Exits 0 if at least one process matched the filters, 1 if none did, 2 on a
// usage or Core Audio error. Prints a header line and one line per process.

import CoreAudio
import Darwin
import Foundation

func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
    -> AudioObjectPropertyAddress
{
    AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
}

func ids(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID]? {
    var a = address(selector)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(object, &a, 0, nil, &size) == noErr else { return nil }
    var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &result) == noErr else { return nil }
    return result
}

func integer<T: FixedWidthInteger>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> T? {
    var a = address(selector)
    var value: T = 0
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr ? value : nil
}

func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var a = address(selector)
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(object, &a, 0, nil, &size, &value) == noErr, let value else { return nil }
    return value.takeRetainedValue() as String
}

func channels(_ device: AudioObjectID, _ scope: AudioObjectPropertyScope) -> Int {
    var a = address(kAudioDevicePropertyStreamConfiguration, scope)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(device, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(device, &a, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) }
}

typealias Responsible = @convention(c) (pid_t) -> pid_t
let responsible: Responsible? = {
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
    else { return nil }
    return unsafeBitCast(symbol, to: Responsible.self)
}()

func processName(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
    guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return "?" }
    return String(cString: buffer)
}

func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
}

func timestamp() -> String {
    let formatter = DateFormatter()
    formatter.dateFormat = "HH:mm:ss.SSS"
    return formatter.string(from: Date())
}

// MARK: - Tap

final class TapCounter: @unchecked Sendable {
    let lock = NSLock()
    var frames = 0
    var loud = 0
    var peak: Float = 0
}

func tap(pid: pid_t, seconds: Double) -> Never {
    // Never prompt: check the permission with TCC's private preflight first.
    typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    guard let symbol = dlsym(tcc, "TCCAccessPreflight") else {
        print("tap: can't check System Audio Recording permission; not tapping")
        exit(3)
    }
    let preflight = unsafeBitCast(symbol, to: Preflight.self)("kTCCServiceAudioCapture" as CFString, nil)
    guard preflight == 0 else {
        print("tap: System Audio Recording isn't allowed for this shell's app (preflight \(preflight)); not tapping")
        exit(3)
    }
    let system = AudioObjectID(kAudioObjectSystemObject)
    let objects = (ids(system, kAudioHardwarePropertyProcessObjectList) ?? []).filter {
        (integer($0, kAudioProcessPropertyPID) as pid_t?) == pid
    }
    guard !objects.isEmpty else {
        print("tap: no process object for pid \(pid)")
        exit(1)
    }
    let description = CATapDescription(monoMixdownOfProcesses: objects)
    description.name = "halcheck tap"
    description.isPrivate = true
    description.muteBehavior = .unmuted
    var tapID = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateProcessTap(description, &tapID) == noErr else {
        print("tap: couldn't create the tap")
        exit(2)
    }
    let settings: [String: Any] = [
        kAudioAggregateDeviceNameKey: "halcheck tap",
        kAudioAggregateDeviceUIDKey: UUID().uuidString,
        kAudioAggregateDeviceIsPrivateKey: true,
        kAudioAggregateDeviceIsStackedKey: false,
        kAudioAggregateDeviceTapAutoStartKey: true,
        kAudioAggregateDeviceTapListKey: [
            [kAudioSubTapUIDKey: description.uuid.uuidString, kAudioSubTapDriftCompensationKey: true]
        ],
    ]
    var aggregate = AudioObjectID(kAudioObjectUnknown)
    guard AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate) == noErr else {
        AudioHardwareDestroyProcessTap(tapID)
        print("tap: couldn't create the aggregate device")
        exit(2)
    }
    let counter = TapCounter()
    var procID: AudioDeviceIOProcID?
    let queue = DispatchQueue(label: "halcheck.tap")
    AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, queue) { _, input, _, _, _ in
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard let first = buffers.first, let data = first.mData else { return }
        let samples = UnsafeBufferPointer(
            start: data.assumingMemoryBound(to: Float.self), count: Int(first.mDataByteSize) / 4)
        var loud = 0
        var peak: Float = 0
        for sample in samples {
            let level = abs(sample)
            if level > 0.0001 { loud += 1 }
            peak = max(peak, level)
        }
        counter.lock.lock()
        counter.frames += samples.count
        counter.loud += loud
        counter.peak = max(counter.peak, peak)
        counter.lock.unlock()
    }
    AudioDeviceStart(aggregate, procID)
    Thread.sleep(forTimeInterval: seconds)
    AudioDeviceStop(aggregate, procID)
    if let procID { AudioDeviceDestroyIOProcID(aggregate, procID) }
    AudioHardwareDestroyAggregateDevice(aggregate)
    AudioHardwareDestroyProcessTap(tapID)
    counter.lock.lock()
    defer { counter.lock.unlock() }
    print(
        String(
            format: "tap pid %d (%d objects) for %.1f s: %d samples, %d above 1e-4, peak %.6f",
            pid, objects.count, seconds, counter.frames, counter.loud, counter.peak))
    exit(counter.loud > 0 ? 0 : 1)
}

// MARK: - Arguments

var pids: Set<pid_t> = []
var bundles: [String] = []
var activeOnly = false
var listDevices = false
var tapPID: pid_t?
var tapSeconds = 2.0
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--pid":
        guard let value = arguments.next(), let pid = pid_t(value) else {
            FileHandle.standardError.write("--pid needs a number\n".data(using: .utf8)!)
            exit(2)
        }
        pids.insert(pid)
    case "--bundle":
        guard let value = arguments.next() else {
            FileHandle.standardError.write("--bundle needs a bundle ID\n".data(using: .utf8)!)
            exit(2)
        }
        bundles.append(value)
    case "--active": activeOnly = true
    case "--devices": listDevices = true
    case "--tap":
        guard let value = arguments.next(), let pid = pid_t(value) else {
            FileHandle.standardError.write("--tap needs a pid\n".data(using: .utf8)!)
            exit(2)
        }
        tapPID = pid
    case "--tap-seconds":
        guard let value = arguments.next(), let parsed = Double(value), parsed > 0, parsed <= 30 else {
            FileHandle.standardError.write("--tap-seconds needs 0...30\n".data(using: .utf8)!)
            exit(2)
        }
        tapSeconds = parsed
    case "-h", "--help":
        print("usage: halcheck [--pid N]... [--bundle ID]... [--active] | --devices | --tap PID [--tap-seconds S]")
        exit(0)
    default:
        FileHandle.standardError.write("unknown argument \(argument)\n".data(using: .utf8)!)
        exit(2)
    }
}

let system = AudioObjectID(kAudioObjectSystemObject)

if listDevices {
    guard let devices = ids(system, kAudioHardwarePropertyDevices) else { exit(2) }
    let defaultInput: AudioObjectID = integer(system, kAudioHardwarePropertyDefaultInputDevice) ?? 0
    let defaultOutput: AudioObjectID = integer(system, kAudioHardwarePropertyDefaultOutputDevice) ?? 0
    print("\(pad("ID", 5)) \(pad("IN", 3)) \(pad("OUT", 3)) \(pad("DEFAULT", 8)) \(pad("NAME", 30)) UID")
    for device in devices {
        let marks = [device == defaultInput ? "in" : nil, device == defaultOutput ? "out" : nil].compactMap { $0 }
        print(
            "\(pad(String(device), 5)) \(pad(String(channels(device, kAudioObjectPropertyScopeInput)), 3)) "
                + "\(pad(String(channels(device, kAudioObjectPropertyScopeOutput)), 3)) "
                + "\(pad(marks.joined(separator: ","), 8)) "
                + "\(pad(string(device, kAudioObjectPropertyName) ?? "?", 30)) "
                + (string(device, kAudioDevicePropertyDeviceUID) ?? "?"))
    }
    exit(0)
}

if let tapPID {
    tap(pid: tapPID, seconds: tapSeconds)
}

guard let objects = ids(system, kAudioHardwarePropertyProcessObjectList) else {
    FileHandle.standardError.write("couldn't read the process object list\n".data(using: .utf8)!)
    exit(2)
}

print("# \(timestamp()) \(objects.count) process objects")
print("\(pad("OBJ", 5)) \(pad("PID", 6)) \(pad("RESP", 6)) IN OUT \(pad("BUNDLE ID", 44)) NAME")
var matched = 0
for object in objects {
    guard let pid: pid_t = integer(object, kAudioProcessPropertyPID) else { continue }
    let bundle = string(object, kAudioProcessPropertyBundleID) ?? ""
    let input = (integer(object, kAudioProcessPropertyIsRunningInput) as UInt32? ?? 0) != 0
    let output = (integer(object, kAudioProcessPropertyIsRunningOutput) as UInt32? ?? 0) != 0
    if !pids.isEmpty || !bundles.isEmpty {
        let byPID = pids.contains(pid)
        let byBundle = bundles.contains { bundle == $0 || bundle.hasPrefix($0 + ".") }
        guard byPID || byBundle else { continue }
    }
    if activeOnly, !input, !output { continue }
    matched += 1
    let owner = responsible?(pid) ?? pid
    print(
        "\(pad(String(object), 5)) \(pad(String(pid), 6)) \(pad(String(owner), 6)) "
            + "\(input ? "1 " : "0 ") \(output ? "1  " : "0  ") \(pad(bundle.isEmpty ? "-" : bundle, 44)) \(processName(pid))")
}
print("# \(matched) matched")
exit(matched > 0 ? 0 : 1)
