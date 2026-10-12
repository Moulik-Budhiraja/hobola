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
    private(set) var speakers: [UUID: SpeakerProfile] = [:]
    /// Topics from the segmenter, oldest first.
    private(set) var topics: [Topic] = []
    /// Notes by topic ID.
    private(set) var notes: [Int: Note] = [:]
    private(set) var speakerFlags: [SpeakerFlag] = []
    /// Utterance ID to its topic assignment.
    private(set) var topicAssignments: [UUID: TopicAssignment] = [:]
    /// Number of older utterances still waiting for speaker labels.
    private(set) var backfillRemaining = 0
    private(set) var isRecheckingUnknown = false
    /// Result of the last re-check, e.g. "Matched 9 of 49 unknown lines".
    private(set) var recheckSummary: String?

    private let store = TranscriptStore()
    private let capture = AudioCapture(chunkSize: Transcriber.chunkSize)
    private var transcriber: Transcriber?
    private var registry: SpeakerRegistry?
    private let segmenter = Segmenter()
    private let noteWriter = NoteWriter()
    private var segmenterTask: Task<Void, Never>?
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

            let sortformer = OfflineSortformerDiarizer()
            try await sortformer.initializeFromHuggingFace()
            let registry = SpeakerRegistry(
                sortformer: sortformer, embeddingModels: try await DiarizerModels.downloadIfNeeded())
            await registry.setOnChange { profiles in
                Task { @MainActor [weak self] in
                    self?.speakers = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
                }
            }
            self.registry = registry
            transcriber = await Transcriber(vad: vad, asr: asr, speakers: registry)
        } catch {
            status = .failed("Couldn't load models: \(error.localizedDescription)")
            return
        }

        await reconcileCapture()
        await backfillSpeakers()
        await reloadNotes()
        startSegmenting()
    }

    /// Labels speakers in utterances saved before speaker detection existed,
    /// oldest first so speaker numbers follow the order people were first heard.
    private func backfillSpeakers() async {
        guard let transcriber else { return }
        var pending: [(day: Date, segments: [TranscriptSegment])] = []
        for day in await store.days() {
            let missing = await store.loadSegments(for: day).filter { $0.turns == nil }
            if !missing.isEmpty { pending.append((day, missing)) }
        }
        backfillRemaining = pending.reduce(0) { $0 + $1.segments.count }

        for (day, segments) in pending {
            var updates: [UUID: [SpeakerTurn]] = [:]
            for segment in segments {
                let url = await store.audioURL(for: segment)
                if let samples = try? AudioConverter().resampleAudioFile(url),
                    let turns = await transcriber.speakerTurns(for: samples, at: segment.start)
                {
                    updates[segment.id] = turns
                }
                backfillRemaining -= 1
            }
            do {
                try await store.updateTurns(updates, on: day)
            } catch {
                print("Failed to save backfilled speakers: \(error)")
            }
            for index in self.segments.indices {
                if let turns = updates[self.segments[index].id] {
                    self.segments[index].turns = turns
                }
            }
        }
    }

    /// Checks every 5 minutes whether an hour of transcript has built up, splits
    /// it into topics when it has, then writes notes for topics that closed.
    /// Runs in the background, never live.
    private func startSegmenting() {
        guard segmenterTask == nil else { return }
        segmenterTask = Task.detached { [weak self, segmenter, noteWriter] in
            while !Task.isCancelled {
                for outcome in await segmenter.runUntilCaughtUp() {
                    print("Segmenter: \(outcome)")
                }
                for outcome in await noteWriter.writeDueNotes() {
                    print("Note writer: \(outcome)")
                }
                await self?.reloadNotes()
                try? await Task.sleep(for: .seconds(5 * 60))
            }
        }
    }

    /// Reads topics and notes from disk. The segmenter and note writer save
    /// them from their own background stores.
    func reloadNotes() async {
        let topicData = await TopicStore().data
        let noteData = await NoteStore().data
        topics = topicData.topics
        notes = Dictionary(noteData.notes.map { ($0.topicId, $0) }, uniquingKeysWith: { _, last in last })
        speakerFlags = noteData.speakerFlags
        topicAssignments = Dictionary(
            topicData.assignments.compactMap { key, value in UUID(uuidString: key).map { ($0, value) } },
            uniquingKeysWith: { first, _ in first })
    }

    // MARK: - Speakers

    /// Follows merges so old transcript lines show the speaker they now belong to.
    func speaker(for id: UUID?) -> SpeakerProfile? {
        var current = id.flatMap { speakers[$0] }
        while let next = current?.mergedInto {
            current = speakers[next]
        }
        return current
    }

    /// Speakers that can be picked or merged into, numbered ones first.
    var activeSpeakers: [SpeakerProfile] {
        speakers.values
            .filter { $0.mergedInto == nil }
            .sorted { ($0.number ?? .max, $0.firstSeen) < ($1.number ?? .max, $1.firstSeen) }
    }

    func rename(_ id: UUID, to name: String) {
        Task { await registry?.rename(id, to: name) }
    }

    func setMe(_ id: UUID, _ isMe: Bool) {
        Task { await registry?.setMe(id, isMe) }
    }

    func merge(_ sourceId: UUID, into destinationId: UUID) {
        Task { await registry?.merge(sourceId, into: destinationId) }
    }

    /// Matches every line with no speaker or a provisional one against the
    /// numbered and named speakers as they are now. Labeling people improves
    /// their voice signatures, so lines that matched nobody earlier often match
    /// now. Lines that already have a numbered speaker are left alone, which
    /// keeps manual assignments.
    func recheckUnknownLines() {
        guard let registry, !isRecheckingUnknown, backfillRemaining == 0 else { return }
        isRecheckingUnknown = true
        recheckSummary = nil
        Task {
            var checked = 0
            var matched = 0
            for day in await store.days() {
                var updates: [UUID: [SpeakerTurn]] = [:]
                for segment in await store.loadSegments(for: day) {
                    guard var turns = segment.turns,
                        turns.contains(where: { speaker(for: $0.speakerId)?.isProvisional ?? true })
                    else { continue }
                    guard let samples = try? AudioConverter().resampleAudioFile(await store.audioURL(for: segment))
                    else { continue }

                    for (index, turn) in turns.enumerated() {
                        let current = speaker(for: turn.speakerId)
                        guard current?.isProvisional ?? true else { continue }
                        checked += 1
                        guard let embedding = await registry.embedding(for: Self.clip(of: turn, in: samples)),
                            let match = await registry.knownSpeaker(matching: embedding)
                        else { continue }
                        await registry.reassign(
                            embedding: nil, seconds: turn.end - turn.start, from: current?.id, to: match)
                        turns[index] = SpeakerTurn(speakerId: match, start: turn.start, end: turn.end, text: turn.text)
                        matched += 1
                    }
                    if turns != segment.turns { updates[segment.id] = turns }
                }
                do {
                    try await store.updateTurns(updates, on: day)
                } catch {
                    print("Failed to save re-checked speakers: \(error)")
                }
                for index in segments.indices {
                    if let turns = updates[segments[index].id] { segments[index].turns = turns }
                }
            }
            recheckSummary = "Matched \(matched) of \(checked) unknown lines"
            isRecheckingUnknown = false
        }
    }

    private static func clip(of turn: SpeakerTurn, in samples: [Float]) -> [Float] {
        let rate = Double(VadManager.sampleRate)
        let lower = max(Int(turn.start * rate), 0)
        let upper = min(Int(turn.end * rate), samples.count)
        return lower < upper ? Array(samples[lower..<upper]) : []
    }

    /// Gives one transcript line to another speaker, or to a new speaker when
    /// `speakerId` is nil. The line's audio also teaches the registry that voice.
    func assign(segmentId: UUID, turnIndex: Int, to speakerId: UUID?) {
        Task {
            guard let registry,
                let segment = segments.first(where: { $0.id == segmentId })
            else { return }
            var turns = segment.turns ?? [
                SpeakerTurn(
                    speakerId: nil, start: 0, end: segment.end.timeIntervalSince(segment.start),
                    text: segment.text)
            ]
            guard turns.indices.contains(turnIndex) else { return }
            let turn = turns[turnIndex]
            let seconds = turn.end - turn.start
            let sourceId = speaker(for: turn.speakerId)?.id

            var embedding: [Float]?
            if let samples = try? AudioConverter().resampleAudioFile(await store.audioURL(for: segment)) {
                embedding = await registry.embedding(for: Self.clip(of: turn, in: samples))
            }

            let destinationId: UUID
            if let speakerId {
                destinationId = speakerId
                await registry.reassign(embedding: embedding, seconds: seconds, from: sourceId, to: speakerId)
            } else {
                destinationId = await registry.createSpeaker(
                    embedding: embedding, seconds: seconds, from: sourceId, at: segment.start)
            }

            turns[turnIndex] = SpeakerTurn(
                speakerId: destinationId, start: turn.start, end: turn.end, text: turn.text, isManual: true)
            do {
                try await store.updateTurns([segmentId: turns], on: segment.start)
            } catch {
                print("Failed to save speaker change: \(error)")
            }
            if let index = segments.firstIndex(where: { $0.id == segmentId }) {
                segments[index].turns = turns
            }
        }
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
