import Darwin
import Foundation

/// Identifies a file version by inode, byte length, and nanosecond modification time.
struct FileStamp: Equatable, Hashable, Sendable {
    let ino: UInt64
    let size: UInt64
    let mtimeSec: Int64
    let mtimeNsec: Int64

    static func of(path: String) -> FileStamp? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileStamp(
            ino: st.st_ino,
            size: UInt64(max(0, st.st_size)),
            mtimeSec: Int64(st.st_mtimespec.tv_sec),
            mtimeNsec: Int64(st.st_mtimespec.tv_nsec))
    }

    static func of(fd: Int32) -> FileStamp? {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return FileStamp(
            ino: st.st_ino,
            size: UInt64(max(0, st.st_size)),
            mtimeSec: Int64(st.st_mtimespec.tv_sec),
            mtimeNsec: Int64(st.st_mtimespec.tv_nsec))
    }
}

/// Read-only binary cache for one day's `transcript.jsonl`, backed by `mmap`.
///
/// Hot index fields (`id`, `start`, `end`, `confidence`, `flags`) sit at the
/// front of the file, display strings and speaker turns sit in the middle, and
/// word-level timestamps sit at the end so pages for words are never faulted in
/// unless `TranscriptSegment.words` is actually read.
final class CachedDay: @unchecked Sendable {
    static let magic: UInt64 = 0x484F_4254_4330_3031 // "HOBTC001"
    static let version: UInt32 = 1
    static let headerSize = 112
    static let indexStride = 40
    static let detailStride = 64
    static let turnStride = 48
    static let wordStride = 24

    // Header flags
    static let headerSortedByStart: UInt32 = 1 << 0
    static let headerHasMissingTurns: UInt32 = 1 << 1

    // Segment flags
    static let segHasTurns: UInt32 = 1 << 0
    static let segHasRecordingId: UInt32 = 1 << 1
    static let segHasWords: UInt32 = 1 << 2
    static let segHasLanguage: UInt32 = 1 << 3
    static let segHasHeardAs: UInt32 = 1 << 4
    static let segHasCallId: UInt32 = 1 << 5
    static let segTrackShift: UInt32 = 6
    static let segTrackMask: UInt32 = 0b11 << 6
    static let segReviewedShift: UInt32 = 8
    static let segReviewedMask: UInt32 = 0b11 << 8

    // Turn flags
    static let turnHasSpeakerId: UInt32 = 1 << 0
    static let turnManualShift: UInt32 = 1
    static let turnManualMask: UInt32 = 0b11 << 1

    private enum Backing {
        case mapped(UnsafeRawPointer, Int)
        case owned(UnsafeMutableRawPointer, Int)
    }

    private let backing: Backing
    let base: UnsafeRawPointer
    let byteCount: Int

    let stamp: FileStamp
    let segmentCount: Int
    let turnCount: Int
    let wordCount: Int
    let isSortedByStart: Bool
    let hasMissingTurns: Bool
    let minStart: Double
    let maxStart: Double

    private let detailOffset: Int
    private let turnsOffset: Int
    private let hotStringsOffset: Int
    private let hotStringsLength: Int
    private let wordsOffset: Int
    private let wordStringsOffset: Int
    private let wordStringsLength: Int

    /// Opens an existing `.tcache` file if its header and stamp match `expectedStamp`.
    init?(mappedPath path: String, expectedStamp: FileStamp) {
        let fd = Darwin.open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size >= Self.headerSize else { return nil }
        let length = Int(st.st_size)
        let ptr = Darwin.mmap(nil, length, PROT_READ, MAP_PRIVATE, fd, 0)
        guard ptr != MAP_FAILED, let raw = ptr else { return nil }
        let base = UnsafeRawPointer(raw)
        guard let parsed = Self.parseHeader(base: base, byteCount: length, expectedStamp: expectedStamp) else {
            Darwin.munmap(raw, length)
            return nil
        }
        self.backing = .mapped(base, length)
        self.base = base
        self.byteCount = length
        self.stamp = parsed.stamp
        self.segmentCount = parsed.segmentCount
        self.turnCount = parsed.turnCount
        self.wordCount = parsed.wordCount
        self.isSortedByStart = parsed.isSortedByStart
        self.hasMissingTurns = parsed.hasMissingTurns
        self.minStart = parsed.minStart
        self.maxStart = parsed.maxStart
        self.detailOffset = parsed.detailOffset
        self.turnsOffset = parsed.turnsOffset
        self.hotStringsOffset = parsed.hotStringsOffset
        self.hotStringsLength = parsed.hotStringsLength
        self.wordsOffset = parsed.wordsOffset
        self.wordStringsOffset = parsed.wordStringsOffset
        self.wordStringsLength = parsed.wordStringsLength
    }

    /// Wraps an in-memory buffer built when disk caching isn't available.
    init?(bytes: [UInt8], expectedStamp: FileStamp) {
        let length = bytes.count
        guard length >= Self.headerSize else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: length, alignment: 8)
        bytes.withUnsafeBytes { src in
            if let srcBase = src.baseAddress {
                raw.copyMemory(from: srcBase, byteCount: length)
            }
        }
        let base = UnsafeRawPointer(raw)
        guard let parsed = Self.parseHeader(base: base, byteCount: length, expectedStamp: expectedStamp) else {
            raw.deallocate()
            return nil
        }
        self.backing = .owned(raw, length)
        self.base = base
        self.byteCount = length
        self.stamp = parsed.stamp
        self.segmentCount = parsed.segmentCount
        self.turnCount = parsed.turnCount
        self.wordCount = parsed.wordCount
        self.isSortedByStart = parsed.isSortedByStart
        self.hasMissingTurns = parsed.hasMissingTurns
        self.minStart = parsed.minStart
        self.maxStart = parsed.maxStart
        self.detailOffset = parsed.detailOffset
        self.turnsOffset = parsed.turnsOffset
        self.hotStringsOffset = parsed.hotStringsOffset
        self.hotStringsLength = parsed.hotStringsLength
        self.wordsOffset = parsed.wordsOffset
        self.wordStringsOffset = parsed.wordStringsOffset
        self.wordStringsLength = parsed.wordStringsLength
    }

    deinit {
        switch backing {
        case .mapped(let ptr, let length):
            Darwin.munmap(UnsafeMutableRawPointer(mutating: ptr), length)
        case .owned(let ptr, _):
            ptr.deallocate()
        }
    }

    private struct ParsedHeader {
        let stamp: FileStamp
        let segmentCount: Int
        let turnCount: Int
        let wordCount: Int
        let isSortedByStart: Bool
        let hasMissingTurns: Bool
        let minStart: Double
        let maxStart: Double
        let detailOffset: Int
        let turnsOffset: Int
        let hotStringsOffset: Int
        let hotStringsLength: Int
        let wordsOffset: Int
        let wordStringsOffset: Int
        let wordStringsLength: Int
    }

    private static func parseHeader(base: UnsafeRawPointer, byteCount: Int, expectedStamp: FileStamp) -> ParsedHeader? {
        guard byteCount >= headerSize else { return nil }
        let magic = base.loadUnaligned(fromByteOffset: 0, as: UInt64.self)
        let version = base.loadUnaligned(fromByteOffset: 8, as: UInt32.self)
        guard magic == Self.magic, version == Self.version else { return nil }

        let headerFlags = base.loadUnaligned(fromByteOffset: 12, as: UInt32.self)
        let stamp = FileStamp(
            ino: base.loadUnaligned(fromByteOffset: 16, as: UInt64.self),
            size: base.loadUnaligned(fromByteOffset: 24, as: UInt64.self),
            mtimeSec: base.loadUnaligned(fromByteOffset: 32, as: Int64.self),
            mtimeNsec: base.loadUnaligned(fromByteOffset: 40, as: Int64.self))
        guard stamp == expectedStamp else { return nil }

        let segmentCount = Int(base.loadUnaligned(fromByteOffset: 48, as: UInt32.self))
        let turnCount = Int(base.loadUnaligned(fromByteOffset: 52, as: UInt32.self))
        let wordCount = Int(base.loadUnaligned(fromByteOffset: 56, as: UInt32.self))
        let minStart = Double(bitPattern: base.loadUnaligned(fromByteOffset: 64, as: UInt64.self))
        let maxStart = Double(bitPattern: base.loadUnaligned(fromByteOffset: 72, as: UInt64.self))
        let detailOffset = Int(base.loadUnaligned(fromByteOffset: 80, as: UInt32.self))
        let turnsOffset = Int(base.loadUnaligned(fromByteOffset: 84, as: UInt32.self))
        let hotStringsOffset = Int(base.loadUnaligned(fromByteOffset: 88, as: UInt32.self))
        let hotStringsLength = Int(base.loadUnaligned(fromByteOffset: 92, as: UInt32.self))
        let wordsOffset = Int(base.loadUnaligned(fromByteOffset: 96, as: UInt32.self))
        let wordStringsOffset = Int(base.loadUnaligned(fromByteOffset: 100, as: UInt32.self))
        let wordStringsLength = Int(base.loadUnaligned(fromByteOffset: 104, as: UInt32.self))
        let totalSize = Int(base.loadUnaligned(fromByteOffset: 108, as: UInt32.self))

        guard totalSize == byteCount else { return nil }
        let indexEnd = headerSize + segmentCount * indexStride
        let detailEnd = detailOffset + segmentCount * detailStride
        let turnsEnd = turnsOffset + turnCount * turnStride
        let hotEnd = hotStringsOffset + hotStringsLength
        let wordsEnd = wordsOffset + wordCount * wordStride
        let wordStrEnd = wordStringsOffset + wordStringsLength
        guard indexEnd <= detailOffset,
            detailEnd <= turnsOffset,
            turnsEnd <= hotStringsOffset,
            hotEnd <= wordsOffset,
            wordsEnd <= wordStringsOffset,
            wordStrEnd <= byteCount
        else { return nil }

        return ParsedHeader(
            stamp: stamp,
            segmentCount: segmentCount,
            turnCount: turnCount,
            wordCount: wordCount,
            isSortedByStart: (headerFlags & headerSortedByStart) != 0,
            hasMissingTurns: (headerFlags & headerHasMissingTurns) != 0,
            minStart: minStart,
            maxStart: maxStart,
            detailOffset: detailOffset,
            turnsOffset: turnsOffset,
            hotStringsOffset: hotStringsOffset,
            hotStringsLength: hotStringsLength,
            wordsOffset: wordsOffset,
            wordStringsOffset: wordStringsOffset,
            wordStringsLength: wordStringsLength)
    }

    // MARK: - Field readers

    @inline(__always)
    private func indexBase(_ index: Int) -> Int {
        Self.headerSize + index * Self.indexStride
    }

    @inline(__always)
    private func detailBase(_ index: Int) -> Int {
        detailOffset + index * Self.detailStride
    }

    @inline(__always)
    func id(at index: Int) -> UUID {
        let uuid = base.loadUnaligned(fromByteOffset: indexBase(index), as: uuid_t.self)
        return UUID(uuid: uuid)
    }

    @inline(__always)
    func startInterval(at index: Int) -> Double {
        Double(bitPattern: base.loadUnaligned(fromByteOffset: indexBase(index) + 16, as: UInt64.self))
    }

    @inline(__always)
    func start(at index: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: startInterval(at: index))
    }

    @inline(__always)
    func end(at index: Int) -> Date {
        Date(timeIntervalSinceReferenceDate: Double(bitPattern: base.loadUnaligned(fromByteOffset: indexBase(index) + 24, as: UInt64.self)))
    }

    @inline(__always)
    func confidence(at index: Int) -> Float {
        Float(bitPattern: base.loadUnaligned(fromByteOffset: indexBase(index) + 32, as: UInt32.self))
    }

    @inline(__always)
    func flags(at index: Int) -> UInt32 {
        base.loadUnaligned(fromByteOffset: indexBase(index) + 36, as: UInt32.self)
    }

    @inline(__always)
    func hasTurns(at index: Int) -> Bool {
        (flags(at: index) & Self.segHasTurns) != 0
    }

    @inline(__always)
    func hasCallId(at index: Int) -> Bool {
        (flags(at: index) & Self.segHasCallId) != 0
    }

    @inline(__always)
    func track(at index: Int) -> CallTrack? {
        switch (flags(at: index) & Self.segTrackMask) >> Self.segTrackShift {
        case 1: return .mic
        case 2: return .remote
        default: return nil
        }
    }

    @inline(__always)
    func reviewed(at index: Int) -> Bool? {
        switch (flags(at: index) & Self.segReviewedMask) >> Self.segReviewedShift {
        case 1: return false
        case 2: return true
        default: return nil
        }
    }

    @inline(__always)
    private func hotString(offset: Int, length: Int) -> String {
        guard length > 0, offset >= 0, offset + length <= hotStringsLength else { return "" }
        let start = hotStringsOffset + offset
        let buf = UnsafeBufferPointer(start: (base + start).assumingMemoryBound(to: UInt8.self), count: length)
        return String(decoding: buf, as: UTF8.self)
    }

    @inline(__always)
    private func wordString(offset: Int, length: Int) -> String {
        guard length > 0, offset >= 0, offset + length <= wordStringsLength else { return "" }
        let start = wordStringsOffset + offset
        let buf = UnsafeBufferPointer(start: (base + start).assumingMemoryBound(to: UInt8.self), count: length)
        return String(decoding: buf, as: UTF8.self)
    }

    func text(at index: Int) -> String {
        let d = detailBase(index)
        let off = Int(base.loadUnaligned(fromByteOffset: d + 0, as: UInt32.self))
        let len = Int(base.loadUnaligned(fromByteOffset: d + 4, as: UInt32.self))
        return hotString(offset: off, length: len)
    }

    func audioFile(at index: Int) -> String {
        let d = detailBase(index)
        let off = Int(base.loadUnaligned(fromByteOffset: d + 8, as: UInt32.self))
        let len = Int(base.loadUnaligned(fromByteOffset: d + 12, as: UInt32.self))
        return hotString(offset: off, length: len)
    }

    func recordingId(at index: Int) -> String? {
        guard (flags(at: index) & Self.segHasRecordingId) != 0 else { return nil }
        let d = detailBase(index)
        let off = Int(base.loadUnaligned(fromByteOffset: d + 16, as: UInt32.self))
        let len = Int(base.loadUnaligned(fromByteOffset: d + 20, as: UInt32.self))
        return hotString(offset: off, length: len)
    }

    func language(at index: Int) -> String? {
        guard (flags(at: index) & Self.segHasLanguage) != 0 else { return nil }
        let d = detailBase(index)
        let off = Int(base.loadUnaligned(fromByteOffset: d + 24, as: UInt32.self))
        let len = Int(base.loadUnaligned(fromByteOffset: d + 28, as: UInt32.self))
        return hotString(offset: off, length: len)
    }

    func heardAs(at index: Int) -> String? {
        guard (flags(at: index) & Self.segHasHeardAs) != 0 else { return nil }
        let d = detailBase(index)
        let off = Int(base.loadUnaligned(fromByteOffset: d + 32, as: UInt32.self))
        let len = Int(base.loadUnaligned(fromByteOffset: d + 36, as: UInt32.self))
        return hotString(offset: off, length: len)
    }

    func callId(at index: Int) -> String? {
        guard (flags(at: index) & Self.segHasCallId) != 0 else { return nil }
        let d = detailBase(index)
        let off = Int(base.loadUnaligned(fromByteOffset: d + 40, as: UInt32.self))
        let len = Int(base.loadUnaligned(fromByteOffset: d + 44, as: UInt32.self))
        return hotString(offset: off, length: len)
    }

    func turns(at index: Int) -> [SpeakerTurn]? {
        guard (flags(at: index) & Self.segHasTurns) != 0 else { return nil }
        let d = detailBase(index)
        let startIdx = Int(base.loadUnaligned(fromByteOffset: d + 48, as: UInt32.self))
        let count = Int(base.loadUnaligned(fromByteOffset: d + 52, as: UInt32.self))
        guard count > 0, startIdx >= 0, startIdx + count <= turnCount else { return [] }
        var result: [SpeakerTurn] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let t = turnsOffset + (startIdx + i) * Self.turnStride
            let tFlags = base.loadUnaligned(fromByteOffset: t + 40, as: UInt32.self)
            let speakerId: UUID? =
                (tFlags & Self.turnHasSpeakerId) != 0
                ? UUID(uuid: base.loadUnaligned(fromByteOffset: t, as: uuid_t.self)) : nil
            let tStart = Double(bitPattern: base.loadUnaligned(fromByteOffset: t + 16, as: UInt64.self))
            let tEnd = Double(bitPattern: base.loadUnaligned(fromByteOffset: t + 24, as: UInt64.self))
            let textOff = Int(base.loadUnaligned(fromByteOffset: t + 32, as: UInt32.self))
            let textLen = Int(base.loadUnaligned(fromByteOffset: t + 36, as: UInt32.self))
            let isManual: Bool?
            switch (tFlags & Self.turnManualMask) >> Self.turnManualShift {
            case 1: isManual = false
            case 2: isManual = true
            default: isManual = nil
            }
            result.append(
                SpeakerTurn(
                    speakerId: speakerId, start: tStart, end: tEnd,
                    text: hotString(offset: textOff, length: textLen), isManual: isManual))
        }
        return result
    }

    func words(at index: Int) -> [TimedWord]? {
        guard (flags(at: index) & Self.segHasWords) != 0 else { return nil }
        let d = detailBase(index)
        let startIdx = Int(base.loadUnaligned(fromByteOffset: d + 56, as: UInt32.self))
        let count = Int(base.loadUnaligned(fromByteOffset: d + 60, as: UInt32.self))
        guard count > 0, startIdx >= 0, startIdx + count <= wordCount else { return [] }
        var result: [TimedWord] = []
        result.reserveCapacity(count)
        for i in 0..<count {
            let w = wordsOffset + (startIdx + i) * Self.wordStride
            let wStart = Double(bitPattern: base.loadUnaligned(fromByteOffset: w, as: UInt64.self))
            let wEnd = Double(bitPattern: base.loadUnaligned(fromByteOffset: w + 8, as: UInt64.self))
            let textOff = Int(base.loadUnaligned(fromByteOffset: w + 16, as: UInt32.self))
            let textLen = Int(base.loadUnaligned(fromByteOffset: w + 20, as: UInt32.self))
            result.append(TimedWord(text: wordString(offset: textOff, length: textLen), start: wStart, end: wEnd))
        }
        return result
    }

    func segments() -> [TranscriptSegment] {
        guard segmentCount > 0 else { return [] }
        var out: [TranscriptSegment] = []
        out.reserveCapacity(segmentCount)
        for i in 0..<segmentCount {
            out.append(TranscriptSegment(cached: self, index: UInt32(i)))
        }
        return out
    }
}

/// Manages per-day binary transcript caches keyed on each `transcript.jsonl`'s `(ino, size, mtime)`.
enum TranscriptCache {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var memoryCache: [String: CachedDay] = [:]

    static func cacheURL(in dataURL: URL) -> URL {
        dataURL.appendingPathComponent("Cache/transcripts", isDirectory: true)
    }

    /// Loads one day's cached binary representation, rebuilding it if the source file changed.
    static func loadDay(dayName: String, rootURL: URL, cacheDir: URL) -> CachedDay? {
        let jsonlPath = rootURL.path + "/" + dayName + "/transcript.jsonl"
        let cachePath = cacheDir.path + "/" + dayName + ".tcache"
        guard let stamp = FileStamp.of(path: jsonlPath) else {
            lock.withLock { memoryCache[cachePath] = nil }
            unlink(cachePath)
            return nil
        }

        if let existing = lock.withLock({ memoryCache[cachePath] }), existing.stamp == stamp {
            return existing
        }

        if let mapped = CachedDay(mappedPath: cachePath, expectedStamp: stamp) {
            lock.withLock { memoryCache[cachePath] = mapped }
            return mapped
        }

        guard let rebuilt = buildDay(jsonlPath: jsonlPath, cacheDir: cacheDir, cachePath: cachePath) else {
            return nil
        }
        lock.withLock { memoryCache[cachePath] = rebuilt }
        return rebuilt
    }

    /// Loads every day under `rootURL` sorted by `start`.
    static func loadAll(rootURL: URL, cacheDir: URL) -> [TranscriptSegment] {
        let days = loadAllDays(rootURL: rootURL, cacheDir: cacheDir)
        guard !days.isEmpty else { return [] }
        var totalCount = 0
        var alreadySorted = true
        var lastMax = -Double.infinity
        for day in days {
            totalCount += day.segmentCount
            if day.segmentCount > 0 {
                if !day.isSortedByStart || day.minStart < lastMax {
                    alreadySorted = false
                }
                lastMax = day.maxStart
            }
        }
        var all: [TranscriptSegment] = []
        all.reserveCapacity(totalCount)
        for day in days {
            for i in 0..<day.segmentCount {
                all.append(TranscriptSegment(cached: day, index: UInt32(i)))
            }
        }
        if !alreadySorted {
            all.sort { $0.start < $1.start }
        }
        return all
    }

    /// Loads all `CachedDay` objects in chronological day-folder order.
    static func loadAllDays(rootURL: URL, cacheDir: URL) -> [CachedDay] {
        let dayNames = dayDirectoryNames(at: rootURL.path)
        guard !dayNames.isEmpty else { return [] }
        var days: [CachedDay] = []
        days.reserveCapacity(dayNames.count)
        for name in dayNames {
            if let day = loadDay(dayName: name, rootURL: rootURL, cacheDir: cacheDir) {
                days.append(day)
            }
        }
        return days
    }

    /// Lists `YYYY-MM-DD` directory names under `rootPath` in chronological order.
    static func dayDirectoryNames(at rootPath: String) -> [String] {
        guard let dir = opendir(rootPath) else { return [] }
        defer { closedir(dir) }
        var names: [String] = []
        while let entry = readdir(dir) {
            let nameLen = Int(entry.pointee.d_namlen)
            guard nameLen == 10 else { continue }
            let ok = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: 10) { b in
                    isDayName(b)
                }
            }
            if ok {
                let str = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                    ptr.withMemoryRebound(to: UInt8.self, capacity: 10) { b in
                        String(decoding: UnsafeBufferPointer(start: b, count: 10), as: UTF8.self)
                    }
                }
                names.append(str)
            }
        }
        names.sort()
        return names
    }

    @inline(__always)
    private static func isDayName(_ b: UnsafePointer<UInt8>) -> Bool {
        func digit(_ c: UInt8) -> Bool { c >= 0x30 && c <= 0x39 }
        return digit(b[0]) && digit(b[1]) && digit(b[2]) && digit(b[3])
            && b[4] == 0x2D
            && digit(b[5]) && digit(b[6])
            && b[7] == 0x2D
            && digit(b[8]) && digit(b[9])
    }

    /// Invalidates a day's in-memory entry (used by tests to exercise disk mmap).
    static func invalidate(dayName: String, cacheDir: URL) {
        let cachePath = cacheDir.path + "/" + dayName + ".tcache"
        lock.withLock { memoryCache[cachePath] = nil }
    }

    /// Removes a day's cached entry from memory and deletes its `.tcache` file
    /// on disk, so rewritten or forgotten speech does not linger on disk.
    static func remove(dayName: String, cacheDir: URL) {
        let cachePath = cacheDir.path + "/" + dayName + ".tcache"
        lock.withLock { memoryCache[cachePath] = nil }
        unlink(cachePath)
    }

    // MARK: - Building a day cache from transcript.jsonl

    private static func buildDay(jsonlPath: String, cacheDir: URL, cachePath: String) -> CachedDay? {
        let fd = Darwin.open(jsonlPath, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard let stampBefore = FileStamp.of(fd: fd) else { return nil }

        let fileSize = Int(stampBefore.size)
        var builder = DayCacheBuilder()
        if fileSize > 0 {
            let mapped = Darwin.mmap(nil, fileSize, PROT_READ, MAP_PRIVATE, fd, 0)
            if mapped != MAP_FAILED, let raw = mapped {
                defer { Darwin.munmap(raw, fileSize) }
                let buffer = UnsafeBufferPointer(start: raw.assumingMemoryBound(to: UInt8.self), count: fileSize)
                builder.parseJSONL(buffer)
            } else {
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: jsonlPath)) else { return nil }
                data.withUnsafeBytes { raw in
                    builder.parseJSONL(raw.bindMemory(to: UInt8.self))
                }
            }
        }

        let bytes = builder.finalize(stamp: stampBefore)
        guard !bytes.isEmpty else { return nil }

        // Only persist if the source didn't change mid-read.
        let stampAfter = FileStamp.of(fd: fd)
        if stampAfter == stampBefore, writeAtomic(bytes: bytes, cacheDir: cacheDir, cachePath: cachePath) {
            if let mapped = CachedDay(mappedPath: cachePath, expectedStamp: stampBefore) {
                return mapped
            }
        }
        return CachedDay(bytes: bytes, expectedStamp: stampBefore)
    }

    private static func writeAtomic(bytes: [UInt8], cacheDir: URL, cachePath: String) -> Bool {
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let tmpPath = "\(cachePath).\(getpid()).\(UInt64.random(in: 0...UInt64.max)).tmp"
        let fd = Darwin.open(tmpPath, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard fd >= 0 else { return false }
        var ok = true
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base + written, raw.count - written)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    ok = false
                    break
                }
                written += n
            }
        }
        if Darwin.close(fd) != 0 { ok = false }
        guard ok else {
            unlink(tmpPath)
            return false
        }
        if Darwin.rename(tmpPath, cachePath) != 0 {
            unlink(tmpPath)
            return false
        }
        return true
    }
}

// MARK: - Fast UTF-8 JSONL parser & binary builder

private struct DayCacheBuilder {
    private struct IndexEntry {
        var id: uuid_t
        var start: Double
        var end: Double
        var confidence: Float
        var flags: UInt32
    }

    private struct DetailEntry {
        var textOff: UInt32 = 0
        var textLen: UInt32 = 0
        var audioOff: UInt32 = 0
        var audioLen: UInt32 = 0
        var recOff: UInt32 = 0
        var recLen: UInt32 = 0
        var langOff: UInt32 = 0
        var langLen: UInt32 = 0
        var heardOff: UInt32 = 0
        var heardLen: UInt32 = 0
        var callOff: UInt32 = 0
        var callLen: UInt32 = 0
        var turnsStart: UInt32 = 0
        var turnsCount: UInt32 = 0
        var wordsStart: UInt32 = 0
        var wordsCount: UInt32 = 0
    }

    private struct TurnEntry {
        var speakerId: uuid_t
        var start: Double
        var end: Double
        var textOff: UInt32
        var textLen: UInt32
        var flags: UInt32
    }

    private struct WordEntry {
        var start: Double
        var end: Double
        var textOff: UInt32
        var textLen: UInt32
    }

    private var indices: [IndexEntry] = []
    private var details: [DetailEntry] = []
    private var turns: [TurnEntry] = []
    private var hotStrings: [UInt8] = []
    private var words: [WordEntry] = []
    private var wordStrings: [UInt8] = []
    /// Interns repeated small strings (`recordingId`, `callId`, `language`).
    private var internedHot: [String: (UInt32, UInt32)] = [:]

    private var isSortedByStart = true
    private var hasMissingTurns = false
    private var minStart = Double.infinity
    private var maxStart = -Double.infinity
    private var previousStart = -Double.infinity

    mutating func parseJSONL(_ bytes: UnsafeBufferPointer<UInt8>) {
        let count = bytes.count
        var lineStart = 0
        while lineStart < count {
            var lineEnd = lineStart
            while lineEnd < count && bytes[lineEnd] != 0x0A {
                lineEnd += 1
            }
            if lineEnd > lineStart {
                var trimmedStart = lineStart
                while trimmedStart < lineEnd
                    && (bytes[trimmedStart] == 0x20 || bytes[trimmedStart] == 0x09 || bytes[trimmedStart] == 0x0D)
                {
                    trimmedStart += 1
                }
                if trimmedStart < lineEnd {
                    let slice = UnsafeBufferPointer(rebasing: bytes[trimmedStart..<lineEnd])
                    if !parseLineFast(slice) {
                        // Fallback to standard JSONDecoder for any unusual line format.
                        let data = Data(slice)
                        if let decoded = try? TranscriptStore.fallbackDecode(data) {
                            append(decoded)
                        }
                    }
                }
            }
            lineStart = lineEnd + 1
        }
    }

    private mutating func appendHotString(_ bytes: UnsafeBufferPointer<UInt8>) -> (UInt32, UInt32) {
        let off = UInt32(hotStrings.count)
        hotStrings.append(contentsOf: bytes)
        return (off, UInt32(bytes.count))
    }

    private mutating func appendHotString(_ string: String) -> (UInt32, UInt32) {
        let off = UInt32(hotStrings.count)
        hotStrings.append(contentsOf: string.utf8)
        return (off, UInt32(hotStrings.count) - off)
    }

    private mutating func internHotString(_ string: String) -> (UInt32, UInt32) {
        if let existing = internedHot[string] { return existing }
        let span = appendHotString(string)
        internedHot[string] = span
        return span
    }

    private mutating func appendWordString(_ bytes: UnsafeBufferPointer<UInt8>) -> (UInt32, UInt32) {
        let off = UInt32(wordStrings.count)
        wordStrings.append(contentsOf: bytes)
        return (off, UInt32(wordStrings.count) - off)
    }

    private mutating func appendWordString(_ string: String) -> (UInt32, UInt32) {
        let off = UInt32(wordStrings.count)
        wordStrings.append(contentsOf: string.utf8)
        return (off, UInt32(wordStrings.count) - off)
    }

    private mutating func append(_ segment: TranscriptSegment) {
        let start = segment.start.timeIntervalSinceReferenceDate
        let end = segment.end.timeIntervalSinceReferenceDate
        recordStart(start)

        var flags: UInt32 = 0
        var detail = DetailEntry()

        let textSpan = appendHotString(segment.text)
        detail.textOff = textSpan.0
        detail.textLen = textSpan.1

        let audioSpan = appendHotString(segment.audioFile)
        detail.audioOff = audioSpan.0
        detail.audioLen = audioSpan.1

        if let recordingId = segment.recordingId {
            flags |= CachedDay.segHasRecordingId
            let span = internHotString(recordingId)
            detail.recOff = span.0
            detail.recLen = span.1
        }
        if let language = segment.language {
            flags |= CachedDay.segHasLanguage
            let span = internHotString(language)
            detail.langOff = span.0
            detail.langLen = span.1
        }
        if let heardAs = segment.heardAs {
            flags |= CachedDay.segHasHeardAs
            let span = appendHotString(heardAs)
            detail.heardOff = span.0
            detail.heardLen = span.1
        }
        if let callId = segment.callId {
            flags |= CachedDay.segHasCallId
            let span = internHotString(callId)
            detail.callOff = span.0
            detail.callLen = span.1
        }
        if let track = segment.track {
            let code: UInt32 = track == .mic ? 1 : 2
            flags |= code << CachedDay.segTrackShift
        }
        if let reviewed = segment.reviewed {
            let code: UInt32 = reviewed ? 2 : 1
            flags |= code << CachedDay.segReviewedShift
        }
        if let segTurns = segment.turns {
            flags |= CachedDay.segHasTurns
            detail.turnsStart = UInt32(turns.count)
            detail.turnsCount = UInt32(segTurns.count)
            for turn in segTurns {
                var tFlags: UInt32 = 0
                let speakerUuid: uuid_t
                if let sp = turn.speakerId {
                    tFlags |= CachedDay.turnHasSpeakerId
                    speakerUuid = sp.uuid
                } else {
                    speakerUuid = zeroUUID
                }
                if let manual = turn.isManual {
                    tFlags |= (manual ? 2 : 1) << CachedDay.turnManualShift
                }
                let tSpan = (segTurns.count == 1 && turn.text == segment.text)
                    ? textSpan : appendHotString(turn.text)
                turns.append(
                    TurnEntry(
                        speakerId: speakerUuid, start: turn.start, end: turn.end,
                        textOff: tSpan.0, textLen: tSpan.1, flags: tFlags))
            }
        } else {
            hasMissingTurns = true
        }
        if let segWords = segment.words {
            flags |= CachedDay.segHasWords
            detail.wordsStart = UInt32(words.count)
            detail.wordsCount = UInt32(segWords.count)
            for word in segWords {
                let wSpan = appendWordString(word.text)
                words.append(WordEntry(start: word.start, end: word.end, textOff: wSpan.0, textLen: wSpan.1))
            }
        }

        indices.append(
            IndexEntry(id: segment.id.uuid, start: start, end: end, confidence: segment.confidence, flags: flags))
        details.append(detail)
    }

    @inline(__always)
    private mutating func recordStart(_ start: Double) {
        if !indices.isEmpty && start < previousStart {
            isSortedByStart = false
        }
        previousStart = start
        if start < minStart { minStart = start }
        if start > maxStart { maxStart = start }
    }

    // MARK: - Zero-copy JSON line parser

    private mutating func parseLineFast(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        // Save rollback lengths in case this line falls back to JSONDecoder.
        let savedHotLen = hotStrings.count
        let savedTurnsLen = turns.count
        let savedWordsLen = words.count
        let savedWordStringsLen = wordStrings.count
        func rollback() -> Bool {
            hotStrings.removeSubrange(savedHotLen...)
            internedHot = internedHot.filter { Int($0.value.0) < savedHotLen }
            turns.removeSubrange(savedTurnsLen...)
            words.removeSubrange(savedWordsLen...)
            wordStrings.removeSubrange(savedWordStringsLen...)
            return false
        }

        var cursor = JSONCursor(bytes: bytes)
        cursor.skipWS()
        guard cursor.consume(0x7B) else { return rollback() } // '{'

        var hasId = false
        var id = zeroUUID
        var hasStart = false
        var start = 0.0
        var hasEnd = false
        var end = 0.0
        var hasText = false
        var hasConfidence = false
        var confidence: Float = 0
        var hasAudioFile = false
        var flags: UInt32 = 0
        var detail = DetailEntry()

        cursor.skipWS()
        if !cursor.consume(0x7D) { // '}'
            while true {
                cursor.skipWS()
                guard let keySlice = cursor.readSimpleKey() else { return rollback() }
                cursor.skipWS()
                guard cursor.consume(0x3A) else { return rollback() } // ':'
                cursor.skipWS()

                switch keySlice.count {
                case 2 where keySlice.equals("id"):
                    guard let u = cursor.readUUIDString() else { return rollback() }
                    id = u
                    hasId = true
                case 3 where keySlice.equals("end"):
                    guard let d = cursor.readISO8601Date() else { return rollback() }
                    end = d
                    hasEnd = true
                case 4 where keySlice.equals("text"):
                    guard let span = cursor.readStringInto(&hotStrings) else { return rollback() }
                    detail.textOff = span.0
                    detail.textLen = span.1
                    hasText = true
                case 5 where keySlice.equals("start"):
                    guard let d = cursor.readISO8601Date() else { return rollback() }
                    start = d
                    hasStart = true
                case 5 where keySlice.equals("turns"):
                    if cursor.consumeNull() {
                        // nil
                    } else {
                        guard cursor.consume(0x5B) else { return rollback() } // '['
                        flags |= CachedDay.segHasTurns
                        detail.turnsStart = UInt32(turns.count)
                        cursor.skipWS()
                        if !cursor.consume(0x5D) { // ']'
                            while true {
                                cursor.skipWS()
                                guard let turn = cursor.readTurn(into: &hotStrings) else { return rollback() }
                                turns.append(turn)
                                cursor.skipWS()
                                if cursor.consume(0x2C) { continue } // ','
                                guard cursor.consume(0x5D) else { return rollback() } // ']'
                                break
                            }
                        }
                        detail.turnsCount = UInt32(turns.count) - detail.turnsStart
                    }
                case 5 where keySlice.equals("words"):
                    if cursor.consumeNull() {
                        // nil
                    } else {
                        guard cursor.consume(0x5B) else { return rollback() } // '['
                        flags |= CachedDay.segHasWords
                        detail.wordsStart = UInt32(words.count)
                        cursor.skipWS()
                        if !cursor.consume(0x5D) { // ']'
                            while true {
                                cursor.skipWS()
                                guard let word = cursor.readWord(into: &wordStrings) else { return rollback() }
                                words.append(word)
                                cursor.skipWS()
                                if cursor.consume(0x2C) { continue } // ','
                                guard cursor.consume(0x5D) else { return rollback() } // ']'
                                break
                            }
                        }
                        detail.wordsCount = UInt32(words.count) - detail.wordsStart
                    }
                case 5 where keySlice.equals("track"):
                    if cursor.consumeNull() {
                        // nil
                    } else {
                        guard let raw = cursor.readSimpleKey() else { return rollback() }
                        if raw.equals("mic") {
                            flags |= 1 << CachedDay.segTrackShift
                        } else if raw.equals("remote") {
                            flags |= 2 << CachedDay.segTrackShift
                        } else {
                            return rollback()
                        }
                    }
                case 6 where keySlice.equals("callId"):
                    if cursor.consumeNull() {
                        // nil
                    } else {
                        guard let span = cursor.readInternedString(into: &hotStrings, intern: &internedHot) else {
                            return rollback()
                        }
                        flags |= CachedDay.segHasCallId
                        detail.callOff = span.0
                        detail.callLen = span.1
                    }
                case 7 where keySlice.equals("heardAs"):
                    if cursor.consumeNull() {
                        // nil
                    } else {
                        guard let span = cursor.readStringInto(&hotStrings) else { return rollback() }
                        flags |= CachedDay.segHasHeardAs
                        detail.heardOff = span.0
                        detail.heardLen = span.1
                    }
                case 8 where keySlice.equals("language"):
                    if cursor.consumeNull() {
                        // nil
                    } else {
                        guard let span = cursor.readInternedString(into: &hotStrings, intern: &internedHot) else {
                            return rollback()
                        }
                        flags |= CachedDay.segHasLanguage
                        detail.langOff = span.0
                        detail.langLen = span.1
                    }
                case 8 where keySlice.equals("reviewed"):
                    if cursor.consumeNull() {
                        // nil
                    } else if let b = cursor.readBool() {
                        flags |= (b ? 2 : 1) << CachedDay.segReviewedShift
                    } else {
                        return rollback()
                    }
                case 9 where keySlice.equals("audioFile"):
                    guard let span = cursor.readStringInto(&hotStrings) else { return rollback() }
                    detail.audioOff = span.0
                    detail.audioLen = span.1
                    hasAudioFile = true
                case 10 where keySlice.equals("confidence"):
                    guard let f = cursor.readFloat() else { return rollback() }
                    confidence = f
                    hasConfidence = true
                case 11 where keySlice.equals("recordingId"):
                    if cursor.consumeNull() {
                        // nil
                    } else {
                        guard let span = cursor.readInternedString(into: &hotStrings, intern: &internedHot) else {
                            return rollback()
                        }
                        flags |= CachedDay.segHasRecordingId
                        detail.recOff = span.0
                        detail.recLen = span.1
                    }
                default:
                    guard cursor.skipValue() else { return rollback() }
                }

                cursor.skipWS()
                if cursor.consume(0x2C) { continue } // ','
                guard cursor.consume(0x7D) else { return rollback() } // '}'
                break
            }
        }
        cursor.skipWS()
        guard cursor.isAtEnd else { return rollback() }
        guard hasId && hasStart && hasEnd && hasText && hasConfidence && hasAudioFile else { return rollback() }

        // Deduplicate single-turn text when identical to segment.text (true for ~70% of segments).
        if (flags & CachedDay.segHasTurns) != 0 && detail.turnsCount == 1 {
            let tIdx = Int(detail.turnsStart)
            let tOff = Int(turns[tIdx].textOff)
            let tLen = Int(turns[tIdx].textLen)
            let sOff = Int(detail.textOff)
            let sLen = Int(detail.textLen)
            if tLen == sLen && tOff + tLen == hotStrings.count && tOff != sOff {
                var same = true
                for k in 0..<sLen where hotStrings[sOff + k] != hotStrings[tOff + k] {
                    same = false
                    break
                }
                if same {
                    hotStrings.removeSubrange(tOff...)
                    turns[tIdx].textOff = detail.textOff
                    turns[tIdx].textLen = detail.textLen
                }
            }
        }

        if (flags & CachedDay.segHasTurns) == 0 {
            hasMissingTurns = true
        }
        recordStart(start)
        indices.append(IndexEntry(id: id, start: start, end: end, confidence: confidence, flags: flags))
        details.append(detail)
        return true
    }

    // MARK: - Finalize into flat binary layout

    func finalize(stamp: FileStamp) -> [UInt8] {
        let segCount = indices.count
        let turnCount = turns.count
        let wordCount = words.count

        let indexBytes = segCount * CachedDay.indexStride
        let detailOffset = align8(CachedDay.headerSize + indexBytes)
        let detailBytes = segCount * CachedDay.detailStride
        let turnsOffset = align8(detailOffset + detailBytes)
        let turnsBytes = turnCount * CachedDay.turnStride
        let hotStringsOffset = align8(turnsOffset + turnsBytes)
        let hotStringsLength = hotStrings.count
        let wordsOffset = align8(hotStringsOffset + hotStringsLength)
        let wordsBytes = wordCount * CachedDay.wordStride
        let wordStringsOffset = align8(wordsOffset + wordsBytes)
        let wordStringsLength = wordStrings.count
        let totalSize = wordStringsOffset + wordStringsLength
        guard totalSize <= Int(UInt32.max) else { return [] }

        var out = [UInt8](repeating: 0, count: totalSize)
        out.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return }
            var headerFlags: UInt32 = 0
            if isSortedByStart { headerFlags |= CachedDay.headerSortedByStart }
            if hasMissingTurns { headerFlags |= CachedDay.headerHasMissingTurns }

            base.storeBytes(of: CachedDay.magic, toByteOffset: 0, as: UInt64.self)
            base.storeBytes(of: CachedDay.version, toByteOffset: 8, as: UInt32.self)
            base.storeBytes(of: headerFlags, toByteOffset: 12, as: UInt32.self)
            base.storeBytes(of: stamp.ino, toByteOffset: 16, as: UInt64.self)
            base.storeBytes(of: stamp.size, toByteOffset: 24, as: UInt64.self)
            base.storeBytes(of: stamp.mtimeSec, toByteOffset: 32, as: Int64.self)
            base.storeBytes(of: stamp.mtimeNsec, toByteOffset: 40, as: Int64.self)
            base.storeBytes(of: UInt32(segCount), toByteOffset: 48, as: UInt32.self)
            base.storeBytes(of: UInt32(turnCount), toByteOffset: 52, as: UInt32.self)
            base.storeBytes(of: UInt32(wordCount), toByteOffset: 56, as: UInt32.self)
            base.storeBytes(of: UInt32(0), toByteOffset: 60, as: UInt32.self)
            base.storeBytes(of: (segCount > 0 ? minStart : 0).bitPattern, toByteOffset: 64, as: UInt64.self)
            base.storeBytes(of: (segCount > 0 ? maxStart : 0).bitPattern, toByteOffset: 72, as: UInt64.self)
            base.storeBytes(of: UInt32(detailOffset), toByteOffset: 80, as: UInt32.self)
            base.storeBytes(of: UInt32(turnsOffset), toByteOffset: 84, as: UInt32.self)
            base.storeBytes(of: UInt32(hotStringsOffset), toByteOffset: 88, as: UInt32.self)
            base.storeBytes(of: UInt32(hotStringsLength), toByteOffset: 92, as: UInt32.self)
            base.storeBytes(of: UInt32(wordsOffset), toByteOffset: 96, as: UInt32.self)
            base.storeBytes(of: UInt32(wordStringsOffset), toByteOffset: 100, as: UInt32.self)
            base.storeBytes(of: UInt32(wordStringsLength), toByteOffset: 104, as: UInt32.self)
            base.storeBytes(of: UInt32(totalSize), toByteOffset: 108, as: UInt32.self)

            // Section 1: SegmentIndex
            var off = CachedDay.headerSize
            for entry in indices {
                base.storeBytes(of: entry.id, toByteOffset: off + 0, as: uuid_t.self)
                base.storeBytes(of: entry.start.bitPattern, toByteOffset: off + 16, as: UInt64.self)
                base.storeBytes(of: entry.end.bitPattern, toByteOffset: off + 24, as: UInt64.self)
                base.storeBytes(of: entry.confidence.bitPattern, toByteOffset: off + 32, as: UInt32.self)
                base.storeBytes(of: entry.flags, toByteOffset: off + 36, as: UInt32.self)
                off += CachedDay.indexStride
            }

            // Section 2: SegmentDetail
            off = detailOffset
            for entry in details {
                base.storeBytes(of: entry.textOff, toByteOffset: off + 0, as: UInt32.self)
                base.storeBytes(of: entry.textLen, toByteOffset: off + 4, as: UInt32.self)
                base.storeBytes(of: entry.audioOff, toByteOffset: off + 8, as: UInt32.self)
                base.storeBytes(of: entry.audioLen, toByteOffset: off + 12, as: UInt32.self)
                base.storeBytes(of: entry.recOff, toByteOffset: off + 16, as: UInt32.self)
                base.storeBytes(of: entry.recLen, toByteOffset: off + 20, as: UInt32.self)
                base.storeBytes(of: entry.langOff, toByteOffset: off + 24, as: UInt32.self)
                base.storeBytes(of: entry.langLen, toByteOffset: off + 28, as: UInt32.self)
                base.storeBytes(of: entry.heardOff, toByteOffset: off + 32, as: UInt32.self)
                base.storeBytes(of: entry.heardLen, toByteOffset: off + 36, as: UInt32.self)
                base.storeBytes(of: entry.callOff, toByteOffset: off + 40, as: UInt32.self)
                base.storeBytes(of: entry.callLen, toByteOffset: off + 44, as: UInt32.self)
                base.storeBytes(of: entry.turnsStart, toByteOffset: off + 48, as: UInt32.self)
                base.storeBytes(of: entry.turnsCount, toByteOffset: off + 52, as: UInt32.self)
                base.storeBytes(of: entry.wordsStart, toByteOffset: off + 56, as: UInt32.self)
                base.storeBytes(of: entry.wordsCount, toByteOffset: off + 60, as: UInt32.self)
                off += CachedDay.detailStride
            }

            // Section 3: Turns
            off = turnsOffset
            for entry in turns {
                base.storeBytes(of: entry.speakerId, toByteOffset: off + 0, as: uuid_t.self)
                base.storeBytes(of: entry.start.bitPattern, toByteOffset: off + 16, as: UInt64.self)
                base.storeBytes(of: entry.end.bitPattern, toByteOffset: off + 24, as: UInt64.self)
                base.storeBytes(of: entry.textOff, toByteOffset: off + 32, as: UInt32.self)
                base.storeBytes(of: entry.textLen, toByteOffset: off + 36, as: UInt32.self)
                base.storeBytes(of: entry.flags, toByteOffset: off + 40, as: UInt32.self)
                off += CachedDay.turnStride
            }

            // Section 4: Hot Strings
            if !hotStrings.isEmpty {
                hotStrings.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress {
                        (base + hotStringsOffset).copyMemory(from: srcBase, byteCount: hotStringsLength)
                    }
                }
            }

            // Section 5: Words
            off = wordsOffset
            for entry in words {
                base.storeBytes(of: entry.start.bitPattern, toByteOffset: off + 0, as: UInt64.self)
                base.storeBytes(of: entry.end.bitPattern, toByteOffset: off + 8, as: UInt64.self)
                base.storeBytes(of: entry.textOff, toByteOffset: off + 16, as: UInt32.self)
                base.storeBytes(of: entry.textLen, toByteOffset: off + 20, as: UInt32.self)
                off += CachedDay.wordStride
            }

            // Section 6: Word Strings
            if !wordStrings.isEmpty {
                wordStrings.withUnsafeBytes { src in
                    if let srcBase = src.baseAddress {
                        (base + wordStringsOffset).copyMemory(from: srcBase, byteCount: wordStringsLength)
                    }
                }
            }
        }
        return out
    }

    @inline(__always)
    private func align8(_ n: Int) -> Int {
        (n + 7) & ~7
    }

    // MARK: - Low-level JSON cursor

    private struct ByteSpan {
        let base: UnsafePointer<UInt8>
        let count: Int

        @inline(__always)
        func equals(_ literal: StaticString) -> Bool {
            guard count == literal.utf8CodeUnitCount else { return false }
            let target = literal.utf8Start
            for i in 0..<count where base[i] != target[i] { return false }
            return true
        }
    }

    private struct JSONCursor {
        let bytes: UnsafeBufferPointer<UInt8>
        var pos = 0

        @inline(__always)
        var isAtEnd: Bool { pos >= bytes.count }

        @inline(__always)
        mutating func skipWS() {
            while pos < bytes.count {
                let c = bytes[pos]
                if c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A {
                    pos += 1
                } else {
                    break
                }
            }
        }

        @inline(__always)
        mutating func consume(_ byte: UInt8) -> Bool {
            guard pos < bytes.count && bytes[pos] == byte else { return false }
            pos += 1
            return true
        }

        @inline(__always)
        mutating func consumeNull() -> Bool {
            guard pos + 4 <= bytes.count,
                bytes[pos] == 0x6E, bytes[pos + 1] == 0x75, bytes[pos + 2] == 0x6C, bytes[pos + 3] == 0x6C
            else { return false }
            pos += 4
            return true
        }

        @inline(__always)
        mutating func readBool() -> Bool? {
            if pos + 4 <= bytes.count,
                bytes[pos] == 0x74, bytes[pos + 1] == 0x72, bytes[pos + 2] == 0x75, bytes[pos + 3] == 0x65
            {
                pos += 4
                return true
            }
            if pos + 5 <= bytes.count,
                bytes[pos] == 0x66, bytes[pos + 1] == 0x61, bytes[pos + 2] == 0x6C,
                bytes[pos + 3] == 0x73, bytes[pos + 4] == 0x65
            {
                pos += 5
                return false
            }
            return nil
        }

        /// Reads a JSON string with no escape sequences (for keys and enum values).
        @inline(__always)
        mutating func readSimpleKey() -> ByteSpan? {
            guard pos < bytes.count && bytes[pos] == 0x22 else { return nil }
            pos += 1
            let start = pos
            while pos < bytes.count {
                let c = bytes[pos]
                if c == 0x22 {
                    let span = ByteSpan(base: bytes.baseAddress! + start, count: pos - start)
                    pos += 1
                    return span
                }
                if c == 0x5C || c < 0x20 { return nil }
                pos += 1
            }
            return nil
        }

        /// Reads a JSON string, unescaping directly into `pool`, and returns `(offset, length)`.
        mutating func readStringInto(_ pool: inout [UInt8]) -> (UInt32, UInt32)? {
            guard pos < bytes.count && bytes[pos] == 0x22 else { return nil }
            pos += 1
            let startOffset = UInt32(pool.count)
            var chunkStart = pos
            while pos < bytes.count {
                let c = bytes[pos]
                if c == 0x22 { // '"'
                    if pos > chunkStart {
                        pool.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[chunkStart..<pos]))
                    }
                    pos += 1
                    return (startOffset, UInt32(pool.count) - startOffset)
                }
                if c == 0x5C { // '\'
                    if pos > chunkStart {
                        pool.append(contentsOf: UnsafeBufferPointer(rebasing: bytes[chunkStart..<pos]))
                    }
                    pos += 1
                    guard pos < bytes.count else { return nil }
                    let esc = bytes[pos]
                    pos += 1
                    switch esc {
                    case 0x22: pool.append(0x22) // \"
                    case 0x5C: pool.append(0x5C) // \\
                    case 0x2F: pool.append(0x2F) // \/
                    case 0x62: pool.append(0x08) // \b
                    case 0x66: pool.append(0x0C) // \f
                    case 0x6E: pool.append(0x0A) // \n
                    case 0x72: pool.append(0x0D) // \r
                    case 0x74: pool.append(0x09) // \t
                    case 0x75: // \uXXXX
                        guard let u1 = readHex4() else { return nil }
                        let scalarValue: UInt32
                        if u1 >= 0xD800 && u1 <= 0xDBFF {
                            guard pos + 2 <= bytes.count, bytes[pos] == 0x5C, bytes[pos + 1] == 0x75 else {
                                return nil
                            }
                            pos += 2
                            guard let u2 = readHex4(), u2 >= 0xDC00 && u2 <= 0xDFFF else { return nil }
                            scalarValue = 0x10000 + ((UInt32(u1) - 0xD800) << 10) + (UInt32(u2) - 0xDC00)
                        } else if u1 >= 0xDC00 && u1 <= 0xDFFF {
                            return nil
                        } else {
                            scalarValue = UInt32(u1)
                        }
                        guard let scalar = UnicodeScalar(scalarValue) else { return nil }
                        for byte in scalar.utf8 { pool.append(byte) }
                    default:
                        return nil
                    }
                    chunkStart = pos
                    continue
                }
                if c < 0x20 { return nil }
                pos += 1
            }
            return nil
        }

        mutating func readInternedString(
            into pool: inout [UInt8], intern: inout [String: (UInt32, UInt32)]
        ) -> (UInt32, UInt32)? {
            let before = pool.count
            guard let span = readStringInto(&pool) else { return nil }
            let key = String(decoding: pool[before..<pool.count], as: UTF8.self)
            if let existing = intern[key] {
                pool.removeSubrange(before...)
                return existing
            }
            intern[key] = span
            return span
        }

        @inline(__always)
        private mutating func readHex4() -> UInt16? {
            guard pos + 4 <= bytes.count else { return nil }
            var val: UInt16 = 0
            for _ in 0..<4 {
                guard let nibble = hexNibble(bytes[pos]) else { return nil }
                val = (val << 4) | UInt16(nibble)
                pos += 1
            }
            return val
        }

        mutating func readUUIDString() -> uuid_t? {
            guard let span = readSimpleKey(), span.count == 36 else { return nil }
            let b = span.base
            guard b[8] == 0x2D && b[13] == 0x2D && b[18] == 0x2D && b[23] == 0x2D else { return nil }
            @inline(__always)
            func byteAt(_ i: Int) -> UInt8? {
                guard let hi = hexNibble(b[i]), let lo = hexNibble(b[i + 1]) else { return nil }
                return (hi << 4) | lo
            }
            guard let b0 = byteAt(0), let b1 = byteAt(2), let b2 = byteAt(4), let b3 = byteAt(6),
                let b4 = byteAt(9), let b5 = byteAt(11),
                let b6 = byteAt(14), let b7 = byteAt(16),
                let b8 = byteAt(19), let b9 = byteAt(21),
                let b10 = byteAt(24), let b11 = byteAt(26), let b12 = byteAt(28),
                let b13 = byteAt(30), let b14 = byteAt(32), let b15 = byteAt(34)
            else { return nil }
            return (b0, b1, b2, b3, b4, b5, b6, b7, b8, b9, b10, b11, b12, b13, b14, b15)
        }

        /// Parses `YYYY-MM-DDTHH:MM:SS.mmmZ` directly into `timeIntervalSinceReferenceDate`.
        mutating func readISO8601Date() -> Double? {
            guard let span = readSimpleKey() else { return nil }
            let b = span.base
            guard span.count == 24,
                b[4] == 0x2D, b[7] == 0x2D, b[10] == 0x54,
                b[13] == 0x3A, b[16] == 0x3A, b[19] == 0x2E, b[23] == 0x5A
            else { return nil }
            @inline(__always)
            func d(_ i: Int) -> Int64? {
                let c = b[i]
                guard c >= 0x30 && c <= 0x39 else { return nil }
                return Int64(c - 0x30)
            }
            guard let y0 = d(0), let y1 = d(1), let y2 = d(2), let y3 = d(3),
                let m0 = d(5), let m1 = d(6),
                let d0 = d(8), let d1 = d(9),
                let h0 = d(11), let h1 = d(12),
                let n0 = d(14), let n1 = d(15),
                let s0 = d(17), let s1 = d(18),
                let f0 = d(20), let f1 = d(21), let f2 = d(22)
            else { return nil }
            let year = y0 * 1000 + y1 * 100 + y2 * 10 + y3
            let month = m0 * 10 + m1
            let day = d0 * 10 + d1
            let hour = h0 * 10 + h1
            let minute = n0 * 10 + n1
            let second = s0 * 10 + s1
            let millis = f0 * 100 + f1 * 10 + f2
            guard month >= 1 && month <= 12 && day >= 1 && day <= 31
                && hour <= 23 && minute <= 59 && second <= 59
            else { return nil }
            let daysSince1970 = daysFromCivil(year: year, month: month, day: day)
            let secondsSince1970 = daysSince1970 * 86400 + hour * 3600 + minute * 60 + second
            return Date(timeIntervalSince1970: Double(secondsSince1970) + Double(millis) / 1000.0)
                .timeIntervalSinceReferenceDate
        }

        mutating func readDouble() -> Double? {
            let start = pos
            while pos < bytes.count {
                let c = bytes[pos]
                if (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x2B || c == 0x2E || c == 0x65 || c == 0x45 {
                    pos += 1
                } else {
                    break
                }
            }
            let len = pos - start
            guard len > 0 && len < 64 else { return nil }
            var stackBuf: (
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
            ) = (
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
            )
            return withUnsafeMutableBytes(of: &stackBuf) { raw in
                let dst = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                raw.baseAddress!.copyMemory(from: bytes.baseAddress! + start, byteCount: len)
                dst[len] = 0
                var endPtr: UnsafeMutablePointer<CChar>?
                let value = strtod(dst, &endPtr)
                guard let endPtr, endPtr == dst + len else { return nil }
                return value
            }
        }

        mutating func readFloat() -> Float? {
            let start = pos
            while pos < bytes.count {
                let c = bytes[pos]
                if (c >= 0x30 && c <= 0x39) || c == 0x2D || c == 0x2B || c == 0x2E || c == 0x65 || c == 0x45 {
                    pos += 1
                } else {
                    break
                }
            }
            let len = pos - start
            guard len > 0 && len < 64 else { return nil }
            var stackBuf: (
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
            ) = (
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0
            )
            return withUnsafeMutableBytes(of: &stackBuf) { raw in
                let dst = raw.baseAddress!.assumingMemoryBound(to: CChar.self)
                raw.baseAddress!.copyMemory(from: bytes.baseAddress! + start, byteCount: len)
                dst[len] = 0
                var endPtr: UnsafeMutablePointer<CChar>?
                let value = strtof(dst, &endPtr)
                guard let endPtr, endPtr == dst + len else { return nil }
                return value
            }
        }

        mutating func readTurn(into pool: inout [UInt8]) -> TurnEntry? {
            guard consume(0x7B) else { return nil } // '{'
            var speakerId = zeroUUID
            var tFlags: UInt32 = 0
            var start = 0.0
            var end = 0.0
            var hasStart = false
            var hasEnd = false
            var hasText = false
            var textOff: UInt32 = 0
            var textLen: UInt32 = 0

            skipWS()
            if !consume(0x7D) {
                while true {
                    skipWS()
                    guard let key = readSimpleKey() else { return nil }
                    skipWS()
                    guard consume(0x3A) else { return nil }
                    skipWS()
                    switch key.count {
                    case 3 where key.equals("end"):
                        guard let v = readDouble() else { return nil }
                        end = v
                        hasEnd = true
                    case 4 where key.equals("text"):
                        guard let span = readStringInto(&pool) else { return nil }
                        textOff = span.0
                        textLen = span.1
                        hasText = true
                    case 5 where key.equals("start"):
                        guard let v = readDouble() else { return nil }
                        start = v
                        hasStart = true
                    case 8 where key.equals("isManual"):
                        if consumeNull() {
                            // nil
                        } else if let b = readBool() {
                            tFlags |= (b ? 2 : 1) << CachedDay.turnManualShift
                        } else {
                            return nil
                        }
                    case 9 where key.equals("speakerId"):
                        if consumeNull() {
                            // nil
                        } else {
                            guard let u = readUUIDString() else { return nil }
                            speakerId = u
                            tFlags |= CachedDay.turnHasSpeakerId
                        }
                    default:
                        guard skipValue() else { return nil }
                    }
                    skipWS()
                    if consume(0x2C) { continue }
                    guard consume(0x7D) else { return nil }
                    break
                }
            }
            guard hasStart && hasEnd && hasText else { return nil }
            return TurnEntry(
                speakerId: speakerId, start: start, end: end, textOff: textOff, textLen: textLen, flags: tFlags)
        }

        mutating func readWord(into pool: inout [UInt8]) -> WordEntry? {
            guard consume(0x7B) else { return nil } // '{'
            var start = 0.0
            var end = 0.0
            var hasStart = false
            var hasEnd = false
            var hasText = false
            var textOff: UInt32 = 0
            var textLen: UInt32 = 0

            skipWS()
            if !consume(0x7D) {
                while true {
                    skipWS()
                    guard let key = readSimpleKey() else { return nil }
                    skipWS()
                    guard consume(0x3A) else { return nil }
                    skipWS()
                    if key.count == 1 {
                        switch key.base[0] {
                        case 0x77: // 'w'
                            guard let span = readStringInto(&pool) else { return nil }
                            textOff = span.0
                            textLen = span.1
                            hasText = true
                        case 0x73: // 's'
                            guard let v = readDouble() else { return nil }
                            start = v
                            hasStart = true
                        case 0x65: // 'e'
                            guard let v = readDouble() else { return nil }
                            end = v
                            hasEnd = true
                        default:
                            guard skipValue() else { return nil }
                        }
                    } else {
                        guard skipValue() else { return nil }
                    }
                    skipWS()
                    if consume(0x2C) { continue }
                    guard consume(0x7D) else { return nil }
                    break
                }
            }
            guard hasStart && hasEnd && hasText else { return nil }
            return WordEntry(start: start, end: end, textOff: textOff, textLen: textLen)
        }

        mutating func skipValue() -> Bool {
            skipWS()
            guard pos < bytes.count else { return false }
            switch bytes[pos] {
            case 0x22: // '"'
                pos += 1
                while pos < bytes.count {
                    let c = bytes[pos]
                    pos += 1
                    if c == 0x22 { return true }
                    if c == 0x5C {
                        guard pos < bytes.count else { return false }
                        pos += 1
                    }
                }
                return false
            case 0x7B: // '{'
                pos += 1
                skipWS()
                if consume(0x7D) { return true }
                while true {
                    skipWS()
                    guard skipValue() else { return false }
                    skipWS()
                    guard consume(0x3A) else { return false }
                    guard skipValue() else { return false }
                    skipWS()
                    if consume(0x2C) { continue }
                    return consume(0x7D)
                }
            case 0x5B: // '['
                pos += 1
                skipWS()
                if consume(0x5D) { return true }
                while true {
                    guard skipValue() else { return false }
                    skipWS()
                    if consume(0x2C) { continue }
                    return consume(0x5D)
                }
            case 0x74: // true
                return readBool() == true
            case 0x66: // false
                return readBool() == false
            case 0x6E: // null
                return consumeNull()
            default:
                return readDouble() != nil
            }
        }
    }
}

private let zeroUUID: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

@inline(__always)
private func hexNibble(_ c: UInt8) -> UInt8? {
    if c >= 0x30 && c <= 0x39 { return c - 0x30 }
    if c >= 0x41 && c <= 0x46 { return c - 0x41 + 10 }
    if c >= 0x61 && c <= 0x66 { return c - 0x61 + 10 }
    return nil
}

/// Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm).
@inline(__always)
private func daysFromCivil(year: Int64, month: Int64, day: Int64) -> Int64 {
    let y = month <= 2 ? year - 1 : year
    let era = (y >= 0 ? y : y - 399) / 400
    let yoe = y - era * 400
    let mp = (month + 9) % 12
    let doy = (153 * mp + 2) / 5 + day - 1
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
    return era * 146097 + doe - 719468
}
