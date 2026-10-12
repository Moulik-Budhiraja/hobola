import AVFoundation
import AppKit
import FluidAudio
import Observation
import ServiceManagement

@MainActor
@Observable
final class AppModel {
    enum Status: Equatable {
        case loadingModels(progress: Double?)
        case needsMicrophoneAccess
        case listening
        case hearingSpeech
        case paused
        case failed(String)
    }

    enum PauseReason: Hashable {
        case user
        case sleep
        case screenLocked
    }

    private(set) var status: Status = .loadingModels(progress: nil)
    private(set) var segments: [TranscriptSegment] = []
    private(set) var partialText: String?
    private(set) var pauseReasons: Set<PauseReason> = []

    private let store = TranscriptStore()
    private let capture = AudioCapture(chunkSize: Transcriber.chunkSize)
    private var transcriber: Transcriber?
    private var captureTask: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var isReconciling = false
    private var needsReconcile = false
    private var needsRestart = false

    init() {
        capture.onConfigurationChange = { [weak self] in
            Task { await self?.restartCapture() }
        }
        observeSystemEvents()
        Task { await start() }
    }

    var isUserPaused: Bool { pauseReasons.contains(.user) }

    var menuBarSymbol: String {
        switch status {
        case .hearingSpeech: "waveform.circle.fill"
        case .listening: "waveform"
        case .loadingModels: "arrow.down.circle"
        case .paused, .needsMicrophoneAccess, .failed: "waveform.slash"
        }
    }

    private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            print("Failed to update launch at login: \(error)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func togglePause() {
        setPaused(!isUserPaused, reason: .user)
    }

    func openRecordingsFolder() {
        try? FileManager.default.createDirectory(at: TranscriptStore.rootURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(TranscriptStore.rootURL)
    }

    func openMicrophoneSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
        NSWorkspace.shared.open(url)
    }

    // MARK: - Pipeline

    private func start() async {
        segments = await store.loadSegments(for: Date())

        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            status = .needsMicrophoneAccess
            return
        }

        do {
            let vad = try await VadManager()
            let models = try await AsrModels.downloadAndLoad(version: .ultra) { progress in
                Task { @MainActor [weak self] in
                    self?.status = .loadingModels(progress: progress.fractionCompleted)
                }
            }
            let asr = AsrManager()
            try await asr.loadModels(models)
            transcriber = await Transcriber(vad: vad, asr: asr)
        } catch {
            status = .failed("Couldn't load models: \(error.localizedDescription)")
            return
        }

        await reconcileCapture()
    }

    private func setPaused(_ paused: Bool, reason: PauseReason) {
        if paused {
            pauseReasons.insert(reason)
        } else {
            pauseReasons.remove(reason)
        }
        Task { await reconcileCapture() }
    }

    private func restartCapture() async {
        needsRestart = true
        await reconcileCapture()
    }

    /// Starts or stops capture to match the current pause reasons. Stopping
    /// awaits the capture task, so calls that arrive meanwhile only set a flag
    /// and the running call loops until nothing has changed.
    private func reconcileCapture() async {
        needsReconcile = true
        guard transcriber != nil, !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        while needsReconcile {
            needsReconcile = false
            let shouldRun = pauseReasons.isEmpty
            let restart = needsRestart
            needsRestart = false

            if captureTask != nil && (!shouldRun || restart) {
                await stopCapture()
            }
            if shouldRun {
                if captureTask == nil { startCapture() }
            } else {
                status = .paused
            }
        }
    }

    private func startCapture() {
        guard let transcriber else { return }
        let stream: AsyncStream<[Float]>
        do {
            stream = try capture.start()
        } catch {
            status = .failed(error.localizedDescription)
            return
        }
        status = .listening

        let startDate = Date()
        captureTask = Task { [weak self] in
            await transcriber.reset(streamStartDate: startDate)
            for await chunk in stream {
                let events = await transcriber.process(chunk)
                await self?.handle(events)
            }
            await self?.handle(await transcriber.flush())
        }
    }

    private func stopCapture() async {
        capture.stop()
        await captureTask?.value
        captureTask = nil
        partialText = nil
    }

    private func handle(_ events: [TranscriberEvent]) async {
        for event in events {
            switch event {
            case .speechStarted:
                if status == .listening { status = .hearingSpeech }
            case .speechEnded:
                if status == .hearingSpeech { status = .listening }
                partialText = nil
            case .partial(let text):
                partialText = text
            case .utterance(let utterance):
                partialText = nil
                do {
                    let segment = try await store.save(utterance)
                    segments.append(segment)
                } catch {
                    print("Failed to save segment: \(error)")
                }
            }
        }
    }

    // MARK: - Sleep, wake and screen lock

    private func observeSystemEvents() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()

        let pairs: [(NotificationCenter, Notification.Name, PauseReason, Bool)] = [
            (workspace, NSWorkspace.willSleepNotification, .sleep, true),
            (workspace, NSWorkspace.didWakeNotification, .sleep, false),
            (distributed, Notification.Name("com.apple.screenIsLocked"), .screenLocked, true),
            (distributed, Notification.Name("com.apple.screenIsUnlocked"), .screenLocked, false),
        ]

        for (center, name, reason, paused) in pairs {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.setPaused(paused, reason: reason)
                }
            }
            observers.append((center, token))
        }
    }
}
