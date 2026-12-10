import CoreML
import Darwin
import FluidAudio
import Foundation

// MARK: - Shared ML IPC types

struct MLVadEvent: Codable, Sendable {
    enum Kind: String, Codable, Sendable {
        case speechStart
        case speechEnd
    }
    let kind: Kind
    let sampleIndex: Int
}

struct MLVadResult: Codable, Sendable {
    let probability: Float
    let event: MLVadEvent?
    /// True if the worker started fresh for this stream (e.g., after an idle
    /// exit or restart) so the caller should anchor `vadBaseSample`.
    let wasReset: Bool
}

struct MLTranscription: Codable, Sendable {
    let text: String
    let confidence: Float
    let words: [TimedWord]
}

struct MLVoiceSpan: Codable, Sendable {
    let start: Double
    let end: Double
    let activity: Float
}

struct MLDiarizedVoice: Codable, Sendable {
    let segments: [MLVoiceSpan]
    let embedding: [Float]?
}

struct MLSpeakerSegmentInput: Codable, Sendable {
    let id: UUID
    let start: Date
    let end: Date
    let text: String
    let audioPath: String
    let words: [TimedWord]?
}

struct MLSpeakerHeardOutput: Codable, Sendable {
    struct WordVoice: Codable, Sendable {
        let word: TimedWord
        let voice: Int?
    }
    struct Voice: Codable, Sendable {
        let embedding: [Float]?
        let soloSeconds: Double
        let date: Date
    }
    var voices: [Voice] = []
    var words: [UUID: [WordVoice]] = [:]
    var recovered: [UUID: [TimedWord]] = [:]
}

/// Abstracts all CoreML/FluidAudio inference so the main app process never
/// loads CoreML, Espresso IOSurfaces, Metal shaders, or Neural Engine memory.
protocol MLInferenceBackend: Sendable {
    func vadReset(streamId: String) async
    func vadProcess(
        streamId: String,
        chunk: [Float],
        minSpeech: Double,
        minSilence: Double,
        padding: Double
    ) async -> MLVadResult?
    func transcribe(_ samples: [Float]) async -> MLTranscription?
    func diarizeUtterance(_ samples: [Float]) async -> [MLDiarizedVoice]
    func extractEmbedding(_ samples: [Float]) async -> [Float]?
    func speakerPassListen(_ inputs: [MLSpeakerSegmentInput]) async -> MLSpeakerHeardOutput?
    func markStreamQuiet(streamId: String) async
}

// MARK: - Binary framed socket protocol

/// Framed message over a Unix domain socket:
///   [UInt32 headerLen LE][UInt32 binaryLen LE][JSON header bytes][optional Float32 raw bytes]
private enum MLFrameIO {
    static let maxHeaderBytes = 64 * 1024 * 1024
    static let maxBinaryBytes = 256 * 1024 * 1024

    static func writeAll(fd: Int32, pointer: UnsafeRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, pointer + offset, count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    static func readAll(fd: Int32, pointer: UnsafeMutableRawPointer, count: Int) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, pointer + offset, count - offset)
            if n > 0 {
                offset += n
            } else if n < 0 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    static func send<Header: Encodable>(fd: Int32, header: Header, floats: [Float] = []) -> Bool {
        guard let headerData = try? JSONEncoder().encode(header) else { return false }
        let binaryCount = floats.count * MemoryLayout<Float>.size
        var prefix = (UInt32(headerData.count).littleEndian, UInt32(binaryCount).littleEndian)
        let okPrefix = withUnsafeBytes(of: &prefix) { raw in
            writeAll(fd: fd, pointer: raw.baseAddress!, count: raw.count)
        }
        guard okPrefix else { return false }
        let okHeader = headerData.withUnsafeBytes { raw in
            raw.isEmpty || writeAll(fd: fd, pointer: raw.baseAddress!, count: raw.count)
        }
        guard okHeader else { return false }
        if !floats.isEmpty {
            let okBin = floats.withUnsafeBytes { raw in
                writeAll(fd: fd, pointer: raw.baseAddress!, count: raw.count)
            }
            guard okBin else { return false }
        }
        return true
    }

    static func receive<Header: Decodable>(fd: Int32, as type: Header.Type) -> (header: Header, floats: [Float])? {
        var prefix: (UInt32, UInt32) = (0, 0)
        let okPrefix = withUnsafeMutableBytes(of: &prefix) { raw in
            readAll(fd: fd, pointer: raw.baseAddress!, count: raw.count)
        }
        guard okPrefix else { return nil }
        let headerLen = Int(UInt32(littleEndian: prefix.0))
        let binaryLen = Int(UInt32(littleEndian: prefix.1))
        guard headerLen > 0, headerLen <= maxHeaderBytes, binaryLen >= 0, binaryLen <= maxBinaryBytes,
            binaryLen % MemoryLayout<Float>.size == 0
        else { return nil }

        var headerData = Data(count: headerLen)
        let okHeader = headerData.withUnsafeMutableBytes { raw in
            readAll(fd: fd, pointer: raw.baseAddress!, count: headerLen)
        }
        guard okHeader, let header = try? JSONDecoder().decode(Header.self, from: headerData) else { return nil }

        var floats: [Float] = []
        if binaryLen > 0 {
            let count = binaryLen / MemoryLayout<Float>.size
            floats = [Float](repeating: 0, count: count)
            let okBin = floats.withUnsafeMutableBytes { raw in
                readAll(fd: fd, pointer: raw.baseAddress!, count: binaryLen)
            }
            guard okBin else { return nil }
        }
        return (header, floats)
    }
}

private enum MLWorkerRequest: Codable, Sendable {
    case prepareModels
    case vadReset(streamId: String)
    case vadProcess(streamId: String, minSpeech: Double, minSilence: Double, padding: Double)
    case transcribe
    case diarizeUtterance
    case extractEmbedding
    case speakerListen(segments: [MLSpeakerSegmentInput])
    case shutdown
}

private enum MLWorkerResponse: Codable, Sendable {
    case ok
    case progress(Double)
    case vad(MLVadResult)
    case transcription(MLTranscription?)
    case diarized([MLDiarizedVoice])
    case embedding([Float]?)
    case speakerHeard(MLSpeakerHeardOutput?)
    case error(String)
}

// MARK: - Client (runs in the main Hobola process with ZERO CoreML loaded)

/// Manages two on-demand helper subprocesses (reusing the signed `Hobola`
/// executable) so the main app process stays CoreML-free and ~20 MB when idle:
///
/// 1. `live` worker (`Hobola ml-worker`): Stage 1 loads only 1 MB Silero VAD on
///    CPU; Stage 2 lazily loads Parakeet Ultra + Sortformer + WeSpeaker only
///    when speech is actually detected. Exits automatically after silence.
/// 2. `speaker` worker (`Hobola speaker-worker`): loads Nemotron-3 + WeSpeaker
///    only when `SpeakerPass` runs, reuses it across back-to-back Recheck
///    chunks, and exits shortly after so 100% of Nemotron-3's GPU/IOSurface
///    memory returns to the OS.
actor MLWorkerClient: MLInferenceBackend {
    static let liveWorkerArg = "ml-worker"
    static let speakerWorkerArg = "speaker-worker"

    private final class Connection {
        let process: Process
        let fd: Int32
        var loadedHeavy = false
        var activeStreams: Set<String> = []
        var lastUsed = Date()

        init(process: Process, fd: Int32) {
            self.process = process
            self.fd = fd
        }

        func close() {
            Darwin.close(fd)
            let proc = process
            DispatchQueue.global(qos: .utility).async {
                if proc.isRunning {
                    // Give the worker a brief moment to exit cleanly on EOF/shutdown.
                    usleep(100_000)
                    if proc.isRunning { proc.terminate() }
                }
                proc.waitUntilExit()
            }
        }
    }

    private var liveConn: Connection?
    private var speakerConn: Connection?
    private var liveIdleTask: Task<Void, Never>?
    private var speakerIdleTask: Task<Void, Never>?
    private var liveBusy = false
    private var liveWaiters: [CheckedContinuation<Void, Never>] = []
    private var speakerBusy = false
    private var speakerWaiters: [CheckedContinuation<Void, Never>] = []

    private func withLiveLock<T>(_ body: () async throws -> T) async rethrows -> T {
        while liveBusy {
            await withCheckedContinuation { liveWaiters.append($0) }
        }
        liveBusy = true
        defer {
            liveBusy = false
            if !liveWaiters.isEmpty { liveWaiters.removeFirst().resume() }
        }
        return try await body()
    }

    private func withSpeakerLock<T>(_ body: () async throws -> T) async rethrows -> T {
        while speakerBusy {
            await withCheckedContinuation { speakerWaiters.append($0) }
        }
        speakerBusy = true
        defer {
            speakerBusy = false
            if !speakerWaiters.isEmpty { speakerWaiters.removeFirst().resume() }
        }
        return try await body()
    }

    private let stage1IdleSeconds: TimeInterval
    private let stage2IdleSeconds: TimeInterval
    private let speakerIdleSeconds: TimeInterval

    init() {
        let env = ProcessInfo.processInfo.environment
        let overrideIdle = env["HOBOLA_WORKER_IDLE_SECONDS"].flatMap(Double.init)
        stage1IdleSeconds = overrideIdle ?? 30
        stage2IdleSeconds = overrideIdle ?? 120
        speakerIdleSeconds = env["HOBOLA_SPEAKER_WORKER_IDLE_SECONDS"].flatMap(Double.init) ?? 15
    }

    /// Checks whether all compiled live ML models are already cached on disk so
    /// launch can start listening immediately without spawning a worker.
    nonisolated static func hasLocalLiveModels() -> Bool {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let models = support.appendingPathComponent("FluidAudio/Models", isDirectory: true)
        let required = [
            "silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc",
            "parakeet-ultra/Encoder.mlmodelc",
            "parakeet-ultra/Decoder.mlmodelc",
            "parakeet-ultra/JointDecisionv3.mlmodelc",
            "parakeet-ultra/Preprocessor.mlmodelc",
            "sortformer/v3",
            "speaker-diarization/wespeaker_v2.mlmodelc",
            "speaker-diarization/pyannote_segmentation.mlmodelc",
        ]
        return required.allSatisfy { fm.fileExists(atPath: models.appendingPathComponent($0).path) }
    }

    /// Ensures models are downloaded and compiled (used only on first launch
    /// when local model files are missing). Shuts down the worker afterwards.
    func prepareModels(progress: @escaping @Sendable (Double?) -> Void) async throws {
        if Self.hasLocalLiveModels() { return }
        try await withLiveLock {
            let conn = try ensureLiveConnection()
            guard MLFrameIO.send(fd: conn.fd, header: MLWorkerRequest.prepareModels) else {
                dropLive()
                throw WorkerError.failed("Couldn't send prepare request to ML worker")
            }
            while true {
                guard let reply = await readResponse(fd: conn.fd) else {
                    dropLive()
                    throw WorkerError.failed("ML worker stopped while downloading models")
                }
                switch reply {
                case .progress(let fraction):
                    progress(fraction)
                case .ok:
                    // Exit the download worker right away so launch starts lean.
                    shutdownLiveLocked()
                    return
                case .error(let message):
                    dropLive()
                    throw WorkerError.failed(message)
                default:
                    break
                }
            }
        }
    }

    func vadReset(streamId: String) async {
        guard let conn = liveConn else { return }
        conn.activeStreams.remove(streamId)
        _ = await sendLive(.vadReset(streamId: streamId))
    }

    func markStreamQuiet(streamId: String) async {
        liveConn?.activeStreams.remove(streamId)
        scheduleLiveIdleCheck()
    }

    func vadProcess(
        streamId: String,
        chunk: [Float],
        minSpeech: Double,
        minSilence: Double,
        padding: Double
    ) async -> MLVadResult? {
        guard let resp = await sendLive(
            .vadProcess(streamId: streamId, minSpeech: minSpeech, minSilence: minSilence, padding: padding),
            floats: chunk,
            markHeavy: false,
            streamId: streamId
        ) else { return nil }
        if case .vad(let result) = resp { return result }
        return nil
    }

    func transcribe(_ samples: [Float]) async -> MLTranscription? {
        guard let resp = await sendLive(.transcribe, floats: samples, markHeavy: true) else { return nil }
        if case .transcription(let result) = resp { return result }
        return nil
    }

    func diarizeUtterance(_ samples: [Float]) async -> [MLDiarizedVoice] {
        guard let resp = await sendLive(.diarizeUtterance, floats: samples, markHeavy: true) else { return [] }
        if case .diarized(let voices) = resp { return voices }
        return []
    }

    func extractEmbedding(_ samples: [Float]) async -> [Float]? {
        guard let resp = await sendLive(.extractEmbedding, floats: samples, markHeavy: true) else { return nil }
        if case .embedding(let vector) = resp { return vector }
        return nil
    }

    func speakerPassListen(_ inputs: [MLSpeakerSegmentInput]) async -> MLSpeakerHeardOutput? {
        guard let resp = await sendSpeaker(.speakerListen(segments: inputs)) else { return nil }
        if case .speakerHeard(let heard) = resp { return heard }
        return nil
    }

    /// Terminates any running worker processes (called on app quit or tests).
    func shutdownAll() async {
        await withLiveLock { shutdownLiveLocked() }
        await withSpeakerLock { shutdownSpeakerLocked() }
    }

    /// True if a live worker subprocess is currently running.
    var isLiveWorkerRunning: Bool { liveConn?.process.isRunning == true }
    /// True if a speaker-pass worker subprocess is currently running.
    var isSpeakerWorkerRunning: Bool { speakerConn?.process.isRunning == true }

    // MARK: - Live worker lifecycle

    private func sendLive(
        _ request: MLWorkerRequest,
        floats: [Float] = [],
        markHeavy: Bool = false,
        streamId: String? = nil
    ) async -> MLWorkerResponse? {
        await withLiveLock {
            for attempt in 0..<2 {
                guard let conn = try? ensureLiveConnection() else { return nil }
                if markHeavy { conn.loadedHeavy = true }
                if let streamId { conn.activeStreams.insert(streamId) }
                conn.lastUsed = Date()
                scheduleLiveIdleCheck()

                let fd = conn.fd
                let sent = await Task.detached(priority: .userInitiated) {
                    MLFrameIO.send(fd: fd, header: request, floats: floats)
                }.value
                guard sent, let resp = await readResponse(fd: fd) else {
                    dropLive()
                    if attempt == 0 { continue }
                    return nil
                }
                conn.lastUsed = Date()
                scheduleLiveIdleCheck()
                return resp
            }
            return nil
        }
    }

    private func ensureLiveConnection() throws -> Connection {
        if let conn = liveConn, conn.process.isRunning {
            return conn
        }
        dropLive()
        let conn = try spawnWorker(arg: Self.liveWorkerArg)
        liveConn = conn
        return conn
    }

    private func scheduleLiveIdleCheck() {
        liveIdleTask?.cancel()
        guard let conn = liveConn else { return }
        let timeout = conn.loadedHeavy ? stage2IdleSeconds : stage1IdleSeconds
        liveIdleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.checkLiveIdle()
        }
    }

    private func checkLiveIdle() async {
        await withLiveLock {
            guard let conn = liveConn else { return }
            let timeout = conn.loadedHeavy ? stage2IdleSeconds : stage1IdleSeconds
            let idle = Date().timeIntervalSince(conn.lastUsed)
            if idle >= timeout - 0.25 {
                shutdownLiveLocked()
            } else {
                scheduleLiveIdleCheck()
            }
        }
    }

    private func shutdownLiveLocked() {
        liveIdleTask?.cancel()
        liveIdleTask = nil
        if let conn = liveConn {
            _ = MLFrameIO.send(fd: conn.fd, header: MLWorkerRequest.shutdown)
            conn.close()
            liveConn = nil
        }
        malloc_zone_pressure_relief(nil, 0)
    }

    private func dropLive() {
        liveIdleTask?.cancel()
        liveIdleTask = nil
        liveConn?.close()
        liveConn = nil
    }

    // MARK: - Speaker-pass worker lifecycle

    private func sendSpeaker(_ request: MLWorkerRequest) async -> MLWorkerResponse? {
        await withSpeakerLock {
            for attempt in 0..<2 {
                guard let conn = try? ensureSpeakerConnection() else { return nil }
                conn.lastUsed = Date()
                scheduleSpeakerIdleCheck()

                let fd = conn.fd
                let sent = await Task.detached(priority: .utility) {
                    MLFrameIO.send(fd: fd, header: request)
                }.value
                guard sent, let resp = await readResponse(fd: fd) else {
                    dropSpeaker()
                    if attempt == 0 { continue }
                    return nil
                }
                conn.lastUsed = Date()
                scheduleSpeakerIdleCheck()
                return resp
            }
            return nil
        }
    }

    private func ensureSpeakerConnection() throws -> Connection {
        if let conn = speakerConn, conn.process.isRunning {
            return conn
        }
        dropSpeaker()
        let conn = try spawnWorker(arg: Self.speakerWorkerArg)
        speakerConn = conn
        return conn
    }

    private func scheduleSpeakerIdleCheck() {
        speakerIdleTask?.cancel()
        let timeout = speakerIdleSeconds
        speakerIdleTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.checkSpeakerIdle()
        }
    }

    private func checkSpeakerIdle() async {
        await withSpeakerLock {
            guard let conn = speakerConn else { return }
            if Date().timeIntervalSince(conn.lastUsed) >= speakerIdleSeconds - 0.25 {
                shutdownSpeakerLocked()
            } else {
                scheduleSpeakerIdleCheck()
            }
        }
    }

    private func shutdownSpeakerLocked() {
        speakerIdleTask?.cancel()
        speakerIdleTask = nil
        if let conn = speakerConn {
            _ = MLFrameIO.send(fd: conn.fd, header: MLWorkerRequest.shutdown)
            conn.close()
            speakerConn = nil
        }
        malloc_zone_pressure_relief(nil, 0)
    }

    private func dropSpeaker() {
        speakerIdleTask?.cancel()
        speakerIdleTask = nil
        speakerConn?.close()
        speakerConn = nil
    }

    // MARK: - Spawning & socket transport

    private func readResponse(fd: Int32) async -> MLWorkerResponse? {
        await Task.detached(priority: .userInitiated) {
            MLFrameIO.receive(fd: fd, as: MLWorkerResponse.self)?.header
        }.value
    }

    private func spawnWorker(arg: String) throws -> Connection {
        guard let executable = Bundle.main.executableURL else {
            throw WorkerError.failed("Missing app executable")
        }
        let socketPath = NSTemporaryDirectory() + "hobola-\(arg)-\(getpid())-\(UUID().uuidString.prefix(8)).sock"
        unlink(socketPath)

        let listenFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw WorkerError.failed("socket() failed") }
        defer {
            Darwin.close(listenFD)
            unlink(socketPath)
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        guard pathBytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            throw WorkerError.failed("Socket path too long")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            pathBytes.withUnsafeBytes { src in
                raw.copyMemory(from: src)
            }
        }
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(listenFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(listenFD, 1) == 0 else {
            throw WorkerError.failed("bind/listen failed (\(errno))")
        }
        chmod(socketPath, 0o600)

        let process = Process()
        process.executableURL = executable
        process.arguments = [arg, "--socket", socketPath]
        var env = ProcessInfo.processInfo.environment
        for key in ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier", "DYLD_INSERT_LIBRARIES"] {
            env.removeValue(forKey: key)
        }
        process.environment = env
        // Send worker stdout to stderr so CoreML/FluidAudio logs stay visible without touching IPC.
        process.standardOutput = FileHandle.standardError
        try process.run()

        // Wait up to 15 seconds for the child to connect.
        var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
        let ready = Darwin.poll(&pfd, 1, 15_000)
        guard ready > 0 else {
            process.terminate()
            throw WorkerError.failed("ML worker timed out connecting")
        }
        let clientFD = Darwin.accept(listenFD, nil, nil)
        guard clientFD >= 0 else {
            process.terminate()
            throw WorkerError.failed("accept() failed (\(errno))")
        }
        var nosig: Int32 = 1
        setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        return Connection(process: process, fd: clientFD)
    }

    enum WorkerError: LocalizedError {
        case failed(String)
        var errorDescription: String? {
            switch self {
            case .failed(let msg): msg
            }
        }
    }
}

// MARK: - Subprocess entry points (`Hobola ml-worker` and `Hobola speaker-worker`)

enum MLWorkerProcess {
    static func run(mode: String, arguments: [String]) async -> Int32 {
        Darwin.signal(SIGPIPE, SIG_IGN)
        guard let idx = arguments.firstIndex(of: "--socket"), idx + 1 < arguments.count else {
            FileHandle.standardError.write(Data("Usage: Hobola \(mode) --socket <path>\n".utf8))
            return 1
        }
        let socketPath = arguments[idx + 1]
        guard let fd = connect(to: socketPath) else {
            FileHandle.standardError.write(Data("ML worker couldn't connect to \(socketPath)\n".utf8))
            return 1
        }
        defer { Darwin.close(fd) }

        if mode == MLWorkerClient.speakerWorkerArg {
            await runSpeakerLoop(fd: fd)
        } else {
            await runLiveLoop(fd: fd)
        }
        return 0
    }

    private static func connect(to path: String) -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
            Darwin.close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            bytes.withUnsafeBytes { src in raw.copyMemory(from: src) }
        }
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard res == 0 else {
            Darwin.close(fd)
            return nil
        }
        var nosig: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    // MARK: Live worker (Stage 1: Silero VAD on CPU; Stage 2: Parakeet + Sortformer + WeSpeaker)

    private static func runLiveLoop(fd: Int32) async {
        var vad: VadManager?
        var vadStates: [String: VadStreamState] = [:]
        var asr: AsrManager?
        var sortformer: OfflineSortformerDiarizer?
        var embedder: DiarizerManager?

        func ensureVad() async throws -> VadManager {
            if let vad { return vad }
            // CPU-only keeps Silero VAD tiny (~1 MB model, zero ANE/GPU setup).
            let loaded = try await VadManager(config: VadConfig(computeUnits: .cpuOnly))
            vad = loaded
            return loaded
        }

        func ensureAsr(progress: ((Double) -> Void)? = nil) async throws -> AsrManager {
            if let asr { return asr }
            let models = try await AsrModels.downloadAndLoad(version: .ultra) { p in
                progress?(p.fractionCompleted)
            }
            let manager = AsrManager()
            try await manager.loadModels(models)
            asr = manager
            return manager
        }

        func ensureDiarizers() async throws -> (OfflineSortformerDiarizer, DiarizerManager) {
            if let sortformer, let embedder { return (sortformer, embedder) }
            let sf = OfflineSortformerDiarizer()
            try await sf.initializeFromHuggingFace(computeUnits: .cpuAndNeuralEngine)
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            let embModels = try await DiarizerModels.downloadIfNeeded(configuration: config)
            let dm = DiarizerManager()
            dm.initialize(models: embModels)
            sortformer = sf
            embedder = dm
            return (sf, dm)
        }

        while let (request, floats) = MLFrameIO.receive(fd: fd, as: MLWorkerRequest.self) {
            switch request {
            case .shutdown:
                return

            case .prepareModels:
                do {
                    _ = try await ensureVad()
                    _ = try await ensureAsr { fraction in
                        _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.progress(fraction))
                    }
                    _ = try await ensureDiarizers()
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.ok)
                } catch {
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.error(error.localizedDescription))
                }

            case .vadReset(let streamId):
                if let vad {
                    vadStates[streamId] = await vad.makeStreamState()
                } else {
                    vadStates.removeValue(forKey: streamId)
                }
                _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.ok)

            case .vadProcess(let streamId, let minSpeech, let minSilence, let padding):
                do {
                    let manager = try await ensureVad()
                    let wasReset = vadStates[streamId] == nil
                    let state: VadStreamState
                    if let existing = vadStates[streamId] {
                        state = existing
                    } else {
                        state = await manager.makeStreamState()
                    }
                    let cfg = VadSegmentationConfig(
                        minSpeechDuration: minSpeech, minSilenceDuration: minSilence, speechPadding: padding)
                    let result = try await manager.processStreamingChunk(floats, state: state, config: cfg)
                    vadStates[streamId] = result.state
                    let event: MLVadEvent? = result.event.map { ev in
                        switch ev.kind {
                        case .speechStart: MLVadEvent(kind: .speechStart, sampleIndex: ev.sampleIndex)
                        case .speechEnd: MLVadEvent(kind: .speechEnd, sampleIndex: ev.sampleIndex)
                        }
                    }
                    _ = MLFrameIO.send(
                        fd: fd,
                        header: MLWorkerResponse.vad(MLVadResult(
                            probability: result.probability, event: event, wasReset: wasReset)))
                } catch {
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.error(error.localizedDescription))
                }

            case .transcribe:
                do {
                    let manager = try await ensureAsr()
                    var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                    let result = try await manager.transcribe(floats, decoderState: &state)
                    let words = buildWordTimings(from: result.tokenTimings ?? []).map {
                        TimedWord(text: $0.word, start: $0.startTime, end: $0.endTime)
                    }
                    _ = MLFrameIO.send(
                        fd: fd,
                        header: MLWorkerResponse.transcription(
                            MLTranscription(text: result.text, confidence: result.confidence, words: words)))
                } catch {
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.transcription(nil))
                }

            case .diarizeUtterance:
                do {
                    let (sf, dm) = try await ensureDiarizers()
                    let timeline = try sf.processComplete(floats)
                    let minVoiceSeconds = 0.4
                    let voices = timeline.speakers.values
                        .map { $0.finalizedSegments.map { (start: Double($0.startTime), end: Double($0.endTime), activity: $0.activity) } }
                        .filter { segs in segs.reduce(0) { $0 + $1.end - $1.start } >= minVoiceSeconds }

                    let maxEmbeddingSamples = 10 * VadManager.sampleRate
                    var out: [MLDiarizedVoice] = []
                    out.reserveCapacity(voices.count)
                    for (index, segs) in voices.enumerated() {
                        let others = voices.enumerated().filter { $0.offset != index }.flatMap(\.element)
                        let clip = SpeakerRegistry.soloAudio(segs, excluding: others, in: floats)
                        let emb: [Float]?
                        if clip.count >= VadManager.sampleRate / 2,
                            let raw = try? dm.extractSpeakerEmbedding(from: clip.prefix(maxEmbeddingSamples))
                        {
                            emb = SpeakerRegistry.normalized(raw)
                        } else {
                            emb = nil
                        }
                        out.append(MLDiarizedVoice(
                            segments: segs.map { MLVoiceSpan(start: $0.start, end: $0.end, activity: $0.activity) },
                            embedding: emb))
                    }
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.diarized(out))
                } catch {
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.diarized([]))
                }

            case .extractEmbedding:
                do {
                    let (_, dm) = try await ensureDiarizers()
                    let maxEmbeddingSamples = 10 * VadManager.sampleRate
                    if floats.count >= VadManager.sampleRate / 2,
                        let raw = try? dm.extractSpeakerEmbedding(from: floats.prefix(maxEmbeddingSamples))
                    {
                        _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.embedding(SpeakerRegistry.normalized(raw)))
                    } else {
                        _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.embedding(nil))
                    }
                } catch {
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.embedding(nil))
                }

            case .speakerListen:
                _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.error("Wrong worker mode"))
            }
        }
    }

    // MARK: Speaker-pass worker (Nemotron-3 + WeSpeaker, plus Parakeet only if word recovery needed)

    private static func runSpeakerLoop(fd: Int32) async {
        var diarizer: Nemotron3Diarizer?
        var embedder: DiarizerManager?
        var asr: AsrManager?

        func ensureModels() async throws -> (Nemotron3Diarizer, DiarizerManager) {
            if let diarizer, let embedder { return (diarizer, embedder) }
            let models = try await Nemotron3Models.loadFromHuggingFace(config: .offline)
            let nem = Nemotron3Diarizer(config: .offline, models: models)
            let config = MLModelConfiguration()
            config.computeUnits = .cpuAndNeuralEngine
            let embModels = try await DiarizerModels.downloadIfNeeded(configuration: config)
            let dm = DiarizerManager()
            dm.initialize(models: embModels)
            diarizer = nem
            embedder = dm
            return (nem, dm)
        }

        func ensureAsr() async throws -> AsrManager {
            if let asr { return asr }
            let models = try await AsrModels.downloadAndLoad(version: .ultra)
            let manager = AsrManager()
            try await manager.loadModels(models)
            asr = manager
            return manager
        }

        func embedSpeech(parts: [ArraySlice<Float>], using dm: DiarizerManager) -> [Float]? {
            let maxSamples = 10 * VadManager.sampleRate
            let maxWindows = 6
            let total = parts.reduce(0) { $0 + $1.count }
            func embedOne(_ clip: [Float]) -> [Float]? {
                guard clip.count >= VadManager.sampleRate / 2,
                    let raw = try? dm.extractSpeakerEmbedding(from: clip.prefix(maxSamples))
                else { return nil }
                return SpeakerRegistry.normalized(raw)
            }
            guard total > maxSamples else { return embedOne(SpeakerRegistry.samples(0..<total, of: parts)) }
            let count = min(maxWindows, total / maxSamples)
            let step = (total - maxSamples) / max(count - 1, 1)
            var sum: [Float]?
            for index in 0..<count {
                let start = index * step
                guard let vector = embedOne(SpeakerRegistry.samples(start..<start + maxSamples, of: parts)) else { continue }
                sum = sum.map { zip($0, vector).map(+) } ?? vector
            }
            return sum.map(SpeakerRegistry.normalized)
        }

        while let (request, _) = MLFrameIO.receive(fd: fd, as: MLWorkerRequest.self) {
            switch request {
            case .shutdown:
                return

            case .speakerListen(let inputs):
                do {
                    let (nem, dm) = try await ensureModels()
                    let rate = VadManager.sampleRate
                    let joinSamples = rate / 2
                    let minEmbeddingSamples = rate
                    var heard = MLSpeakerHeardOutput()
                    var joined: [Float] = []
                    joined.reserveCapacity(inputs.reduce(0) { total, item in
                        total + Int(item.end.timeIntervalSince(item.start) * 1.02 * Double(rate)) + joinSamples
                    })
                    var placed: [(input: MLSpeakerSegmentInput, offset: TimeInterval, words: [TimedWord])] = []
                    for item in inputs {
                        let url = URL(fileURLWithPath: item.audioPath)
                        guard let samples = try? AudioConverter().resampleAudioFile(url), !samples.isEmpty else { continue }
                        var words = item.words
                        if words == nil {
                            if let manager = try? await ensureAsr() {
                                var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
                                if let result = try? await manager.transcribe(samples, decoderState: &state) {
                                    let recognized = buildWordTimings(from: result.tokenTimings ?? []).map {
                                        TimedWord(text: $0.word, start: $0.startTime, end: $0.endTime)
                                    }
                                    let aligned = SpeakerPass.align(
                                        item.text, to: recognized, duration: Double(samples.count) / Double(rate))
                                    heard.recovered[item.id] = aligned
                                    words = aligned
                                }
                            }
                        }
                        placed.append((item, Double(joined.count) / Double(rate), words ?? []))
                        joined += samples
                        joined += [Float](repeating: 0, count: joinSamples)
                    }
                    guard !placed.isEmpty, let (probabilities, frames) = try? nem.processComplete(joined) else {
                        _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.speakerHeard(nil))
                        continue
                    }
                    let found = Nemotron3Diarizer.segments(probabilities: probabilities, frameCount: frames)
                        .map { (voice: $0.speakerIndex, start: Double($0.startSeconds), end: Double($0.endSeconds)) }

                    func slice(_ start: TimeInterval, _ end: TimeInterval) -> ArraySlice<Float> {
                        let lower = min(max(Int(start * Double(rate)), 0), joined.count)
                        let upper = min(max(Int(end * Double(rate)), lower), joined.count)
                        return joined[lower..<upper]
                    }

                    var voiceIndex: [Int: Int] = [:]
                    let lastDate = inputs.last?.end ?? Date()
                    for speaker in Set(found.map(\.voice)).sorted() {
                        let own = found.filter { $0.voice == speaker }
                        let others = found.filter { $0.voice != speaker }
                        var solo: [ArraySlice<Float>] = []
                        var all: [ArraySlice<Float>] = []
                        for span in own {
                            all.append(slice(span.start, span.end))
                            var cursor = span.start
                            for other in others where other.end > cursor && other.start < span.end {
                                if other.start > cursor { solo.append(slice(cursor, other.start)) }
                                cursor = max(cursor, other.end)
                            }
                            if cursor < span.end { solo.append(slice(cursor, span.end)) }
                        }
                        let soloCount = solo.reduce(0) { $0 + $1.count }
                        let allCount = all.reduce(0) { $0 + $1.count }
                        let clip = soloCount >= minEmbeddingSamples ? solo : all
                        let clipCount = soloCount >= minEmbeddingSamples ? soloCount : allCount
                        let emb = clipCount >= minEmbeddingSamples ? embedSpeech(parts: clip, using: dm) : nil
                        voiceIndex[speaker] = heard.voices.count
                        heard.voices.append(
                            MLSpeakerHeardOutput.Voice(
                                embedding: emb, soloSeconds: Double(soloCount) / Double(rate), date: lastDate))
                    }

                    for item in placed where !item.words.isEmpty {
                        let start = item.offset
                        let end = item.offset + item.input.end.timeIntervalSince(item.input.start)
                        let mine = found.filter { $0.end > start && $0.start < end }
                        guard !mine.isEmpty else { continue }
                        heard.words[item.input.id] = item.words.map { word in
                            let time = start + (word.start + word.end) / 2
                            let inside = mine.filter { $0.start <= time && time <= $0.end }
                            let span =
                                inside.max { ($0.end - $0.start) < ($1.end - $1.start) }
                                ?? mine.min {
                                    min(abs($0.start - time), abs($0.end - time)) < min(abs($1.start - time), abs($1.end - time))
                                }
                            return MLSpeakerHeardOutput.WordVoice(word: word, voice: span.flatMap { voiceIndex[$0.voice] })
                        }
                    }
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.speakerHeard(heard))
                } catch {
                    _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.speakerHeard(nil))
                }

            default:
                _ = MLFrameIO.send(fd: fd, header: MLWorkerResponse.error("Unsupported request in speaker worker"))
            }
        }
    }
}
