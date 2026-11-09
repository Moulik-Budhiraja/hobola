import AVFoundation
import AppKit
import CoreAudio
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
        /// Recording a call, such as "Zoom" or "Google Meet".
        case onCall(String)
        case paused
        case failed(String)
    }

    enum PauseReason: Hashable {
        case user
        case sleep
        case screenLocked
    }

    private(set) var status: Status = .loadingModels(progress: nil) { didSet { libraryCache = nil } }
    /// Every saved utterance, oldest first.
    private(set) var segments: [TranscriptSegment] = [] { didSet { libraryCache = nil; todayCache = nil } }
    private(set) var partialText: String?
    /// Pausing yourself lasts through quitting, restarts and updates.
    private(set) var pauseReasons: Set<PauseReason> =
        UserDefaults.standard.bool(forKey: AppModel.userPausedKey) ? [.user] : []
    private(set) var speakers: [UUID: SpeakerProfile] = [:] { didSet { libraryCache = nil; todayCache = nil } }
    /// Topics from the segmenter, oldest first.
    private(set) var topics: [Topic] = [] { didSet { libraryCache = nil } }
    /// Notes by topic ID.
    private(set) var notes: [Int: Note] = [:] { didSet { libraryCache = nil } }
    private(set) var speakerFlags: [SpeakerFlag] = [] { didSet { libraryCache = nil } }
    /// Utterance ID to its topic assignment.
    private(set) var topicAssignments: [UUID: TopicAssignment] = [:] { didSet { libraryCache = nil } }
    /// Speaker flags the owner dismissed, by `Library.reviewKey`.
    private(set) var dismissedReviews: Set<String> = Set(
        UserDefaults.standard.stringArray(forKey: "dismissedReviews") ?? []) { didSet { libraryCache = nil } }
    /// Ticks every minute so "live" and "now" stay current.
    private var minute = Date() { didSet { libraryCache = nil } }
    @ObservationIgnored private var libraryCache: Library?
    @ObservationIgnored private var todayCache: (day: Date, lines: [TranscriptLine])?
    /// Number of older utterances still waiting for speaker labels.
    private(set) var backfillRemaining = 0
    /// Conversations done and in total while Recheck runs; nil otherwise.
    private(set) var speakerRecheckProgress: (done: Int, total: Int)?
    /// Result of the last Recheck, e.g. "Relabelled 812 of 2,045 lines".
    private(set) var speakerRecheckSummary: String?

    private let store = TranscriptStore()
    private let capture = AudioCapture(chunkSize: Transcriber.chunkSize)
    private var transcriber: Transcriber?
    /// The two sides of a call: the microphone is always the owner, and the
    /// call's audio is everyone else.
    private var callMicTranscriber: Transcriber?
    private var callRemoteTranscriber: Transcriber?
    /// Notices calls starting and ending from which apps use the microphone.
    private let callMonitor = CallMonitor()
    private let callStore = CallStore()
    /// The call being recorded. In-person capture is off meanwhile.
    private var callSession: CallSession?
    /// The call going on now, recorded or not.
    private(set) var detectedCall: CallDetection.Call?
    /// Calls that have finished, whose conversation pass can run straight away.
    @ObservationIgnored private var finishedCallIds = Set(CallStore.load().filter { $0.endedAt != nil }.map(\.id))
    /// Record calls when one is detected. Off goes back to in-person
    /// listening during calls, as before calls were recorded.
    var recordCalls = UserDefaults.standard.object(forKey: AppModel.recordCallsKey) as? Bool ?? true {
        didSet {
            guard recordCalls != oldValue else { return }
            UserDefaults.standard.set(recordCalls, forKey: Self.recordCallsKey)
            Task { await reconcileCapture() }
        }
    }
    private(set) var systemAudioAccess = SystemAudioPermission.status()
    /// Accessibility lets Hobola see a browser's tabs, which is how it tells
    /// a Meet from dictation. Without it, browsers never count as calls.
    private(set) var canSeeBrowserTabs = BrowserTabs.isTrusted
    /// Transcribes iPhone recordings beside live capture, with the same models and speakers.
    private var recordingTranscriber: Transcriber?
    private var registry: SpeakerRegistry?
    /// Decides speakers again with the whole conversation. Nil if its model couldn't load.
    private var speakerPass: SpeakerPass?
    private var speakerPassTask: Task<Void, Never>?
    private var isSpeakerPassRunning = false
    /// End of the newest utterance the last pass over the open conversation saw.
    private var lastOpenPassThrough = Date.distantPast
    private var lastOpenPassAt = Date.distantPast
    private let segmenter = Segmenter()
    private let noteWriter = NoteWriter()
    private var segmenterTask: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?
    private let clips = ClipPlayer()
    /// The notes server: signing in, spaces and published notes.
    let sharing = Sharing()
    private var captureTask: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var isReconciling = false
    private var needsReconcile = false
    private var needsRestart = false
    /// Microphones connected now, kept current as they come and go.
    private(set) var inputDevices = InputDevice.all()
    /// What "System Default" records from, which skips Bluetooth headsets.
    private(set) var defaultInput = InputDevice.forDefault()
    /// The microphone capture is running on.
    @ObservationIgnored private var captureDeviceUID: String?
    /// The microphone chosen in Settings or the menu bar. Nil follows the
    /// system default. Only choosing changes it. When the chosen microphone
    /// fails, Hobola uses the default for a while and keeps the choice.
    var inputDeviceUID: String? = UserDefaults.standard.string(forKey: InputDevice.selectionKey) {
        didSet {
            guard inputDeviceUID != oldValue else { return }
            UserDefaults.standard.set(inputDeviceUID, forKey: InputDevice.selectionKey)
            useChosenDevice()
            Task { await restartCapture() }
        }
    }

    /// Choosing the microphone that's already chosen tries it again now if
    /// Hobola is on the default for the moment.
    func chooseInputDevice(_ uid: String?) {
        if uid == inputDeviceUID, usingDefaultForNow {
            useChosenDevice()
            Task { await restartCapture() }
        } else {
            inputDeviceUID = uid
        }
    }

    /// The chosen microphone failed, so capture uses the system default until
    /// `chosenRetryTask` tries it again.
    @ObservationIgnored private var usingDefaultForNow = false
    @ObservationIgnored private var chosenRetryTask: Task<Void, Never>?
    /// Times in a row the chosen microphone failed, for spacing out the retries.
    @ObservationIgnored private var chosenFailures = 0

    /// The microphone being started. Still set at launch means Hobola died
    /// starting it, so that launch uses the system default.
    private static let startingDeviceKey = "startingInputDeviceUID"

    init() {
        if UserDefaults.standard.string(forKey: Self.startingDeviceKey) != nil {
            UserDefaults.standard.removeObject(forKey: Self.startingDeviceKey)
            usingDefaultForNow = true
        }
        capture.onConfigurationChange = { [weak self] in
            Task { await self?.hardwareChanged() }
        }
        UserDefaults.standard.register(defaults: [Self.pauseWhenLockedKey: true, Self.showLiveTranscriptKey: true])
        observeSystemEvents()
        observeInputDevices()
        callMonitor.onEvent = { [weak self] event in self?.callChanged(event) }
        callMonitor.onProcessesChanged = { [weak self] in self?.retargetCall() }
        callMonitor.start()
        clockTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.minute = Date()
            }
        }
        sharing.model = self
        Task { await start() }
    }

    static let pauseWhenLockedKey = "pauseWhenLocked"
    static let userPausedKey = "userPaused"
    static let showLiveTranscriptKey = "showLiveTranscript"
    static let recordCallsKey = "recordCalls"

    /// Topics, notes and transcript arranged as notes. Rebuilt only after
    /// something it depends on changes.
    var library: Library {
        // Reading these makes views that use the library update when they change.
        _ = (status, segments, speakers, topics, notes, speakerFlags, topicAssignments, dismissedReviews, minute)
        if let libraryCache { return libraryCache }
        let isListening = status == .listening || status == .hearingSpeech || isOnCall
        let library = Library(
            segments: segments, topics: topics, notes: notes, assignments: topicAssignments,
            flags: speakerFlags, dismissed: dismissedReviews, isListening: isListening, now: Date(),
            speaker: { [self] in speaker(for: $0) })
        libraryCache = library
        return library
    }

    /// Today's lines for the menu bar transcript. Rebuilt only after lines or
    /// speakers change, not on every partial transcript.
    var todayLines: [TranscriptLine] {
        // Reading these makes views that use the lines update when they change.
        _ = (segments, speakers)
        let startOfDay = Calendar.current.startOfDay(for: Date())
        if let todayCache, todayCache.day == startOfDay { return todayCache.lines }
        let lines = segments.filter { $0.start >= startOfDay }.flatMap { segment -> [TranscriptLine] in
            guard let turns = segment.turns, !turns.isEmpty else {
                return [
                    TranscriptLine(
                        segmentId: segment.id, turnIndex: 0, time: segment.start, speaker: nil, text: segment.text)
                ]
            }
            return turns.enumerated().map { index, turn in
                TranscriptLine(
                    segmentId: segment.id, turnIndex: index,
                    time: segment.start.addingTimeInterval(turn.start),
                    speaker: speaker(for: turn.speakerId),
                    text: turn.text)
            }
        }
        todayCache = (startOfDay, lines)
        return lines
    }

    func dismiss(_ review: Library.Review) {
        dismissedReviews.insert(review.id)
        UserDefaults.standard.set(Array(dismissedReviews), forKey: "dismissedReviews")
    }

    /// Plays one line's audio.
    func play(_ segmentId: UUID, turnIndex: Int) {
        guard let segment = segments.first(where: { $0.id == segmentId }) else { return }
        let turn = segment.turns?.indices.contains(turnIndex) == true ? segment.turns?[turnIndex] : nil
        clips.play(store.audioURL(for: segment), from: turn?.start ?? 0, to: turn?.end)
    }

    /// Runs the segmenter and note writer now instead of waiting for the next check.
    func checkForNotesNow() {
        segmenterTask?.cancel()
        segmenterTask = nil
        startSegmenting()
    }

    var isUserPaused: Bool { pauseReasons.contains(.user) }

    var isOnCall: Bool {
        if case .onCall = status { true } else { false }
    }

    var menuBarSymbol: String {
        switch status {
        case .onCall: "phone.fill"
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
        UserDefaults.standard.set(isUserPaused, forKey: Self.userPausedKey)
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
        var all: [TranscriptSegment] = []
        for day in await store.days() {
            all += await store.loadSegments(for: day)
        }
        segments = all.sorted { $0.start < $1.start }
        await finishInterruptedCalls()
        await reloadNotes()
        sharing.start()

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
            callMicTranscriber = await Transcriber(vad: vad, asr: asr, speakers: registry, speakerMode: .owner)
            callRemoteTranscriber = await Transcriber(
                vad: vad, asr: asr, speakers: registry, emitsPartials: false, speakerMode: .othersThanOwner)
            recordingTranscriber = await Transcriber(vad: vad, asr: asr, speakers: registry, emitsPartials: false)
        } catch {
            status = .failed("Couldn't load models: \(error.localizedDescription)")
            return
        }

        Task { await requestSystemAudioAccess() }
        await reconcileCapture()
        await backfillSpeakers()
        await reloadNotes()
        startSegmenting()
        startSpeakerPasses()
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
                let url = store.audioURL(for: segment)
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

    // MARK: - iPhone recordings

    enum RecordingError: LocalizedError {
        case modelsLoading
        case unreadable

        var errorDescription: String? {
            switch self {
            case .modelsLoading: "The speech models are still loading"
            case .unreadable: "The recording couldn't be read"
            }
        }
    }

    /// Transcribes audio the iPhone recorded as if this Mac had heard it, so
    /// it's sorted into notes like everything else. Lines this Mac heard
    /// itself at the same time are kept and the iPhone's copies dropped.
    /// Transcribing the same recording again replaces what it added before.
    /// Returns how many utterances it added.
    @discardableResult
    func transcribeRecording(at url: URL, id: String, startedAt: Date, duration: TimeInterval) async throws -> Int {
        guard let recordingTranscriber else { throw RecordingError.modelsLoading }
        let samples: [Float]
        do {
            samples = try await Task.detached { try AudioConverter().resampleAudioFile(url) }.value
        } catch {
            throw RecordingError.unreadable
        }

        let days = [startedAt, startedAt.addingTimeInterval(max(duration, Double(samples.count) / AudioCapture.sampleRate))]
        let removed = try await store.removeSegments(fromRecording: id, on: days)
        if !removed.isEmpty { segments.removeAll { removed.contains($0.id) } }

        var added = 0
        func keep(_ events: [TranscriberEvent]) async throws {
            for case .utterance(let utterance) in events where !heardHere(utterance) {
                let segment = try await store.save(utterance, recordingId: id)
                let index = segments.firstIndex { $0.start > segment.start } ?? segments.endIndex
                segments.insert(segment, at: index)
                added += 1
            }
        }

        await recordingTranscriber.reset(streamStartDate: startedAt)
        let size = Transcriber.chunkSize
        var offset = 0
        while offset < samples.count {
            var chunk = Array(samples[offset..<min(offset + size, samples.count)])
            if chunk.count < size { chunk += [Float](repeating: 0, count: size - chunk.count) }
            try await keep(await recordingTranscriber.process(chunk))
            offset += size
        }
        try await keep(await recordingTranscriber.flush())
        if added > 0 {
            await relabelSpeakers(from: startedAt, to: startedAt.addingTimeInterval(Double(samples.count) / AudioCapture.sampleRate))
        }
        return added
    }

    /// Whether this Mac already has a line saying mostly the same words at the
    /// same time, which happens when the iPhone records beside it.
    private func heardHere(_ utterance: Utterance) -> Bool {
        let words = Self.words(utterance.text)
        guard !words.isEmpty else { return false }
        let nearby = segments.filter {
            $0.recordingId == nil && $0.start < utterance.end.addingTimeInterval(5)
                && $0.end > utterance.start.addingTimeInterval(-5)
        }
        guard !nearby.isEmpty else { return false }
        let heard = Set(nearby.flatMap { Self.words($0.text) })
        let shared = words.filter(heard.contains).count
        return Double(shared) / Double(words.count) >= 0.5
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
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

    /// The speaker marked as the owner.
    var owner: SpeakerProfile? { activeSpeakers.first(where: \.isMe) }

    func rename(_ id: UUID, to name: String) {
        Task { await registry?.rename(id, to: name) }
    }

    func setMe(_ id: UUID, _ isMe: Bool) {
        Task { await registry?.setMe(id, isMe) }
    }

    func merge(_ sourceId: UUID, into destinationId: UUID) {
        Task { await registry?.merge(sourceId, into: destinationId) }
    }

    /// Links a voice to a notes server account, or unlinks it with nil.
    func linkMember(_ id: UUID, to memberId: String?) {
        Task { await registry?.linkMember(id, to: memberId) }
    }

    // MARK: - Conversation speaker pass

    /// Where the conversation pass has finished: every utterance that ended by
    /// then was labelled with its whole conversation and taught the voices.
    private static let speakerPassKey = "speakerPassFinishedThrough"

    private var speakerPassFinishedThrough: Date {
        get { UserDefaults.standard.object(forKey: Self.speakerPassKey) as? Date ?? .distantPast }
        set { UserDefaults.standard.set(newValue, forKey: Self.speakerPassKey) }
    }

    /// Every minute, labels speakers again in conversations since the last
    /// finished pass. A conversation still going on is labelled every two
    /// minutes without teaching the voices; one that has been quiet for 15
    /// minutes is labelled a last time and teaches them. The segmenter reads
    /// lines an hour after they are said, so it sees the final labels.
    private func startSpeakerPasses() {
        guard speakerPassTask == nil, let registry, let recordingTranscriber else { return }
        speakerPassTask = Task { [weak self] in
            // Loaded after capture starts, so a first download doesn't hold up listening.
            do {
                let models = try await Nemotron3Models.loadFromHuggingFace(config: .offline)
                self?.speakerPass = SpeakerPass(models: models, registry: registry, transcriber: recordingTranscriber)
            } catch {
                // Live labels still work; they just aren't checked against the whole conversation.
                print("Couldn't load the conversation speaker model: \(error)")
                return
            }
            if UserDefaults.standard.object(forKey: Self.speakerPassKey) == nil, let self {
                // First run: start from the latest conversation. Older ones keep
                // their labels until Recheck.
                self.speakerPassFinishedThrough =
                    SpeakerPass.chunks(self.segments.filter { $0.track != .mic }).last?.first?.start
                    .addingTimeInterval(-1) ?? Date()
            }
            while !Task.isCancelled {
                await self?.runSpeakerPasses()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Whether Recheck can run: the conversation speaker model has loaded.
    var canRecheckSpeakers: Bool { speakerPass != nil }

    private func runSpeakerPasses() async {
        guard let speakerPass, speakerRecheckProgress == nil, !isSpeakerPassRunning else { return }
        isSpeakerPassRunning = true
        defer { isSpeakerPassRunning = false }

        let finished = speakerPassFinishedThrough
        let chunks = SpeakerPass.chunks(segments.filter { $0.end > finished && $0.track != .mic })
        let now = Date()
        for (index, chunk) in chunks.enumerated() {
            guard let last = chunk.last else { continue }
            // A call that has ended is over, however recent.
            let callEnded = last.callId.map(finishedCallIds.contains) ?? false
            let isOpen = index == chunks.count - 1 && now.timeIntervalSince(last.end) < SpeakerPass.conversationGap
                && !callEnded
            if isOpen {
                guard last.end > lastOpenPassThrough, now.timeIntervalSince(lastOpenPassAt) >= 120 else { continue }
                await applySpeakers(await speakerPass.label(chunk, audio: audioURLs(chunk), learn: false))
                lastOpenPassThrough = last.end
                lastOpenPassAt = now
            } else {
                await applySpeakers(await speakerPass.label(chunk, audio: audioURLs(chunk), learn: true))
                speakerPassFinishedThrough = last.end
            }
        }
    }

    /// Labels the conversations around a time range again, for an iPhone
    /// recording transcribed after its conversation was already labelled.
    private func relabelSpeakers(from start: Date, to end: Date) async {
        guard let speakerPass else { return }
        while isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
        isSpeakerPassRunning = true
        defer { isSpeakerPassRunning = false }
        let around = segments.filter {
            $0.track != .mic && $0.end > start.addingTimeInterval(-SpeakerPass.conversationGap)
                && $0.start < end.addingTimeInterval(SpeakerPass.conversationGap)
        }
        for chunk in SpeakerPass.chunks(around) {
            await applySpeakers(await speakerPass.label(chunk, audio: audioURLs(chunk), learn: false))
        }
    }

    /// Runs speaker detection again over every recording. Every conversation is
    /// diarized first, then the voices from all of them are grouped into
    /// people at once, so each person is recognised with everything they've
    /// said in view, and only then are lines labelled. Lines given a speaker
    /// by hand keep it.
    func recheckSpeakers() {
        guard let speakerPass, let registry, speakerRecheckProgress == nil, backfillRemaining == 0 else { return }
        let chunks = SpeakerPass.chunks(segments.filter { $0.track != .mic })
        speakerRecheckProgress = (0, chunks.count)
        speakerRecheckSummary = nil
        Task {
            while isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
            isSpeakerPassRunning = true
            defer { isSpeakerPassRunning = false }

            var heard: [(found: SpeakerPass.Heard, offset: Int)] = []
            var voices: [HeardVoice] = []
            for (index, chunk) in chunks.enumerated() {
                if let found = await speakerPass.listen(chunk, audio: audioURLs(chunk)) {
                    heard.append((found, voices.count))
                    voices += found.voices
                }
                speakerRecheckProgress = (index + 1, chunks.count)
            }
            let ids = await registry.rebuild(voices)
            var update = SpeakerPass.Update()
            for (found, offset) in heard {
                let speakers = Array(ids[offset..<offset + found.voices.count])
                update.turns.merge(SpeakerPass.turns(found, speakers: speakers)) { $1 }
                update.words.merge(found.recovered) { $1 }
            }
            let changed = await applySpeakers(update, prune: true)

            if let last = chunks.last?.last {
                let isOpen = Date().timeIntervalSince(last.end) < SpeakerPass.conversationGap
                speakerPassFinishedThrough = isOpen ? (chunks.last?.first?.start.addingTimeInterval(-1) ?? last.end) : last.end
            }
            speakerRecheckSummary = "Relabelled \(changed.formatted()) of \(segments.count.formatted()) lines"
            speakerRecheckProgress = nil
        }
    }

    private func audioURLs(_ chunk: [TranscriptSegment]) -> [UUID: URL] {
        Dictionary(chunk.map { ($0.id, store.audioURL(for: $0)) }, uniquingKeysWith: { first, _ in first })
    }

    /// Saves a pass's speaker turns and recovered word timings, then recounts
    /// how much each speaker says. Lines given a speaker by hand keep their
    /// turns. Returns how many lines changed.
    @discardableResult
    private func applySpeakers(_ update: SpeakerPass.Update, prune: Bool = false) async -> Int {
        let index = Dictionary(segments.indices.map { (segments[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        var turnsByDay: [Date: [UUID: [SpeakerTurn]]] = [:]
        var wordsByDay: [Date: [UUID: [TimedWord]]] = [:]
        var changed = 0
        for (id, turns) in update.turns {
            guard let position = index[id] else { continue }
            let segment = segments[position]
            guard !(segment.turns?.contains { $0.isManual == true } ?? false), turns != segment.turns else { continue }
            turnsByDay[Calendar.current.startOfDay(for: segment.start), default: [:]][id] = turns
            changed += 1
        }
        for (id, words) in update.words {
            guard let position = index[id] else { continue }
            wordsByDay[Calendar.current.startOfDay(for: segments[position].start), default: [:]][id] = words
        }
        for day in Set(turnsByDay.keys).union(wordsByDay.keys) {
            do {
                try await store.updateSpeakers(turnsByDay[day] ?? [:], words: wordsByDay[day] ?? [:], on: day)
            } catch {
                print("Failed to save speakers: \(error)")
                continue
            }
            // An iPhone recording can insert lines while this saves, so find them again.
            let current = Dictionary(segments.indices.map { (segments[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            for (id, turns) in turnsByDay[day] ?? [:] {
                if let position = current[id] { segments[position].turns = turns }
            }
            for (id, words) in wordsByDay[day] ?? [:] {
                if let position = current[id] { segments[position].words = words }
            }
        }

        var stats: [UUID: SpeechStats] = [:]
        for segment in segments {
            for turn in segment.turns ?? [] {
                guard let id = speaker(for: turn.speakerId)?.id ?? turn.speakerId else { continue }
                let time = segment.start.addingTimeInterval(turn.start)
                var stat = stats[id] ?? SpeechStats(seconds: 0, first: time, last: time)
                stat.seconds += turn.end - turn.start
                stat.first = min(stat.first, time)
                stat.last = max(stat.last, time)
                stats[id] = stat
            }
        }
        await registry?.recount(stats, prune: prune)
        return changed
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
            if let samples = try? AudioConverter().resampleAudioFile(store.audioURL(for: segment)) {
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

    /// Refreshes the microphone list when one connects or disconnects, or
    /// the system default changes.
    private func observeInputDevices() {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) {
                [weak self] _, _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let wasConnected = self.inputDevices.contains { $0.uid == self.inputDeviceUID }
                    self.inputDevices = InputDevice.all()
                    self.defaultInput = InputDevice.forDefault()
                    let isConnected = self.inputDevices.contains { $0.uid == self.inputDeviceUID }
                    // The chosen microphone came back, so switch to it from the default.
                    if self.inputDeviceUID != nil, !wasConnected, isConnected {
                        self.useChosenDevice()
                    }
                    // Capture stays on one microphone, so it moves when the
                    // one it should use changes, such as the system default.
                    // A microphone appearing can also be what a failed start
                    // was waiting for.
                    if let session = self.callSession {
                        if self.callInputDevice()?.uid != session.micDeviceUID {
                            Task { await self.restartCapture() }
                        }
                        return
                    }
                    let wanted = self.deviceToCapture()?.uid
                    let moved = self.captureTask != nil && wanted != self.captureDeviceUID
                    let unblocked = self.captureTask == nil && self.isFailed && wanted != nil
                    if moved || unblocked {
                        Task { await self.restartCapture() }
                    }
                }
            }
        }
    }

    @ObservationIgnored private var hardwareRestarts: [Date] = []
    /// Capture starts that failed in a row, for spacing out the retries.
    @ObservationIgnored private var startFailures = 0

    /// Restarts after the microphone hardware changed. Restarting over and
    /// over means the chosen microphone isn't working, so Hobola uses the
    /// system default for now.
    private func hardwareChanged() async {
        let now = Date()
        hardwareRestarts = hardwareRestarts.filter { now.timeIntervalSince($0) < 10 } + [now]
        if hardwareRestarts.count > 3, inputDeviceUID != nil, !usingDefaultForNow {
            hardwareRestarts = []
            useDefaultForNow()
        }
        await restartCapture()
    }

    /// AirPods connecting can make macOS switch inputs several times in a few
    /// seconds, which looks the same as a chosen microphone that doesn't work.
    /// So the choice stays saved, and Hobola tries it again after a minute,
    /// then waits twice as long after each failure, up to half an hour.
    private func useDefaultForNow() {
        usingDefaultForNow = true
        chosenFailures += 1
        let minutes = min(30, 1 << min(chosenFailures - 1, 5))
        chosenRetryTask?.cancel()
        chosenRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(minutes * 60))
            guard !Task.isCancelled, let self else { return }
            self.usingDefaultForNow = false
            await self.restartCapture()
        }
    }

    private func useChosenDevice() {
        chosenRetryTask?.cancel()
        chosenRetryTask = nil
        usingDefaultForNow = false
        chosenFailures = 0
    }

    /// The chosen microphone if it's connected and working, otherwise what
    /// "System Default" records from.
    private func deviceToCapture() -> InputDevice? {
        let chosen = usingDefaultForNow ? nil : inputDeviceUID
        return chosen.flatMap { uid in inputDevices.first { $0.uid == uid } } ?? InputDevice.forDefault()
    }

    /// The microphone for a call: the chosen one, otherwise the system's
    /// default input even if it's a Bluetooth headset. The call app already
    /// put the headset in call mode, and it's the microphone the call hears.
    private func callInputDevice() -> InputDevice? {
        let chosen = usingDefaultForNow ? nil : inputDeviceUID
        return chosen.flatMap { uid in inputDevices.first { $0.uid == uid } } ?? InputDevice.systemDefault()
            ?? InputDevice.forDefault()
    }

    private var isFailed: Bool {
        if case .failed = status { true } else { false }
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
            let onCall = shouldRun && recordCalls && detectedCall != nil
            let restart = needsRestart
            needsRestart = false

            // Switching between a call and in-person listening stops the old
            // audio at once and starts the new before the old transcription
            // finishes, so nothing said meanwhile is lost.
            if let callSession, !onCall {
                callSession.stopCapturing()
                if shouldRun, captureTask == nil { startCapture() }
                await stopCallCapture()
            }
            var startedCall = false
            if captureTask != nil && (!shouldRun || onCall || restart) {
                if onCall, callSession == nil {
                    capture.stop()
                    await startCallCapture()
                    startedCall = true
                }
                await stopCapture()
            }
            if onCall {
                if let callSession {
                    // A call that just started has already tried its microphone.
                    if !startedCall, restart || !callSession.isMicRunning { await startCallMic(callSession) }
                } else {
                    await startCallCapture()
                }
            } else if shouldRun {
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
            let device = deviceToCapture()
            if let device, device.uid == inputDeviceUID {
                UserDefaults.standard.set(device.uid, forKey: Self.startingDeviceKey)
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(10))
                    if let self, self.captureTask != nil {
                        UserDefaults.standard.removeObject(forKey: Self.startingDeviceKey)
                        self.chosenFailures = 0
                    }
                }
            }
            stream = try capture.start(device: device?.id)
            captureDeviceUID = device?.uid
        } catch {
            UserDefaults.standard.removeObject(forKey: Self.startingDeviceKey)
            status = .failed(error.localizedDescription)
            // A microphone that is still switching over can refuse to start
            // for a moment, so try again shortly. After a few tries in a row,
            // hardwareChanged goes back to the system default. The default
            // can stay busy for longer, such as while another app sets up a
            // call, and nothing else would start it again, so keep trying
            // less often instead of giving up.
            startFailures += 1
            let delay = startFailures <= 3 ? 1 : min(30, 5 * (startFailures - 3))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, case .failed = self.status else { return }
                await self.hardwareChanged()
            }
            return
        }
        startFailures = 0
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
        // Stopping isn't a crash, so the next launch keeps the chosen microphone.
        UserDefaults.standard.removeObject(forKey: Self.startingDeviceKey)
        capture.stop()
        await captureTask?.value
        captureTask = nil
        captureDeviceUID = nil
        partialText = nil
    }

    // MARK: - Calls

    private func callChanged(_ event: CallDetection.Event) {
        switch event {
        case .started(let call):
            print("Call started: \(call.apps.map(\.name).joined(separator: ", "))")
            detectedCall = call
            Task { await reconcileCapture() }
        case .changed(let call):
            print("Call changed: now \(call.activeApps.map(\.name).joined(separator: ", "))")
            detectedCall = call
            if let callSession {
                let title = callMonitor.label(for: call)
                callSession.updateTitle(title, appIDs: call.apps.compactMap(\.bundleIDs.first))
                status = .onCall(title)
                retargetCall()
            }
        case .ended(let call, let lastActive):
            print("Call ended: \(call.apps.map(\.name).joined(separator: ", ")), last active \(lastActive)")
            detectedCall = nil
            callLastActive = lastActive
            if let pausedCall {
                // It ended while recording was paused.
                self.pausedCall = nil
                var record = pausedCall.record
                record.endedAt = lastActive
                Task { await finishCall(record, lastMicActive: lastActive) }
            }
            Task { await reconcileCapture() }
        }
    }

    /// Keeps the tap on the call apps' processes as they come and go, such as
    /// a browser starting a new audio process.
    private func retargetCall() {
        guard let callSession, let call = callMonitor.call else { return }
        callSession.retarget(processes: callMonitor.tapTargets(for: call).map(\.objectID))
    }

    private func startCallCapture() async {
        guard let call = detectedCall, let callMicTranscriber, let callRemoteTranscriber else { return }
        let title = callMonitor.label(for: call)
        var record: CallRecord
        if let paused = pausedCall, paused.detectedAt == call.startedAt {
            // Resuming after a pause during the same call continues it.
            record = paused.record
            record.parts = (record.parts ?? 1) + 1
            record.title = title
        } else {
            record = CallRecord.new(
                title: title, appIDs: call.apps.compactMap(\.bundleIDs.first), output: OutputRoute.current())
        }
        pausedCall = nil
        let callId = record.id
        let session = CallSession(
            record: record, micTranscriber: callMicTranscriber, remoteTranscriber: callRemoteTranscriber,
            save: { [weak self] utterance, track in await self?.saveCallLine(utterance, callId: callId, track: track) },
            onMicEvent: { [weak self] event in self?.handleCallMic(event) })
        session.onMicConfigurationChange = { [weak self] in
            Task { await self?.hardwareChanged() }
        }
        callSession = session
        status = .onCall(title)
        do {
            try await callStore.save(record)
        } catch {
            print("Couldn't save the call: \(error)")
        }
        let targets = callMonitor.tapTargets(for: call)
        print("Recording \(title) call \(callId), tapping \(targets.map { "\($0.bundleID)[\($0.pid)]" }), output \(record.output)")
        session.startRemote(processes: targets.map(\.objectID))
        await startCallMic(session)
    }

    private func startCallMic(_ session: CallSession) async {
        let device = callInputDevice()
        do {
            try await session.startMic(device: device)
            startFailures = 0
            print("Call microphone: \(device?.name ?? "none")")
        } catch {
            // The call's audio keeps recording; try the microphone again shortly.
            print("Call microphone didn't start: \(error.localizedDescription)")
            startFailures += 1
            let delay = startFailures <= 3 ? 1 : min(30, 5 * (startFailures - 3))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self, self.callSession === session, !session.isMicRunning else { return }
                await self.hardwareChanged()
            }
        }
    }

    /// A call recording paused while the call goes on, such as when the
    /// screen locks. Resuming during the same call continues its record.
    @ObservationIgnored private var pausedCall: (record: CallRecord, detectedAt: Date)?

    /// When a call app last held the microphone, for the call that just ended.
    @ObservationIgnored private var callLastActive: Date?

    private func stopCallCapture() async {
        guard let session = callSession else { return }
        callSession = nil
        var record = await session.stop()
        partialText = nil
        if let call = detectedCall, !pauseReasons.isEmpty, recordCalls {
            record.endedAt = nil
            pausedCall = (record, call.startedAt)
            do {
                try await callStore.save(record)
            } catch {
                print("Couldn't save the call: \(error)")
            }
            print("Call \(record.id) paused")
            return
        }
        // Only the call that just ended was last active then.
        let lastActive = detectedCall == nil ? callLastActive : nil
        callLastActive = nil
        await finishCall(record, lastMicActive: lastActive)
    }

    /// Saves a call that has ended, settles its speakers, then writes its note.
    private func finishCall(_ ended: CallRecord, lastMicActive: Date? = nil) async {
        var record = ended
        if record.endedAt == nil { record.endedAt = Date() }
        let duration = (lastMicActive ?? record.endedAt!).timeIntervalSince(record.startedAt)
        if CallRecord.isBlip(duration: duration, lines: segments.filter { $0.callId == record.id }.count) {
            try? await callStore.remove(record)
            print("Call \(record.id) was only \(Int(duration)) s with nothing said; discarded")
            return
        }
        do {
            try await callStore.save(record)
        } catch {
            print("Couldn't save the call: \(error)")
        }
        finishedCallIds.insert(record.id)
        print(
            "Call \(record.id) finished: \(record.title), \(Int(record.endedAt?.timeIntervalSince(record.startedAt) ?? 0)) s, "
                + "remote audio \(record.heardRemoteAudio == true ? "heard" : "silent"), \(record.echoesDropped) echoes dropped")
        if record.heardRemoteAudio != true { systemAudioAccess = SystemAudioPermission.status() }
        // Settle the call's speakers now, then write its note.
        Task { [weak self] in
            guard let self else { return }
            while self.isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
            if self.speakerPass != nil {
                await self.runSpeakerPasses()
                record.speakersSettled = true
                try? await self.callStore.save(record)
            }
            self.checkForNotesNow()
        }
    }

    /// Finishes a call being recorded before the app quits, so its audio
    /// files are complete and its last lines saved.
    func finishCallBeforeQuitting() async {
        if let pausedCall {
            self.pausedCall = nil
            var record = pausedCall.record
            record.endedAt = Date()
            try? await callStore.save(record)
        }
        guard let session = callSession else { return }
        callSession = nil
        var record = await session.stop()
        record.endedAt = Date()
        try? await callStore.save(record)
    }

    var isRecordingCall: Bool { callSession != nil || pausedCall != nil }

    /// A call still open from an earlier run was cut off by quitting or a
    /// crash. It ends at its last line, so it still gets its note.
    private func finishInterruptedCalls() async {
        for var call in await callStore.calls where call.endedAt == nil {
            call.endedAt = segments.filter { $0.callId == call.id }.map(\.end).max() ?? call.startedAt
            do {
                try await callStore.save(call)
                finishedCallIds.insert(call.id)
                print("Call \(call.id) was cut off; ended it at its last line")
            } catch {
                print("Couldn't save the call: \(error)")
            }
        }
    }

    private func saveCallLine(_ utterance: Utterance, callId: String, track: CallTrack) async {
        do {
            let segment = try await store.save(utterance, call: (callId, track))
            // The two tracks finish lines out of order, so keep the list sorted.
            let index = segments.lastIndex { $0.start <= segment.start }.map { $0 + 1 } ?? 0
            segments.insert(segment, at: index)
        } catch {
            print("Failed to save call line: \(error)")
        }
    }

    private func handleCallMic(_ event: TranscriberEvent) {
        switch event {
        case .partial(let text): partialText = text
        case .speechEnded, .utterance: partialText = nil
        case .speechStarted: break
        }
    }

    /// Asks for system audio access at launch rather than when the first
    /// call starts, so the first call isn't missing the other side.
    private func requestSystemAudioAccess() async {
        guard recordCalls else { return }
        if !canSeeBrowserTabs { BrowserTabs.requestAccess() }
        guard systemAudioAccess == .unknown else { return }
        systemAudioAccess = await SystemAudioPermission.request()
    }

    func refreshSystemAudioAccess() {
        systemAudioAccess = SystemAudioPermission.status()
        canSeeBrowserTabs = BrowserTabs.isTrusted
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
                    if reason == .screenLocked && paused
                        && !UserDefaults.standard.bool(forKey: Self.pauseWhenLockedKey)
                    {
                        return
                    }
                    self?.setPaused(paused, reason: reason)
                }
            }
            observers.append((center, token))
        }
    }
}
