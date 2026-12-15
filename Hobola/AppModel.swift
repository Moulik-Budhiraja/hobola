import AVFoundation
import AppKit
import CoreAudio
import CoreML
import Darwin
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
        /// Running on a battery that's below the level chosen in Settings.
        case battery
        /// The call going on isn't recorded: the owner stopped it, or it's on
        /// an app that's never recorded. Nothing is heard until it ends.
        case callNotRecorded
    }

    private(set) var status: Status = .loadingModels(progress: nil) {
        didSet {
            // Speech starting and stopping changes the status many times a
            // minute. The library only cares whether Hobola is listening.
            let listening = status == .listening || status == .hearingSpeech || isOnCall
            if listening != isListening { isListening = listening }
        }
    }
    private(set) var isListening = false {
        didSet {
            libraryInputsChanged()
            updateBeacon()
        }
    }
    /// Every saved utterance, oldest first.
    private(set) var segments: [TranscriptSegment] = [] {
        didSet {
            segmentChanges += 1
            libraryInputsChanged()
            todayCache = nil
        }
    }
    /// Goes up with every change to `segments`, so work done from a copy of
    /// them can tell whether the copy is still current.
    @ObservationIgnored private var segmentChanges = 0
    private(set) var partialText: String?
    /// Pausing yourself lasts through quitting, restarts and updates.
    private(set) var pauseReasons: Set<PauseReason> = AppModel.savedPause().paused ? [.user] : []
    /// Stop listening when the battery is low, and how low that is, in percent.
    var pausesOnLowBattery = UserDefaults.standard.object(forKey: AppModel.lowBatteryPauseKey) as? Bool ?? true {
        didSet {
            guard pausesOnLowBattery != oldValue else { return }
            UserDefaults.standard.set(pausesOnLowBattery, forKey: Self.lowBatteryPauseKey)
            applyBatteryRule(afterSettingsChange: true)
        }
    }
    var lowBatteryThreshold =
        UserDefaults.standard.object(forKey: AppModel.lowBatteryThresholdKey) as? Int ?? BatteryRule.defaultThreshold
    {
        didSet {
            guard lowBatteryThreshold != oldValue else { return }
            UserDefaults.standard.set(lowBatteryThreshold, forKey: Self.lowBatteryThresholdKey)
            applyBatteryRule(afterSettingsChange: true)
        }
    }
    /// What the Mac is running on, kept current by `powerMonitor`.
    var power = PowerState.current()
    @ObservationIgnored let powerMonitor = PowerMonitor()
    /// When a pause for a while ends by itself. Nil when paused until resumed.
    var pauseUntil: Date? = AppModel.savedPause().until
    @ObservationIgnored var pauseEndTask: Task<Void, Never>?
    /// Every voice, as the speaker registry last saved them. The registry
    /// saves after every utterance, mostly to update voices and how much
    /// each person has said, which nothing built from the transcript shows.
    /// So the library and today's lines are only built again when something
    /// they show changes: a name, a number, a merge.
    private(set) var speakers: [UUID: SpeakerProfile] = [:] {
        didSet {
            let shown = Self.shownFields(speakers)
            guard shown != shownSpeakers else { return }
            shownSpeakers = shown
            libraryInputsChanged()
            todayCache = nil
        }
    }
    @ObservationIgnored private var shownSpeakers: [UUID: ShownSpeaker] = [:]
    /// Topics from the segmenter, oldest first.
    private(set) var topics: [Topic] = [] { didSet { libraryInputsChanged() } }
    /// Notes by topic ID.
    private(set) var notes: [Int: Note] = [:] { didSet { libraryInputsChanged() } }
    /// Utterance ID to its compact topic assignment (kind + topic ID).
    private(set) var topicAssignments: [UUID: CompactTopicAssignment] = [:] { didSet { libraryInputsChanged() } }
    /// Cuts the segmenter hasn't reached yet. Speech after one never shows
    /// as part of the note open before it.
    private(set) var pendingCuts: [Date] = [] { didSet { libraryInputsChanged() } }
    /// Ticks every minute so "live" and "now" stay current while the window is open.
    private var minute = Date() {
        didSet {
            guard keepsLibrary else { return }
            if library.live != nil || !Calendar.current.isDate(minute, inSameDayAs: oldValue) {
                libraryInputsChanged(bumpsSyncVersion: false)
            }
        }
    }
    /// The threads of the last library, so only changed ones are built again.
    /// Only the library build running at the time uses it, and there's only
    /// ever one, so it's never touched from two threads at once.
    @ObservationIgnored private var libraryThreads = Library.Cache()
    /// Goes up each time a new library is published, so search knows when to index again.
    @ObservationIgnored private(set) var libraryVersion = 0
    /// Goes up whenever the data a library is built from changes (not minute ticks),
    /// so background sync skips rebuilding the library on idle ticks.
    @ObservationIgnored private(set) var libraryInputVersion = 0
    /// Whether the main window is open and keeping `library` warm. When false,
    /// `library` is built only on demand (sync/agent calls) and released afterwards.
    @ObservationIgnored private var keepsLibrary = false
    @ObservationIgnored private var libraryReleaseTask: Task<Void, Never>?
    /// Builds the library off the main thread and publishes it to `library`.
    @ObservationIgnored private let libraryBuilds = LatestBuild(Library())
    @ObservationIgnored private var todayCache: (day: Date, lines: [TranscriptLine])?
    /// Number of older utterances still waiting for speaker labels.
    private(set) var backfillRemaining = 0
    /// Conversations done and in total while Recheck runs; nil otherwise.
    private(set) var speakerRecheckProgress: (done: Int, total: Int)?
    /// Result of the last Recheck, e.g. "Relabelled 812 of 2,045 lines".
    private(set) var speakerRecheckSummary: String?

    private let store = TranscriptStore()
    private let capture = AudioCapture(chunkSize: Transcriber.chunkSize)
    /// Out-of-process ML worker manager so the main process loads zero CoreML models.
    @ObservationIgnored private let mlWorker = MLWorkerClient()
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
    /// Listens to apps that may be about to be on a call, so the call's
    /// first seconds are kept.
    private var callLead: CallLead?
    /// What the microphone was in the middle of hearing when a call took it over.
    private var micLead: CallSession.MicLead?
    /// Set while in-person capture stops for a call, so its unfinished
    /// speech goes to the call instead of being cut in two.
    private var handsMicToCall = false
    /// Since when someone has been speaking in person, if they are now.
    private var inPersonSpeechSince: Date?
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
            skipCallIfNeverRecorded()
            Task { await reconcileCapture() }
        }
    }
    /// Apps whose calls are never recorded, by `CallApp.id`.
    var neverRecordApps = UserDefaults.standard.stringArray(forKey: AppModel.neverRecordAppsKey) ?? [] {
        didSet { if neverRecordApps != oldValue { neverRecordAppsChanged() } }
    }
    /// The call that's left unrecorded, if the one going on is.
    @ObservationIgnored var callSkip = CallSkip()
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
    /// A speaker or language pass is rewriting lines now. Both save only
    /// once a batch is done, so quitting meanwhile loses the batch.
    var isPassRunning: Bool { isSpeakerPassRunning }
    /// End of the newest utterance the last pass over the open conversation saw.
    private var lastOpenPassThrough = Date.distantPast
    private var lastOpenPassAt = Date.distantPast
    private let segmenter = Segmenter()
    private let noteWriter = NoteWriter()
    private var segmenterTask: Task<Void, Never>?
    private var clockTask: Task<Void, Never>?
    let clips = ClipPlayer()
    /// The ⌘K palette and its steps, and what the keyboard is on.
    let palette = Palette()
    let focus = RowFocus()
    /// The notes opened most recently, for the palette's Recent rows.
    @ObservationIgnored var opens = OpensLog()
    /// The notes server: signing in, spaces and published notes.
    let sharing = Sharing()
    /// What agents changed on this Mac.
    let agentActivity = AgentActivity()
    /// Tells the owner's iPhone and Apple Watch nearby that this Mac is listening.
    @ObservationIgnored private let beacon = MacBeacon()

    func updateBeacon() {
        beacon.update(listening: isListening, key: sharing.beaconKey)
    }
    private var captureTask: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var isReconciling = false
    private var needsReconcile = false
    private var needsRestart = false
    /// Microphones connected now, kept current as they come and go. Read
    /// off the main thread, so empty for a moment at launch.
    private(set) var inputDevices: [InputDevice] = []
    /// What "System Default" records from, which skips Bluetooth headsets.
    private(set) var defaultInput: InputDevice?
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
        setUpLibraryBuilds()
        palette.model = self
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
        schedulePauseEnd()
        watchPower()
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
        startContacts()
        Task { await start() }
    }

    private func startContacts() {
        #if DEBUG
            if let names = ProcessInfo.processInfo.environment["HOBOLA_FAKE_CONTACTS"] {
                ContactsBook.shared.loadFake(names.split(separator: ",").map(String.init))
                return
            }
            if DebugRun.isOffline { return }
        #endif
        // Contacts and their thumbnails (~3.6 MB) load lazily when the main
        // window or speaker editor opens, rather than at hidden menu bar launch.
    }

    /// Called by `MainWindowController` when the main window opens or tears down.
    func setWindowOpen(_ open: Bool) {
        keepsLibrary = open
        libraryReleaseTask?.cancel()
        libraryReleaseTask = nil
        if open {
            #if DEBUG
                if ProcessInfo.processInfo.environment["HOBOLA_FAKE_CONTACTS"] == nil && !DebugRun.isOffline {
                    ContactsBook.shared.start()
                }
            #else
                ContactsBook.shared.start()
            #endif
            sharing.ensureCopiesLoaded()
            if !hasLoadedNotes {
                Task { [weak self] in
                    await self?.ensureNotesLoaded()
                    self?.libraryBuilds.startIfNeeded()
                }
            } else {
                libraryBuilds.startIfNeeded()
            }
        } else {
            releaseLibraryNow()
            ContactsBook.shared.releasePhotos()
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func releaseLibraryNow() {
        guard !keepsLibrary else { return }
        if hasLoadedNotes {
            snapshotIdleTopicSummary()
            suppressSyncVersionBump = true
            defer { suppressSyncVersionBump = false }
            if !topics.isEmpty { topics = [] }
            if !notes.isEmpty { notes = [:] }
            if !topicAssignments.isEmpty { topicAssignments = [:] }
            if !pendingCuts.isEmpty { pendingCuts = [] }
            hasLoadedNotes = false
        }
        library = Library()
        hasBuiltLibrary = false
        // Swap in a fresh cache instead of mutating in place so any in-flight
        // detached library build can finish safely on its captured cache.
        libraryThreads = Library.Cache()
        libraryBuilds.release()
        todayCache = nil
        sharing.releaseCopies()
        malloc_zone_pressure_relief(nil, 0)
    }

    func scheduleLibraryReleaseIfIdle() {
        if !keepsLibrary { scheduleLibraryRelease() }
    }

    private func scheduleLibraryRelease() {
        guard !keepsLibrary else { return }
        libraryReleaseTask?.cancel()
        libraryReleaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.releaseLibraryNow()
        }
    }

    private struct IdleTopicSummary {
        let openTopicId: Int?
        let openTopicTitle: String?
        let openFirstLineAt: Date?
        let openLastLineAt: Date?
        let openIsCall: Bool
        let latestSegmentId: UUID?
        let latestTopicTitle: String?
        let todayNoiseIds: Set<UUID>
        let pendingCuts: [Date]
        let lastAssignedNonCallStart: Date?
    }

    @ObservationIgnored private var idleTopicSummary: IdleTopicSummary?
    private var idleSummaryVersion = 0
    @ObservationIgnored private var isRefreshingIdleSummary = false

    /// Refreshes the tiny (~200 B) menu bar summary on first popover open
    /// after a cold launch without retaining topics/notes/assignments in RAM.
    func refreshIdleSummaryIfNeeded() {
        guard !hasLoadedNotes, idleTopicSummary == nil, !isRefreshingIdleSummary else { return }
        let startOfDay = Calendar.current.startOfDay(for: Date())
        guard let last = segments.last, last.start >= startOfDay || Date().timeIntervalSince(last.end) < Library.liveWindow else {
            return
        }
        let todayIds = Set(segments.filter { $0.start >= startOfDay }.map(\.id))
        let latestSeg = segments.last
        let recentNonCall = segments.suffix(200).filter { $0.callId == nil }.map { ($0.id, $0.start) }
        isRefreshingIdleSummary = true
        Task { [weak self] in
            let summary: IdleTopicSummary = await Task.detached(priority: .userInitiated) {
                let compact = TopicStore.readCompact()
                let noteTitles = Dictionary(
                    NoteStore.read().notes.map { ($0.topicId, $0.title) }, uniquingKeysWith: { _, last in last })
                var todayNoise = Set<UUID>()
                for id in todayIds where compact.assignments[id]?.kind == .noise {
                    todayNoise.insert(id)
                }
                let open = compact.topics.last(where: { !$0.isClosed })
                let openTitle = open.map { noteTitles[$0.id] ?? $0.title }
                let latestTitle: String? = latestSeg.flatMap { seg in
                    guard let tid = compact.assignments[seg.id]?.topic,
                        let topic = compact.topics.first(where: { $0.id == tid })
                    else { return nil }
                    return noteTitles[topic.id] ?? topic.title
                }
                var lastAssignedNonCall: Date?
                for (id, start) in recentNonCall.reversed() where compact.assignments[id] != nil {
                    lastAssignedNonCall = start
                    break
                }
                return IdleTopicSummary(
                    openTopicId: open?.id,
                    openTopicTitle: openTitle,
                    openFirstLineAt: open?.firstLineAt,
                    openLastLineAt: open?.lastLineAt,
                    openIsCall: open?.callId != nil,
                    latestSegmentId: latestSeg?.id,
                    latestTopicTitle: latestTitle,
                    todayNoiseIds: todayNoise,
                    pendingCuts: compact.cuts,
                    lastAssignedNonCallStart: lastAssignedNonCall)
            }.value
            malloc_zone_pressure_relief(nil, 0)
            guard let self else { return }
            self.isRefreshingIdleSummary = false
            if !self.hasLoadedNotes {
                self.idleTopicSummary = summary
                self.idleSummaryVersion += 1
            }
        }
    }

    private func snapshotIdleTopicSummary() {
        let startOfDay = Calendar.current.startOfDay(for: Date())
        var todayNoise = Set<UUID>()
        for seg in segments where seg.start >= startOfDay {
            if topicAssignments[seg.id]?.kind == .noise { todayNoise.insert(seg.id) }
        }
        let open = topics.last(where: { !$0.isClosed })
        let openTitle = open.map { notes[$0.id]?.title ?? $0.title }
        let latest = segments.last
        let latestTitle: String? = latest.flatMap { seg in
            guard let tid = topicAssignments[seg.id]?.topic,
                let topic = topics.first(where: { $0.id == tid })
            else { return nil }
            return notes[topic.id]?.title ?? topic.title
        }
        var lastAssignedNonCall: Date?
        for seg in segments.reversed() where seg.callId == nil {
            if topicAssignments[seg.id] != nil {
                lastAssignedNonCall = seg.start
                break
            }
        }
        idleTopicSummary = IdleTopicSummary(
            openTopicId: open?.id,
            openTopicTitle: openTitle,
            openFirstLineAt: open?.firstLineAt,
            openLastLineAt: open?.lastLineAt,
            openIsCall: open?.callId != nil,
            latestSegmentId: latest?.id,
            latestTopicTitle: latestTitle,
            todayNoiseIds: todayNoise,
            pendingCuts: pendingCuts,
            lastAssignedNonCallStart: lastAssignedNonCall)
    }

    static let pauseWhenLockedKey = "pauseWhenLocked"
    static let auditionKey = "auditionWhileBrowsing"
    static let userPausedKey = "userPaused"
    static let showLiveTranscriptKey = "showLiveTranscript"
    static let recordCallsKey = "recordCalls"

    /// Topics, notes and transcript arranged as notes.
    ///
    /// Built off the main thread whenever something it's built from changes,
    /// and published here when done. Building it means going through every
    /// line ever heard, which with a few weeks of speech held up the app for
    /// up to a second and a half each time a line was heard, on top of every
    /// view that shows it drawing again. Now views only update when a new
    /// library arrives. It can be a moment behind; code that must see the
    /// lines as they are right now, such as sending notes after Forget, uses
    /// `currentLibrary()`.
    private(set) var library = Library()
    /// True once `library` has been populated for the currently open window.
    private(set) var hasBuiltLibrary = false
    /// Set once launch has read every line, topic and note from disk, so an
    /// empty library means there's nothing to show rather than nothing read yet.
    @ObservationIgnored private(set) var hasLoaded = false

    /// True while the window is open and the first library build after launch
    /// or idle teardown is still in flight, so empty views don't flash "No notes yet".
    var isLoadingLibrary: Bool {
        keepsLibrary && (!hasLoaded || !hasLoadedNotes || !hasBuiltLibrary)
    }

    @ObservationIgnored private var suppressSyncVersionBump = false
    @ObservationIgnored private var lastAppliedNotesStamps: (FileStamp?, FileStamp?) = (nil, nil)

    /// Builds the library off the main thread after each change to what
    /// it's built from. Only runs automatically while the main window is open.
    private func libraryInputsChanged(bumpsSyncVersion: Bool = true) {
        if bumpsSyncVersion && !suppressSyncVersionBump { libraryInputVersion += 1 }
        libraryBuilds.changed(buildNow: keepsLibrary)
    }

    private func setUpLibraryBuilds() {
        libraryBuilds.snapshot = { [weak self] in
            guard let self else { return { Library() } }
            let (segments, topics, notes, assignments, speakers, cuts) = (
                segments, topics, notes, topicAssignments, speakers, pendingCuts
            )
            let (isListening, cache) = (isListening, libraryThreads)
            return {
                let started = DispatchTime.now().uptimeNanoseconds
                defer { HangWatch.markIfSlow("library build (background)", since: started) }
                return Library(
                    segments: segments, topics: topics, notes: notes, compactAssignments: assignments, cuts: cuts,
                    isListening: isListening, now: Date(), cache: cache,
                    speaker: { Self.speaker(for: $0, in: speakers) })
            }
        }
        libraryBuilds.publish = { [weak self] built in
            guard let self else { return }
            if self.keepsLibrary {
                self.library = built
                self.hasBuiltLibrary = true
                self.libraryVersion += 1
            }
        }
    }

    /// The library built from everything as it was when this was called,
    /// waiting for a build if anything changed since the last one.
    func currentLibrary() async -> Library {
        await ensureNotesLoaded()
        let built = await libraryBuilds.current()
        if !keepsLibrary { scheduleLibraryRelease() }
        return built
    }

    /// How much speech was heard today, computed directly from today's segments
    /// so the menu bar panel never has to build the full historical library.
    var todaySeconds: TimeInterval {
        _ = (segments, topicAssignments, topics, idleSummaryVersion)
        let now = Date()
        let startOfDay = Calendar.current.startOfDay(for: now)
        let loaded = hasLoadedNotes
        let idleNoise = idleTopicSummary?.todayNoiseIds
        let today = segments.filter { seg in
            guard seg.start >= startOfDay else { return false }
            if loaded {
                if let assignment = topicAssignments[seg.id], assignment.kind == .noise { return false }
            } else if let idleNoise, idleNoise.contains(seg.id) {
                return false
            }
            return true
        }
        guard !today.isEmpty else { return 0 }
        var total: TimeInterval = 0
        var convStart = today[0].start
        var convEnd = today[0].end
        for seg in today.dropFirst() {
            if seg.start.timeIntervalSince(convEnd) > Library.conversationGap {
                total += max(convEnd.timeIntervalSince(convStart), 60)
                convStart = seg.start
                convEnd = seg.end
            } else {
                convEnd = max(convEnd, seg.end)
            }
        }
        total += max(convEnd.timeIntervalSince(convStart), 60)
        return total
    }

    struct LiveBanner {
        let title: String
        let startedAt: Date
        let isUnsorted: Bool
    }

    /// Current live conversation info for the menu bar panel without building
    /// the full historical library.
    var liveBanner: LiveBanner? {
        _ = (segments, topics, notes, topicAssignments, pendingCuts, isListening, idleSummaryVersion)
        guard isListening, let latest = segments.last, Date().timeIntervalSince(latest.end) < Library.liveWindow else {
            return nil
        }
        // Walk back through the current conversation (gap <= conversationGap).
        var convStart = latest.start
        var prevStart = latest.start
        for seg in segments.reversed().dropFirst() {
            if prevStart.timeIntervalSince(seg.end) > Library.conversationGap { break }
            convStart = seg.start
            prevStart = seg.start
        }
        if !hasLoadedNotes {
            if let summary = idleTopicSummary {
                if summary.latestSegmentId == latest.id, let title = summary.latestTopicTitle {
                    return LiveBanner(title: title, startedAt: convStart, isUnsorted: false)
                }
                if let title = summary.openTopicTitle,
                    let openFirst = summary.openFirstLineAt,
                    let openLast = summary.openLastLineAt
                {
                    let cut = summary.pendingCuts.filter { $0 > openFirst }.min() ?? .distantFuture
                    if latest.start > openLast && latest.start < cut
                        && latest.start.timeIntervalSince(openLast) < Library.attachGap
                    {
                        return LiveBanner(title: title, startedAt: convStart, isUnsorted: false)
                    }
                }
            }
            return LiveBanner(title: "Not sorted yet", startedAt: convStart, isUnsorted: true)
        }
        let open = topics.last(where: { !$0.isClosed })
        let assignment = topicAssignments[latest.id]
        if let topicId = assignment?.topic, let topic = topics.first(where: { $0.id == topicId }) {
            let title = notes[topic.id]?.title ?? topic.title
            return LiveBanner(title: title, startedAt: convStart, isUnsorted: false)
        }
        if assignment == nil, let open {
            let cut = pendingCuts.filter { $0 > open.firstLineAt }.min() ?? .distantFuture
            if latest.start > open.lastLineAt && latest.start < cut
                && latest.start.timeIntervalSince(open.lastLineAt) < Library.attachGap
            {
                let title = notes[open.id]?.title ?? open.title
                return LiveBanner(title: title, startedAt: convStart, isUnsorted: false)
            }
        }
        return LiveBanner(title: "Not sorted yet", startedAt: convStart, isUnsorted: true)
    }

    /// What the library and today's lines show of a voice.
    struct ShownSpeaker: Hashable {
        let number: Int?
        let name: String?
        let isMe: Bool
        let discarded: Bool
        let mergedInto: UUID?
        let memberId: String?
        let contactId: String?
        let isProvisional: Bool
    }

    private static func shownFields(_ speakers: [UUID: SpeakerProfile]) -> [UUID: ShownSpeaker] {
        speakers.mapValues {
            ShownSpeaker(
                number: $0.number, name: $0.name, isMe: $0.isMe, discarded: $0.discarded, mergedInto: $0.mergedInto,
                memberId: $0.memberId, contactId: $0.contactId, isProvisional: $0.isProvisional)
        }
    }

    /// Today's lines for the menu bar transcript. Rebuilt only after lines or
    /// speakers change, not on every partial transcript.
    var todayLines: [TranscriptLine] {
        // Reading these makes views that use the lines update when they change.
        _ = (segments, speakers)
        let startOfDay = Calendar.current.startOfDay(for: Date())
        if let todayCache, todayCache.day == startOfDay { return todayCache.lines }
        let buildStarted = DispatchTime.now().uptimeNanoseconds
        defer { HangWatch.markIfSlow("today lines", since: buildStarted) }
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

    /// Plays one line's audio. `limit` stops a long line after that many seconds.
    func play(_ segmentId: UUID, turnIndex: Int, limit: TimeInterval? = nil) {
        guard let segment = segments.first(where: { $0.id == segmentId }) else { return }
        let turn = segment.turns?.indices.contains(turnIndex) == true ? segment.turns?[turnIndex] : nil
        let start = turn?.start ?? 0
        let end = [turn?.end, limit.map { start + $0 }].compactMap { $0 }.min()
        clips.play(store.audioURL(for: segment), segmentId: segmentId, turnIndex: turnIndex, from: start, to: end)
    }

    /// Plays a line, or stops it when it is the one playing.
    func togglePlay(_ line: Library.Line?, limit: TimeInterval? = Library.sampleSeconds) {
        guard let line else { return }
        if clips.isPlaying(line.segmentId, line.turnIndex) {
            clips.stop()
        } else {
            play(line.segmentId, turnIndex: line.turnIndex, limit: limit)
        }
    }

    /// A line to hear someone by: their latest quote, or for a voice in
    /// nothing but background noise, its longest line.
    func sample(for id: UUID) -> Library.Line? {
        library.people[id]?.quote ?? library.samples[id]
    }

    /// Recent things someone said, newest first, for telling who a voice is.
    func recentLines(for id: UUID, limit: Int, excluding: Library.Line? = nil) -> [Library.Line] {
        var lines: [Library.Line] = []
        for segment in segments.reversed() {
            for (index, turn) in (segment.turns ?? []).enumerated().reversed() {
                guard turn.end - turn.start >= 2, (6...30).contains(turn.text.split(separator: " ").count),
                    let profile = speaker(for: turn.speakerId), profile.id == id,
                    !(excluding?.segmentId == segment.id && excluding?.turnIndex == index)
                else { continue }
                lines.append(
                    Library.Line(
                        segmentId: segment.id, turnIndex: index, start: segment.start.addingTimeInterval(turn.start),
                        end: segment.start.addingTimeInterval(turn.end), speaker: profile, text: turn.text, isAside: false))
                if lines.count == limit { return lines }
            }
        }
        return lines
    }

    /// The line whose audio is playing now.
    var playingClip: ClipPlayer.Clip? { clips.clip }

    func isPlaying(_ segmentId: UUID, turnIndex: Int) -> Bool {
        clips.isPlaying(segmentId, turnIndex)
    }

    func stopClip() {
        clips.stop()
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
        case .onCall: return "phone.fill"
        case .hearingSpeech: return "waveform.circle.fill"
        case .listening: return "waveform"
        case .loadingModels: return "arrow.down.circle"
        case .paused, .needsMicrophoneAccess, .failed: return "waveform.slash"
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

    // MARK: - Forget

    /// What Forget last removed, shown in the menu bar for a few seconds.
    private(set) var forgotten: (seconds: TimeInterval, at: Date)?
    /// The stretches of time Forget covered. Speech from them that turns up
    /// afterwards is dropped: the utterance being said, or one from an
    /// iPhone recording still being transcribed.
    ///
    /// Kept for a month across restarts, since an iPhone recording of the
    /// same stretch can arrive and be transcribed days later.
    @ObservationIgnored private var forgottenRanges: [ClosedRange<Date>] = AppModel.loadForgottenRanges() {
        didSet {
            UserDefaults.standard.set(
                forgottenRanges.map { [$0.lowerBound.timeIntervalSince1970, $0.upperBound.timeIntervalSince1970] },
                forKey: Self.forgottenRangesKey)
        }
    }
    private static let forgottenRangesKey = ServerProfile.current.key("forgottenRanges")

    private static func loadForgottenRanges() -> [ClosedRange<Date>] {
        let saved = UserDefaults.standard.array(forKey: forgottenRangesKey) as? [[Double]] ?? []
        let cutoff = Date().addingTimeInterval(-30 * 24 * 3600)
        return saved.compactMap { pair in
            guard pair.count == 2, pair[0] <= pair[1] else { return nil }
            let range = Date(timeIntervalSince1970: pair[0])...Date(timeIntervalSince1970: pair[1])
            return range.upperBound > cutoff ? range : nil
        }
    }
    /// Set while the utterance that was being said at Forget is still going,
    /// so its words don't come back on screen as it's heard.
    @ObservationIgnored private var hidesPartials = false

    private func wasForgotten(_ utterance: Utterance) -> Bool {
        forgottenRanges.contains { $0.overlaps(utterance.start...max(utterance.end, utterance.start)) }
    }

    /// Deletes everything heard in the last `seconds`, for when someone asks
    /// to go off the record: the audio, the transcript lines, where they were
    /// filed, what's being said right now, and the copies the agents were
    /// given to read. It can't be undone.
    /// How many times Forget has run, so work that waited on the library can
    /// tell whether lines were taken away meanwhile.
    @ObservationIgnored private(set) var forgetCount = 0

    func forget(last seconds: TimeInterval) {
        forgetCount += 1
        let now = Date()
        let cutoff = now.addingTimeInterval(-seconds)
        forgottenRanges.append(cutoff...now)
        hidesPartials = status == .hearingSpeech
        partialText = nil
        let removal = takeOut(segments.filter { $0.end > cutoff })
        forgotten = (seconds, now)
        // Sound held from before a call that hasn't started is forgotten too.
        callLead?.forget()
        micLead = nil
        Task {
            // Notes being written now read the lines before they went.
            await noteWriter.forgot()
            await forgetCallAudio(since: cutoff, at: now)
            sharing.inbox.removeLeftovers()
            await finishRemoving(removal)
            try? await Task.sleep(for: .seconds(4))
            if forgotten?.at == now { forgotten = nil }
        }
    }

    /// Lines taken out of the transcript, and what was made from them.
    private struct Removal {
        let ids: Set<UUID>
        let days: [Date]
        /// The topics they were filed in, and the ones of those with a note.
        var filed: Set<Int>
        var written: Set<Int>
        /// True when `takeOut` ran while notes/assignments were unloaded, so
        /// `finishRemoving` must resolve `filed`/`written` from disk regardless
        /// of whether notes loaded in between.
        let needsMetadataLookup: Bool
    }

    /// Takes lines off every page at once. `finishRemoving` deletes them.
    private func takeOut(_ gone: [TranscriptSegment]) -> Removal {
        takeOut(ids: Set(gone.map(\.id)), days: gone.map(\.start))
    }

    private func takeOut(ids: Set<UUID>, days: [Date]) -> Removal {
        // Notes already written from these lines are written again without them.
        let unloaded = !hasLoadedNotes
        let filed = Set(ids.compactMap { topicAssignments[$0]?.topic })
        let written = filed.filter { notes[$0] != nil }
        segments.removeAll { ids.contains($0.id) }
        return Removal(ids: ids, days: days, filed: filed, written: written, needsMetadataLookup: unloaded)
    }

    /// Deletes lines that were taken out: their audio, where they were filed,
    /// the notes and words made from them, the copies the agents were
    /// given to read, and the published copy of any note left with nothing.
    private func finishRemoving(_ removal: Removal) async {
        var removal = removal
        if removal.needsMetadataLookup {
            let (compact, storedNotes) = await Task.detached(priority: .userInitiated) {
                (TopicStore.readCompact(), NoteStore.read())
            }.value
            let filed = Set(removal.ids.compactMap { compact.assignments[$0]?.topic })
            let noteIds = Set(storedNotes.notes.map(\.topicId))
            removal.filed.formUnion(filed)
            removal.written.formUnion(filed.filter { noteIds.contains($0) })
        }
        // A passage being read now may have these lines in it.
        await lineReviewer.forgot()
        do {
            try await store.removeSegments(removal.ids, on: removal.days)
            try await segmenter.topics.forget(removal.ids)
            try await noteWriter.notes.remove(removal.written)
        } catch {
            print("Failed to forget: \(error)")
        }
        Vocabulary.forget(topics: removal.written)
        let (ids, anyFiled) = (removal.ids, !removal.filed.isEmpty)
        await Task.detached { Self.removeRuns(mentioning: ids, anyFiled: anyFiled) }.value
        await reloadNotes()
        // A note with no lines left isn't built here any more, so its
        // published copy has to be taken down by name. The library is built
        // off the main thread, so wait for one that has the removal in it.
        // Speech not sorted yet is filed under no topic, so "Not sorted yet"
        // is checked too: it may have had only these lines.
        let library = await currentLibrary()
        await sharing.unpublish(removal.filed.union([Library.unsortedId]).filter { library.thread($0) == nil })
    }

    /// Deletes the recordings of calls that ran into the forgotten stretch.
    /// A call keeps each side as one long recording as well as line by line,
    /// and a long recording can't have a piece cut out, so the whole of it
    /// goes. The lines from before the stretch keep their own audio. A call
    /// still going carries on in new files.
    private func forgetCallAudio(since cutoff: Date, at now: Date) async {
        if callSession != nil {
            await stopCallCapture()
            await reconcileCapture()
        }
        for call in await callStore.calls where (call.endedAt ?? now) > cutoff {
            Self.removeWholeTracks(of: call, madeBy: now)
        }
    }

    /// Deletes a call's recordings of each side whole, made by `date`. The
    /// lines keep their own audio.
    private nonisolated static func removeWholeTracks(of call: CallRecord, madeBy date: Date = .distantFuture) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: call.folderURL, includingPropertiesForKeys: [.creationDateKey])) ?? []
        for file in files where file.pathExtension == "m4a" {
            let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if created <= date { try? fm.removeItem(at: file) }
        }
    }

    /// Deletes the working folders of agent runs that were shown any of these
    /// utterances, since each holds a copy of the transcript it read. A run
    /// still going fails without its folder, and its lines are sorted again.
    ///
    /// A segmenter run names every utterance it holds, and also holds the
    /// titles and descriptions of recent topics. A note writer run names
    /// only its own topic's utterances, and also holds the transcripts of
    /// recent topics and every note written so far. So once any forgotten
    /// line had been filed in a topic, every run of both goes, and so does
    /// a folder suggester run, which holds the notes it's deciding on.
    private nonisolated static func removeRuns(mentioning ids: Set<UUID>, anyFiled: Bool) {
        guard !ids.isEmpty else { return }
        let fm = FileManager.default
        let names = ids.map(\.uuidString)
        if anyFiled {
            try? fm.removeItem(at: NoteWriter.runsURL)
            try? fm.removeItem(at: Segmenter.runsURL)
            try? fm.removeItem(at: FolderSuggester.runsURL)
        }
        for (root, file) in [
            (Segmenter.runsURL, TopicsCLI.stateFile), (NoteWriter.runsURL, NotesCLI.contextFile),
            (LineReviewer.runsURL, LineReviewer.linesFile),
        ] {
            for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
                guard let text = try? String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8),
                    names.contains(where: { text.localizedCaseInsensitiveContains($0) })
                else { continue }
                try? fm.removeItem(at: folder)
            }
        }
    }

    func togglePause() {
        if isUserPaused { resume() } else { pause(for: .untilResumed) }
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

    private func scheduleLaunchMemoryRelief() {
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func start() async {
        defer { scheduleLaunchMemoryRelief() }
        segments = await store.loadAllSegments()
        await finishInterruptedCalls()
        if keepsLibrary {
            await reloadNotes()
        } else {
            // Defer decoding topics.json and notes.json (~3.3 MB + malloc
            // fragmentation) until the main window opens or sync/agents need them.
            lastNotesStamps = (FileStamp.of(path: TopicStore.fileURL.path), FileStamp.of(path: NoteStore.fileURL.path))
        }
        hasLoaded = true
        AgentSocket.start(self)
        // Briefs on people are gone. Remove what an older version wrote.
        for name in ["briefs.json", "Runs/briefs"] {
            try? FileManager.default.removeItem(at: TranscriptStore.dataURL.appendingPathComponent(name))
        }
        speakers = Dictionary(SpeakerRegistry.savedProfiles().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        #if DEBUG
            if DebugRun.isOffline {
                applyDebugSwitches()
                // With a copy of the data, speakers can be named and merged
                // without the models that recognise them.
                if ProcessInfo.processInfo.environment["HOBOLA_DATA_DIR"] != nil {
                    let registry = SpeakerRegistry(backend: nil)
                    await registry.setOnChange { [weak self] profiles in
                        Task { @MainActor in
                            self?.speakers = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
                        }
                    }
                    self.registry = registry
                }
                // HOBOLA_FORGET=<seconds> forgets that much of the test data.
                if let seconds = ProcessInfo.processInfo.environment["HOBOLA_FORGET"].flatMap(Double.init) {
                    forget(last: seconds)
                }
                if ProcessInfo.processInfo.environment["HOBOLA_FEED"] == "1" { feedTestSpeech() }
                // Pointed at a test server, connected apps can reach the test data.
                if ProcessInfo.processInfo.environment["HOBOLA_SERVER"] != nil, DebugRun.usesTestData {
                    sharing.relay.model = self
                    sharing.relay.start(sharing)
                }
                malloc_zone_pressure_relief(nil, 0)
                return
            }
        #endif
        sharing.start()

        guard await AVCaptureDevice.requestAccess(for: .audio) else {
            status = .needsMicrophoneAccess
            return
        }

        do {
            // Download models in the worker only on first install; when already
            // cached on disk this returns immediately without spawning anything.
            try await mlWorker.prepareModels { [weak self] progress in
                Task { @MainActor in
                    self?.status = .loadingModels(progress: progress)
                }
            }
            let registry = SpeakerRegistry(backend: mlWorker)
            await registry.setOnChange { [weak self] profiles in
                Task { @MainActor in
                    self?.speakers = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0) })
                }
            }
            self.registry = registry
            transcriber = Transcriber(
                streamId: "inPerson", backend: mlWorker, speakers: registry, usesAcousticGate: true)
            callMicTranscriber = Transcriber(
                streamId: "callMic", backend: mlWorker, speakers: registry, speakerMode: .owner)
            callRemoteTranscriber = Transcriber(
                streamId: "callRemote", backend: mlWorker, speakers: registry, emitsPartials: false,
                speakerMode: .othersThanOwner)
            recordingTranscriber = Transcriber(
                streamId: "recording", backend: mlWorker, speakers: registry, emitsPartials: false)
        } catch {
            status = .failed("Couldn't load models: \(error.localizedDescription)")
            return
        }

        Task { await requestSystemAudioAccess() }
        await reconcileCapture()
        await backfillSpeakers()
        await reloadNotes()
        malloc_zone_pressure_relief(nil, 0)
        startSegmenting()
        startSpeakerPasses()
        startLanguagePasses()
        startLineReviews()
    }

    func shutdownWorkers() {
        let worker = mlWorker
        Task.detached { await worker.shutdownAll() }
    }

    /// Labels speakers in utterances saved before speaker detection existed,
    /// oldest first so speaker numbers follow the order people were first heard.
    private func backfillSpeakers() async {
        guard let transcriber else { return }
        let pending = await store.loadDaysWithMissingTurns()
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
    ///
    /// The files are read and decoded off the main thread: topics.json grows
    /// by a few thousand lines a day and decoding it took a noticeable pause
    /// each time. Reloads run one at a time in the order asked for, so an
    /// older read can never land after a newer one, and a caller that awaits
    /// this sees the files as they were when it asked or later. What hasn't
    /// changed is left alone, so the library isn't rebuilt for nothing.
    func ensureNotesLoaded() async {
        guard !hasLoadedNotes else { return }
        await reloadNotes(force: true)
    }

    func reloadNotes(force: Bool = false) async {
        HangWatch.mark("reload notes")
        await reloads.run { [weak self] in
            guard let self else { return }
            let stamps = (FileStamp.of(path: TopicStore.fileURL.path), FileStamp.of(path: NoteStore.fileURL.path))
            if !force, stamps.0 == self.lastNotesStamps.0, stamps.1 == self.lastNotesStamps.1,
                self.hasLoadedNotes || !self.keepsLibrary
            {
                return
            }
            let (topicData, noteData) = await Task.detached(priority: .userInitiated) {
                (TopicStore.readCompact(), NoteStore.read())
            }.value
            let unchangedFromApplied = self.lastAppliedNotesStamps.0 != nil
                && stamps.0 == self.lastAppliedNotesStamps.0 && stamps.1 == self.lastAppliedNotesStamps.1
            self.lastNotesStamps = stamps
            self.lastAppliedNotesStamps = stamps
            self.hasLoadedNotes = true
            self.suppressSyncVersionBump = unchangedFromApplied
            self.apply(topicData, noteData)
            self.suppressSyncVersionBump = false
            if !self.keepsLibrary { self.scheduleLibraryRelease() }
        }
    }

    @ObservationIgnored private let reloads = InOrder()
    @ObservationIgnored private var hasLoadedNotes = false
    @ObservationIgnored private var lastNotesStamps: (FileStamp?, FileStamp?) = (nil, nil)

    private func apply(_ topicData: TopicStore.CompactStored, _ noteData: NoteStore.Stored) {
        if topics != topicData.topics { topics = topicData.topics }
        let newNotes = Dictionary(noteData.notes.map { ($0.topicId, $0) }, uniquingKeysWith: { _, last in last })
        if notes != newNotes { notes = newNotes }
        if topicAssignments != topicData.assignments { topicAssignments = topicData.assignments }
        if pendingCuts != topicData.cuts { pendingCuts = topicData.cuts }
        snapshotIdleTopicSummary()
    }

    // MARK: - Calls

    /// Every note of the call a note is from, oldest first: notes with lines
    /// from the same call, and calls that ran straight on from it with the
    /// same people, such as one that dropped and was picked up again. Empty
    /// when the note isn't from a call.
    func callNotes(of thread: Library.Thread, in library: Library? = nil) -> [Library.Thread] {
        var callOf: [UUID: String] = [:]
        for segment in segments { if let call = segment.callId { callOf[segment.id] = call } }
        return Library.callNotes(of: thread, in: (library ?? self.library).threads, callOf: callOf)
    }

    /// What a call was on, such as "Zoom", for a call's note.
    func callApp(_ callId: String) async -> String? {
        await callStore.calls.first { $0.id == callId }?.title
    }

    // MARK: - Cuts

    /// Cuts the conversation at `time`, which is now unless a line was picked:
    /// everything said in person before it is sorted into notes straight
    /// away instead of an hour later, the note open then ends at the cut,
    /// and the notes are written at once. Lines of the open note after the
    /// cut go back to be sorted again. False when there's nothing to cut.
    @discardableResult
    func cut(at time: Date = Date()) async -> Bool {
        await ensureNotesLoaded()
        guard canCut(at: time) else { return false }
        let times = Dictionary(
            segments.lazy.filter { $0.callId == nil }.map { ($0.id, $0.start) }, uniquingKeysWith: { first, _ in first })
        do {
            guard try await segmenter.topics.addCut(time, segmentTimes: times) else { return false }
        } catch {
            print("Failed to save the cut: \(error)")
            return false
        }
        await segmenter.retryNow()
        await reloadNotes()
        #if DEBUG
            // Test runs don't start the agents.
            if DebugRun.isOffline { return true }
        #endif
        // Speech going on at the cut belongs before it. Its line is saved
        // once the speaker stops, or within 20 seconds if they don't.
        let deadline = Date().addingTimeInterval(30)
        while let since = inPersonSpeechSince, since < time, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(500))
        }
        try? await Task.sleep(for: .seconds(1))
        checkForNotesNow()
        return true
    }

    /// Cuts after the line's utterance: at the next line said in person, or
    /// just after it when it's the last.
    @discardableResult
    func cut(after segmentId: UUID) async -> Bool {
        guard let time = cutTime(after: segmentId) else { return false }
        return await cut(at: time)
    }

    /// Whether "Cut Here" does anything now.
    var canCutNow: Bool { canCut(at: Date()) }

    /// Whether a line may be cut after, cheaply, for menus built with every
    /// line: it isn't sorted yet or is in the open note. `cut(after:)` checks
    /// the rest.
    func mayCut(after segmentId: UUID) -> Bool {
        guard let assignment = topicAssignments[segmentId] else { return true }
        guard let open = topics.last(where: { !$0.isClosed }), open.callId == nil else { return false }
        return assignment.topic == open.id
    }

    func cutTime(after segmentId: UUID) -> Date? {
        guard let index = segments.firstIndex(where: { $0.id == segmentId }), segments[index].callId == nil else {
            return nil
        }
        let next = segments[(index + 1)...].first { $0.callId == nil }
        return next?.start ?? segments[index].end.addingTimeInterval(0.5)
    }

    /// Whether a cut at `time` would do anything, and is somewhere it can
    /// go: past every note that's already closed, and after the open note's
    /// first line. Calls are notes of their own and are never cut.
    func canCut(at time: Date) -> Bool {
        if !hasLoadedNotes {
            if let summary = idleTopicSummary {
                if !summary.openIsCall, let openFirst = summary.openFirstLineAt, openFirst < time {
                    return true
                }
                if let lastAssigned = summary.lastAssignedNonCallStart {
                    return segments.reversed().contains { $0.callId == nil && $0.start > lastAssigned && $0.start < time }
                }
            }
            let startOfDay = Calendar.current.startOfDay(for: time)
            return segments.reversed().contains { $0.callId == nil && $0.start >= startOfDay && $0.start < time }
        }
        let open = topics.last { !$0.isClosed }.flatMap { $0.callId == nil ? $0 : nil }
        var hasUnsorted = false
        for segment in segments.reversed() where segment.callId == nil {
            guard let assignment = topicAssignments[segment.id] else {
                if segment.start < time { hasUnsorted = true }
                continue
            }
            guard segment.start >= time else { break }
            // After the cut, only the open note's lines and noise can be.
            if assignment.kind != .noise && assignment.topic != open?.id { return false }
            if let open, open.firstLineAt >= time { return false }
        }
        return hasUnsorted || open.map { $0.firstLineAt < time } == true
    }

    // MARK: - Changes by hand

    /// Gives a note the owner's title. It's kept on the topic, so the
    /// segmenter and note writer leave it alone when they write again.
    func renameNote(_ id: Int, to title: String) {
        Task { await renameNoteNow(id, to: title) }
    }

    /// `renameNote`, finished when the new title is saved. False when there
    /// was nothing to rename or saving failed.
    @discardableResult
    func renameNoteNow(_ id: Int, to title: String) async -> Bool {
        let title = title.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        let current = await currentLibrary()
        guard !title.isEmpty, id != Library.unsortedId, current.thread(id)?.title != title else { return false }
        var saved = true
        do {
            try await segmenter.topics.rename(id, to: title)
            try await noteWriter.notes.rename(id, to: title)
        } catch {
            print("Failed to rename the note: \(error)")
            saved = false
        }
        await reloadNotes()
        syncSoon()
        return saved
    }

    /// Deletes a note with everything it was written from: its lines and
    /// their audio, a call's recordings, and the published copy. The topic
    /// goes too, so nothing writes the note again. It can't be undone.
    func deleteNote(_ id: Int) {
        Task { await deleteNoteNow(id) }
    }

    /// `deleteNote`, finished when everything is gone. False when there's no such note.
    @discardableResult
    func deleteNoteNow(_ id: Int) async -> Bool {
        let current = await currentLibrary()
        guard id != Library.unsortedId, let thread = current.thread(id) else { return false }
        // Its lines as its page shows them, which for the open topic
        // includes speech that hasn't been sorted yet.
        var ids = Set(thread.lines.map(\.segmentId))
        for (segment, assignment) in topicAssignments where assignment.topic == id { ids.insert(segment) }
        let gone = segments.filter { ids.contains($0.id) }
        let callIds = Set(gone.compactMap(\.callId))
        var removal = takeOut(gone)
        removal.filed.insert(id)
        if notes[id] != nil { removal.written.insert(id) }
        // A note being written now read these lines.
        await noteWriter.forgot()
        // A call that has ended and has no lines left loses its recordings.
        // One with lines left in another note loses the two recordings of
        // the whole call, which hold this note's part too, and keeps the
        // other note's line clips.
        for call in await callStore.calls where callIds.contains(call.id) && call.endedAt != nil {
            if segments.contains(where: { $0.callId == call.id }) {
                Self.removeWholeTracks(of: call)
            } else {
                try? await callStore.remove(call)
            }
        }
        do {
            try await segmenter.topics.remove(id)
        } catch {
            print("Failed to delete the note's topic: \(error)")
        }
        await finishRemoving(removal)
        return true
    }

    /// Moves a conversation's lines to another note, or to a new one when
    /// `destination` is nil, and has both notes written again. A note left
    /// with no lines goes, with its published copy. Returns the note the
    /// lines are in now, or nil when nothing moved.
    @discardableResult
    func move(_ segmentIds: Set<UUID>, to destination: Int?) async -> Int? {
        let times = Dictionary(segments.map { ($0.id, $0.start) }, uniquingKeysWith: { first, _ in first })
        let moved: TopicStore.Stored.Move
        do {
            guard let result = try await segmenter.topics.move(segmentIds, to: destination, segmentTimes: times) else {
                return nil
            }
            moved = result
            // A note being written now read the lines where they were.
            await noteWriter.forgot()
            try await noteWriter.notes.remove(moved.sources.union([moved.destination]))
        } catch {
            print("Failed to move the conversation: \(error)")
            await reloadNotes()
            return nil
        }
        Vocabulary.forget(topics: moved.emptied)
        await reloadNotes()
        // Built off the main thread: wait for a library that has the move in it.
        let library = await currentLibrary()
        await sharing.unpublish(moved.emptied.filter { library.thread($0) == nil })
        #if DEBUG
            // Test runs don't start the agents.
            if DebugRun.isOffline { return moved.destination }
        #endif
        checkForNotesNow()
        return moved.destination
    }

    /// Corrects a line the transcriber misheard. It shows and is saved at
    /// once, and saved again after any speaker or language pass that was
    /// rewriting lines meanwhile, which worked from the old words.
    func correctLine(_ segmentId: UUID, turnIndex: Int, to text: String) {
        guard let position = segments.firstIndex(where: { $0.id == segmentId }),
            let heard = segments[position].lineText(turnIndex),
            let corrected = segments[position].correcting(turn: turnIndex, to: text),
            let wanted = corrected.lineText(turnIndex)
        else { return }
        segments[position] = corrected
        let line = "\(segmentId.uuidString)/\(turnIndex)"
        let turn = (lineCorrections[line] ?? 0) + 1
        lineCorrections[line] = turn
        Task {
            do {
                try await store.replace([corrected], on: corrected.start)
            } catch {
                print("Failed to save the corrected line: \(error)")
            }
            // The passes rewrite the same lines, so the rest takes its turn.
            while isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
            // The line was corrected again while this waited. That one
            // finishes the job, and this one's copy is the older words.
            guard lineCorrections[line] == turn else { return }
            isSpeakerPassRunning = true
            defer { isSpeakerPassRunning = false }
            // Deleted while it waited, or nothing touched it.
            guard let now = segments.first(where: { $0.id == segmentId }), now != corrected else { return }
            var final = corrected
            if now.lineText(turnIndex) == wanted {
                // Still corrected, perhaps with a speaker given by hand since.
                final = now
            } else if let turns = now.turns,
                let index = turns.indices.contains(turnIndex) && turns[turnIndex].text == heard
                    ? turnIndex : turns.firstIndex(where: { $0.text == heard }),
                let redone = now.correcting(turn: index, to: text)
            {
                // A pass that finished meanwhile built the line from the old
                // words. Its speakers are kept and the correction made again.
                final = redone
            }
            do {
                try await store.replace([final], on: final.start)
            } catch {
                print("Failed to save the corrected line: \(error)")
            }
            if let position = segments.firstIndex(where: { $0.id == segmentId }) { segments[position] = final }
        }
    }

    /// How many times each line has been corrected since launch, by
    /// utterance and turn, so only the newest correction is saved last.
    @ObservationIgnored private var lineCorrections: [String: Int] = [:]

    /// Sends what changed to the notes server now, not at the next check.
    private func syncSoon() {
        #if DEBUG
            if DebugRun.isOffline { return }
        #endif
        Task { await sharing.sync() }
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

    /// Transcribes audio the iPhone or Apple Watch recorded as if this Mac had
    /// heard it, so it's sorted into notes like everything else. A line this
    /// Mac, or the other device, already has is kept and the new copy dropped.
    /// Transcribing the same recording again replaces what it added before.
    /// Returns how many utterances it added.
    ///
    /// `progress` hears how far through the audio it is, from 0 to 1.
    @discardableResult
    func transcribeRecording(
        at url: URL, id: String, startedAt: Date, duration: TimeInterval, progress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> Int {
        guard let recordingTranscriber else { throw RecordingError.modelsLoading }
        // One at a time: an import and an iPhone recording share the transcriber.
        while isTranscribingRecording { try? await Task.sleep(for: .milliseconds(500)) }
        isTranscribingRecording = true
        defer { isTranscribingRecording = false }
        // Read a piece at a time: an hour of audio decoded at once is hundreds of megabytes.
        let reader: RecordingReader
        let size = Transcriber.chunkSize
        // The first piece is read before anything is replaced, so a file that
        // can't be read leaves the lines an earlier go added.
        var first: [Float]
        do {
            reader = try RecordingReader(url: url)
            first = try await Task.detached { [reader] in try reader.read(size) }.value
        } catch {
            throw RecordingError.unreadable
        }
        let expected = reader.expectedCount

        let days = [startedAt, startedAt.addingTimeInterval(max(duration, Double(expected) / AudioCapture.sampleRate))]
        // Lines from an earlier go that was cut off, which may have been sorted
        // into notes and published since. They go the way Forget takes lines.
        let removed = try await store.removeSegments(fromRecording: id, on: days)
        if !removed.isEmpty {
            await noteWriter.forgot()
            await finishRemoving(takeOut(ids: removed, days: days))
        }

        var added = 0
        var addedSegments: [TranscriptSegment] = []
        func keep(_ events: [TranscriberEvent]) async throws {
            for case .utterance(let utterance) in events
            where !alreadyHeard(utterance, recordingId: id) && !wasForgotten(utterance) {
                let segment = try await store.save(utterance, recordingId: id)
                // Forget can run while the line is being saved.
                if wasForgotten(utterance) {
                    try? await store.removeSegments([segment.id], on: [segment.start])
                    continue
                }
                let index = segments.firstIndex { $0.start > segment.start } ?? segments.endIndex
                segments.insert(segment, at: index)
                addedSegments.append(segment)
                added += 1
            }
        }

        await recordingTranscriber.reset(streamStartDate: startedAt)
        var offset = 0
        var next: [Float]? = first
        first = []
        while var chunk = next, !chunk.isEmpty {
            offset += chunk.count
            if chunk.count < size { chunk += [Float](repeating: 0, count: size - chunk.count) }
            try await keep(await recordingTranscriber.process(chunk))
            progress?(min(Double(offset) / Double(max(expected, 1)), 1))
            // A file that breaks off partway keeps what came before.
            next = try? await Task.detached { [reader] in try reader.read(size) }.value
        }
        try await keep(await recordingTranscriber.flush())
        if added > 0 {
            if let earliest = addedSegments.map(\.end).min(), earliest < languageJudgedThrough {
                let late = addedSegments
                let found = await Task.detached(priority: .utility) { LanguagePass.suspectIds(late) }.value
                suspectLineIds.formUnion(found)
            }
            await relabelSpeakers(from: startedAt, to: startedAt.addingTimeInterval(Double(offset) / AudioCapture.sampleRate))
        }
        return added
    }

    @ObservationIgnored private var isTranscribingRecording = false

    /// Recordings brought in by hand, from Settings or dropped on the window.
    let imports = RecordingImports()

    /// Whether there's already a line saying mostly the same words at the same
    /// time, heard by this Mac or in another recording, which happens when the
    /// iPhone or watch records beside this Mac or each other.
    private func alreadyHeard(_ utterance: Utterance, recordingId: String) -> Bool {
        let words = Self.words(utterance.text)
        guard !words.isEmpty else { return false }
        let nearby = segments.filter {
            $0.recordingId != recordingId && $0.start < utterance.end.addingTimeInterval(5)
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

    /// Follows merges so old transcript lines show the speaker they now
    /// belong to. A discarded voice is nobody.
    func speaker(for id: UUID?) -> SpeakerProfile? {
        Self.speaker(for: id, in: speakers)
    }

    nonisolated static func speaker(for id: UUID?, in speakers: [UUID: SpeakerProfile]) -> SpeakerProfile? {
        var current = id.flatMap { speakers[$0] }
        while let next = current?.mergedInto {
            current = speakers[next]
        }
        return current?.discarded == true ? nil : current
    }

    /// Speakers that can be picked or merged into, numbered ones first.
    var activeSpeakers: [SpeakerProfile] {
        speakers.values
            .filter { $0.mergedInto == nil && !$0.discarded }
            .sorted { ($0.number ?? .max, $0.firstSeen) < ($1.number ?? .max, $1.firstSeen) }
    }

    /// Voices the owner discarded, most recently heard first.
    var discardedSpeakers: [SpeakerProfile] {
        speakers.values.filter { $0.mergedInto == nil && $0.discarded }.sorted { $0.lastSeen > $1.lastSeen }
    }

    /// Hides a voice that isn't a person worth knowing, such as music or a
    /// film, or brings one back. Its lines stay in the transcript with no speaker.
    func setDiscarded(_ id: UUID, _ discarded: Bool) {
        let name = speakers[id]?.displayName ?? "voice"
        edit(.setDiscarded(id, discarded), name: discarded ? "Discard" : "Restore", line: discarded ? "Discarded \(name)" : nil)
    }

    /// The speaker marked as the owner.
    var owner: SpeakerProfile? { activeSpeakers.first(where: \.isMe) }

    func rename(_ id: UUID, to name: String, contactId: String? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let wasNamed = speakers[id]?.name != nil
        edit(
            .rename(id, to: name, contactId: contactId), name: wasNamed ? "Rename" : "Name",
            line: trimmed.isEmpty ? nil : wasNamed ? "Renamed to \(trimmed)" : "Named \(trimmed)")
    }

    func setMe(_ id: UUID, _ isMe: Bool) {
        edit(.setMe(id, isMe), name: isMe ? "Mark as Me" : "Not Me", line: isMe ? "Marked as you" : nil)
    }

    func merge(_ sourceId: UUID, into destinationId: UUID) {
        let source = speakers[sourceId]?.displayName ?? "voice"
        let destination = speakers[destinationId]?.displayName ?? "voice"
        edit(.merge(sourceId, into: destinationId), name: "Merge", line: "Merged \(source) into \(destination)")
    }

    // MARK: - Undo

    /// One change made by hand, for the Edit menu.
    struct UndoEntry {
        let name: String
        let change: SpeakerRegistry.Change
        /// The connected app that made it, such as "Claude", when an agent did.
        var app: String? = nil
    }

    /// What just happened, shown for ten seconds with its undo.
    struct UndoLine: Equatable {
        let text: String
        let at: Date
    }

    /// The voice the menu bar's Person items act on: the one a step is about,
    /// the highlighted row on People, or the person whose page is open.
    var focusedSpeaker: SpeakerProfile? {
        // With the palette open, only what it has in hand: not the page behind it.
        let id = palette.isOpen ? palette.voiceId ?? palette.selectedItem?.speakerId : focus.row ?? focus.page
        return id.flatMap { speaker(for: $0) }
    }

    private(set) var undoStack: [UndoEntry] = []
    private(set) var redoStack: [UndoEntry] = []
    private(set) var undoLine: UndoLine?
    /// Notes aren't sent this soon after a change
    /// made by hand, so undoing it straight away costs nothing.
    private(set) var holdOff = ChangeHoldOff()

    var undoTitle: String { undoStack.last.map { "Undo \($0.name)" } ?? "Undo" }
    var redoTitle: String { redoStack.last.map { "Redo \($0.name)" } ?? "Redo" }

    /// Makes a change to a speaker that ⌘Z takes back.
    private func edit(_ edit: SpeakerRegistry.Edit, name: String, line: String?) {
        Task { await performEdit(edit, name: name, line: line) }
    }

    /// Makes a change to a speaker that ⌘Z takes back, finished when it's
    /// made. `app` is the agent's app when one asked for it. False when it
    /// changed nothing.
    @discardableResult
    func performEdit(_ edit: SpeakerRegistry.Edit, name: String, line: String?, app: String? = nil) async -> Bool {
        guard let registry else { return false }
        let change = await registry.perform(edit)
        guard !change.isEmpty else { return false }
        undoStack.append(UndoEntry(name: name, change: change, app: app))
        redoStack = []
        holdOff.touch()
        show(line.map { text in app.map { "\($0): \(text)" } ?? text })
        return true
    }

    func undo() {
        guard let registry, let entry = undoStack.popLast() else { return }
        redoStack.append(entry)
        holdOff.touch()
        show(nil)
        Task { await registry.apply(entry.change) }
    }

    func redo() {
        guard let registry, let entry = redoStack.popLast() else { return }
        undoStack.append(entry)
        holdOff.touch()
        Task { await registry.apply(entry.change, redo: true) }
    }

    private func show(_ text: String?) {
        guard let text else {
            undoLine = nil
            return
        }
        let line = UndoLine(text: text, at: Date())
        undoLine = line
        Task {
            try? await Task.sleep(for: .seconds(ChangeHoldOff.seconds))
            if undoLine == line { undoLine = nil }
        }
    }

    /// Links a voice to a notes server account, or unlinks it with nil.
    func linkMember(_ id: UUID, to memberId: String?) {
        Task { await linkMemberNow(id, to: memberId) }
    }

    func linkMemberNow(_ id: UUID, to memberId: String?) async {
        await registry?.linkMember(id, to: memberId)
    }

    // MARK: - Conversation speaker pass

    /// Where the conversation pass has finished: every utterance that ended by
    /// then was labelled with its whole conversation and taught the voices.
    private static let speakerPassKey = ServerProfile.current.key("speakerPassFinishedThrough")

    private static let callRelabelKey = ServerProfile.current.key("callsRelabelledForCloseMatch2")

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
        guard speakerPassTask == nil, let registry else { return }
        speakerPass = SpeakerPass(backend: mlWorker, registry: registry)
        speakerPassTask = Task { [weak self] in
            if UserDefaults.standard.object(forKey: Self.speakerPassKey) == nil, let self {
                // First run: start from the latest conversation. Older ones keep
                // their labels until Recheck.
                let started = DispatchTime.now().uptimeNanoseconds
                self.speakerPassFinishedThrough =
                    SpeakerPass.chunks(self.segments.filter { $0.track != .mic }).last?.first?.start
                    .addingTimeInterval(-1) ?? Date()
                HangWatch.markIfSlow("speaker chunks: first run", since: started)
            }
            if !UserDefaults.standard.bool(forKey: Self.callRelabelKey), let self {
                // Recent calls were labelled when a voice heard at length could still
                // match someone who only sounds alike, so they are labelled once more.
                let cutoff = Date().addingTimeInterval(-14 * 24 * 3600)
                let beforeStarted = DispatchTime.now().uptimeNanoseconds
                let before = Dictionary(self.segments.map { ($0.id, $0.turns) }, uniquingKeysWith: { first, _ in first })
                HangWatch.markIfSlow("call relabel: lines before", since: beforeStarted)
                var labelledAll = true
                HangWatch.mark("relabel calls")
                for call in CallStore.load() where call.speakersSettled == true && call.startedAt > cutoff {
                    let labelled = await self.relabelSpeakers(from: call.startedAt, to: call.endedAt ?? call.startedAt)
                    labelledAll = labelledAll && labelled
                }
                // Notes already written name the old speakers, so they are written
                // again, and so is one being written now, which read the old labels.
                let staleStarted = DispatchTime.now().uptimeNanoseconds
                let changedSegs = self.segments.filter { segment in before[segment.id].map { $0 != segment.turns } ?? false }
                if !changedSegs.isEmpty { await self.ensureNotesLoaded() }
                let stale = Set(changedSegs.compactMap { self.topicAssignments[$0.id]?.topic })
                HangWatch.markIfSlow("call relabel: changed lines", since: staleStarted)
                if !stale.isEmpty {
                    await self.noteWriter.forgot()
                    try? await self.noteWriter.notes.remove(stale)
                    await self.reloadNotes()
                    self.checkForNotesNow()
                }
                // A call whose audio couldn't be read is tried again next launch.
                if labelledAll { UserDefaults.standard.set(true, forKey: Self.callRelabelKey) }
            }
            while !Task.isCancelled {
                await self?.runSpeakerPasses()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    // MARK: - Hindi and Chinese

    private let languagePass = LanguagePass()
    private var languagePassTask: Task<Void, Never>?
    /// IDs of unchecked lines that looked like they weren't English. Only
    /// suspects are stored (typically a handful), avoiding a 34k-entry map.
    @ObservationIgnored private var suspectLineIds: Set<UUID> = []
    /// Segments ending before this timestamp have already been judged by
    /// `NLLanguageRecognizer`, so idle ticks skip re-scanning all history.
    @ObservationIgnored private var languageJudgedThrough: Date = .distantPast
    /// Newly saved live/call segments whose audio ended before `languageJudgedThrough`
    /// (for example after a cold worker start or ML queue backlog) so they are still judged.
    @ObservationIgnored private var unjudgedLateSegmentIds: Set<UUID> = []
    @ObservationIgnored private var languageJudgingInFlight: Set<UUID> = []
    @ObservationIgnored private var lastIdleLanguageCheckVersion = -1
    @ObservationIgnored private var lastIdleLineReviewVersion = -1
    @ObservationIgnored private var lastIdleSpeakerPassState: (version: Int, hasOpen: Bool) = (-1, true)

    /// Every minute, transcribes again the lines that didn't come out as
    /// English, and the lines near them, a few at a time, oldest first. Lines
    /// from before this existed are caught up the same way.
    private func startLanguagePasses() {
        guard languagePassTask == nil else { return }
        languagePassTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.runLanguagePass()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// A note is written again when lines this recent turn out to be Hindi or
    /// Chinese, such as when the models were still downloading as it was
    /// written. Catching up on older recordings leaves their notes alone,
    /// rather than rewriting weeks of notes at once.
    private static let languageRewriteWindow: TimeInterval = 3 * 24 * 3600

    private func markUnjudgedIfLate(_ segment: TranscriptSegment) {
        if segment.language == nil && segment.end < languageJudgedThrough {
            unjudgedLateSegmentIds.insert(segment.id)
        }
    }

    private func runLanguagePass(limit: Int = 20) async {
        // Skip O(N) history scan when nothing changed and last check had nothing due.
        let settled = Date().addingTimeInterval(-20)
        if lastIdleLanguageCheckVersion == segmentChanges && unjudgedLateSegmentIds.isEmpty
            && languageJudgedThrough >= (segments.last?.end ?? .distantPast)
        {
            return
        }
        HangWatch.mark("language pass")
        // Judge lines ending since our last watermark plus any delayed live/call inserts.
        // Advance the watermark before yielding so any delayed line saved during
        // classification is captured in `unjudgedLateSegmentIds` instead of skipped.
        let scannedChanges = segmentChanges
        let watermark = languageJudgedThrough
        let lateIds = unjudgedLateSegmentIds
        unjudgedLateSegmentIds.removeAll()
        languageJudgedThrough = max(languageJudgedThrough, settled)
        let unjudged = segments.filter {
            $0.language == nil && (($0.end >= watermark && $0.end < settled) || lateIds.contains($0.id))
        }
        if !unjudged.isEmpty {
            let judgeStarted = Date()
            languageJudgingInFlight = Set(unjudged.map(\.id))
            defer { languageJudgingInFlight.removeAll() }
            let found = await Task.detached(priority: .utility) { LanguagePass.suspectIds(unjudged) }.value
            suspectLineIds.formUnion(found)
            HangWatch.mark(
                "language pass: judged \(unjudged.count) lines in \(Int(Date().timeIntervalSince(judgeStarted) * 1000)) ms, "
                    + "\(found.count) may not be English")
        }
        let dueNow = LanguagePass.due(segments, suspectIds: suspectLineIds, settled: settled)
        guard !dueNow.isEmpty else {
            if segmentChanges == scannedChanges && unjudgedLateSegmentIds.isEmpty {
                lastIdleLanguageCheckVersion = scannedChanges
            }
            return
        }
        // Speaker passes rewrite the same lines, so the two take turns. The
        // lines are picked after the wait, as a speaker pass may change them.
        while isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
        isSpeakerPassRunning = true
        defer { isSpeakerPassRunning = false }

        var outcomes: [UUID: LanguagePass.Outcome] = [:]
        for segment in LanguagePass.due(segments, suspectIds: suspectLineIds, settled: settled).prefix(limit) {
            outcomes[segment.id] = await languagePass.check(store.audioURL(for: segment))
        }

        // Applied to each line as it is now: a speaker given by hand while
        // the audio was being checked is kept.
        var changed: [TranscriptSegment] = []
        var pendingSaveIds: Set<UUID> = []
        for segment in segments {
            guard let outcome = outcomes[segment.id], segment.language == nil else { continue }
            switch outcome {
            case .unavailable:
                break
            case .keep:
                var updated = segment
                updated.language = "en"
                changed.append(updated)
                pendingSaveIds.insert(segment.id)
            case .rewrite(let rewrite):
                changed.append(
                    TranscriptSegment(
                        id: segment.id, start: segment.start, end: segment.end, text: rewrite.text,
                        confidence: segment.confidence, audioFile: segment.audioFile,
                        turns: LanguagePass.turns(segment.turns, words: rewrite.words),
                        recordingId: segment.recordingId, words: rewrite.words, language: rewrite.language,
                        heardAs: segment.text, callId: segment.callId, track: segment.track))
                pendingSaveIds.insert(segment.id)
            }
        }
        // Drop suspect IDs that were forgotten or already updated meanwhile;
        // retain pending ones until their day's replacement actually saves.
        for (id, outcome) in outcomes where !pendingSaveIds.contains(id) {
            if case .unavailable = outcome { continue }
            suspectLineIds.remove(id)
        }
        var rewrittenTopics: Set<Int> = []
        for (day, daySegments) in Dictionary(grouping: changed, by: { Calendar.current.startOfDay(for: $0.start) }) {
            do {
                try await store.replace(daySegments, on: day)
            } catch {
                print("Failed to save rewritten lines: \(error)")
                continue
            }
            for segment in daySegments { suspectLineIds.remove(segment.id) }
            if daySegments.contains(where: { $0.heardAs != nil }) {
                await ensureNotesLoaded()
            }
            let positions = Dictionary(segments.indices.map { (segments[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
            for segment in daySegments {
                guard let position = positions[segment.id] else { continue }
                // Saved while the day's file was being written: keep a speaker given by hand meanwhile.
                var segment = segment
                if segments[position].turns?.contains(where: { $0.isManual == true }) == true,
                    segment.heardAs == nil
                {
                    segment.turns = segments[position].turns
                }
                segments[position] = segment
                if segment.heardAs != nil, Date().timeIntervalSince(segment.end) < Self.languageRewriteWindow,
                    let topic = topicAssignments[segment.id]?.topic, notes[topic] != nil
                {
                    rewrittenTopics.insert(topic)
                }
            }
        }
        // A note being written now read the lines as they were before.
        if changed.contains(where: { $0.heardAs != nil && topicAssignments[$0.id]?.topic != nil }) {
            await noteWriter.forgot()
        }
        if !rewrittenTopics.isEmpty {
            try? await noteWriter.notes.remove(rewrittenTopics)
            await reloadNotes()
        }
    }

    // MARK: - Misheard words

    private let lineReviewer = LineReviewer()
    private var lineReviewTask: Task<Void, Never>?
    /// After a failed run, such as when Codex is out of usage, the next waits a while.
    @ObservationIgnored private var lineReviewFailedAt: Date?
    private static let lineReviewRetryDelay: TimeInterval = 10 * 60
    /// Passages read at the same time while catching up.
    private static let lineReviewParallel = 3

    /// Every minute, has `LineReview` fix the lines that have settled,
    /// newest first, so a backlog such as every line saved before this
    /// existed is caught up from the most recent talk back.
    private func startLineReviews() {
        guard lineReviewTask == nil else { return }
        #if DEBUG
            // Test runs don't start the agents.
            if DebugRun.isOffline { return }
        #endif
        lineReviewTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.runLineReviews()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func runLineReviews(rounds: Int = 4) async {
        if let failed = lineReviewFailedAt, Date().timeIntervalSince(failed) < Self.lineReviewRetryDelay { return }
        if lastIdleLineReviewVersion == segmentChanges { return }
        for _ in 0..<rounds {
            let now = Date()
            // Lines the language pass hasn't judged or is still going to
            // transcribe again wait for it. Before macOS 26 it never can.
            var pending: Set<UUID> = []
            if #available(macOS 26.0, *) {
                let watermark = languageJudgedThrough
                pending = Set(segments.lazy.filter { $0.language == nil && $0.end >= watermark }.map(\.id))
                pending.formUnion(unjudgedLateSegmentIds)
                pending.formUnion(languageJudgingInFlight)
                pending.formUnion(LanguagePass.due(segments, suspectIds: suspectLineIds, settled: now).map(\.id))
            }
            let ready = LineReview.chunks(segments, pending: pending, now: now).filter(\.isReady)
            guard !ready.isEmpty else {
                // Only cache idle state when no unreviewed segments are waiting to settle.
                if pending.isEmpty && !segments.contains(where: { $0.reviewed == nil }) {
                    lastIdleLineReviewVersion = segmentChanges
                }
                return
            }
            let batch = Array(ready.suffix(Self.lineReviewParallel).reversed())
            let speakers = SpeakerDirectory.load()
            HangWatch.mark("line review: \(batch.count) of \(ready.count) passages")

            let reviewer = lineReviewer
            let outcomes = await withTaskGroup(of: (Int, LineReviewer.Outcome).self) { group in
                for (index, chunk) in batch.enumerated() {
                    group.addTask { (index, await reviewer.review(chunk, speakers: speakers)) }
                }
                var out: [(Int, LineReviewer.Outcome)] = []
                for await outcome in group { out.append(outcome) }
                return out
            }
            var edits: [LineReview.Edit] = []
            var read: Set<UUID> = []
            var failure: String?
            for (index, outcome) in outcomes {
                switch outcome {
                case .reviewed(let found):
                    edits += found
                    read.formUnion(batch[index].lines.map(\.id))
                case .failed(let reason):
                    failure = reason
                }
            }
            await applyLineReview(read: read, edits: edits)
            if let failure {
                print("Line review failed: \(failure)")
                lineReviewFailedAt = Date()
                return
            }
        }
    }

    /// Makes the edits on the lines as they are now, and marks the lines read.
    /// The lines shown change at once. Each day's file is then changed the
    /// same way from the lines as saved, so a speaker given by hand while it
    /// saves isn't written over. A day that fails to save goes back to how
    /// it was, to be read again.
    private func applyLineReview(read: Set<UUID>, edits: [LineReview.Edit]) async {
        guard !read.isEmpty else { return }
        // Speaker passes rewrite the same lines, so the two take turns.
        while isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
        isSpeakerPassRunning = true
        defer { isSpeakerPassRunning = false }

        let byLine = Dictionary(grouping: edits, by: \.segmentId)
        var all = segments
        var days: [Date: Set<UUID>] = [:]
        var before: [UUID: TranscriptSegment] = [:]
        var after: [UUID: TranscriptSegment] = [:]
        var edited: Set<UUID> = []
        for index in all.indices where read.contains(all[index].id) {
            let segment = all[index]
            let (updated, didEdit) = LineReview.applying(byLine[segment.id] ?? [], to: segment)
            all[index] = updated
            before[segment.id] = segment
            after[segment.id] = updated
            days[Calendar.current.startOfDay(for: segment.start), default: []].insert(segment.id)
            if didEdit { edited.insert(segment.id) }
        }
        segments = all

        var failed: Set<UUID> = []
        for (day, ids) in days {
            do {
                try await store.applyReview(ids, edits: edits.filter { ids.contains($0.segmentId) }, on: day)
            } catch {
                print("Failed to save reviewed lines: \(error)")
                failed.formUnion(ids)
            }
        }
        if !failed.isEmpty {
            var all = segments
            for index in all.indices where failed.contains(all[index].id) {
                // Untouched since: as it was. Changed since: just not read.
                if all[index] == after[all[index].id], let original = before[all[index].id] {
                    all[index] = original
                } else {
                    all[index].reviewed = nil
                }
            }
            segments = all
            edited.subtract(failed)
        }
        HangWatch.mark("line review: read \(read.count - failed.count) lines, fixed \(edited.count)")
        guard !edited.isEmpty else { return }

        // Where the lines are filed, read fresh: the segmenter may have filed
        // them since this model last loaded its topics.
        let assignments = await TopicStore().data.assignments
        var stopsNotes = false
        var rewrittenTopics: Set<Int> = []
        for id in edited {
            guard let topic = assignments[id.uuidString]?.topic else { continue }
            let isRecent = after[id].map { Date().timeIntervalSince($0.end) < Self.languageRewriteWindow } ?? false
            if await noteWriter.notes.note(for: topic) == nil {
                stopsNotes = true
            } else if isRecent {
                rewrittenTopics.insert(topic)
                stopsNotes = true
            }
        }
        // A note being written now read these lines as they were before: its
        // own, or recent ones it was given as context. Fixes to older notes'
        // lines, as when catching up, leave it alone, or every batch would be
        // thrown away until the catching up is done.
        if stopsNotes { await noteWriter.forgot() }
        if !rewrittenTopics.isEmpty {
            try? await noteWriter.notes.remove(rewrittenTopics)
            await reloadNotes()
        }
    }

    /// Whether Recheck can run: the conversation speaker model has loaded.
    var canRecheckSpeakers: Bool { speakerPass != nil }

    private func runSpeakerPasses() async {
        guard let speakerPass, speakerRecheckProgress == nil, !isSpeakerPassRunning else { return }
        if !lastIdleSpeakerPassState.hasOpen && lastIdleSpeakerPassState.version == segmentChanges { return }
        HangWatch.mark("speaker pass")
        isSpeakerPassRunning = true
        defer { isSpeakerPassRunning = false }

        let finished = speakerPassFinishedThrough
        let chunksStarted = DispatchTime.now().uptimeNanoseconds
        let chunks = SpeakerPass.chunks(segments.filter { $0.end > finished && $0.track != .mic })
        HangWatch.markIfSlow("speaker chunks: pass", since: chunksStarted)
        if chunks.isEmpty {
            lastIdleSpeakerPassState = (segmentChanges, false)
            return
        }
        var sawOpen = false
        let now = Date()
        for (index, chunk) in chunks.enumerated() {
            guard let last = chunk.last else { continue }
            // A call that has ended is over, however recent.
            let callEnded = last.callId.map(finishedCallIds.contains) ?? false
            let isOpen = index == chunks.count - 1 && now.timeIntervalSince(last.end) < SpeakerPass.conversationGap
                && !callEnded
            if isOpen {
                sawOpen = true
                guard last.end > lastOpenPassThrough, now.timeIntervalSince(lastOpenPassAt) >= 120 else { continue }
                await applySpeakers(await speakerPass.label(chunk, audio: audioURLs(chunk), learn: false, keepAudio: true))
                lastOpenPassThrough = last.end
                lastOpenPassAt = now
            } else {
                await applySpeakers(await speakerPass.label(chunk, audio: audioURLs(chunk), learn: true, keepAudio: false))
                speakerPassFinishedThrough = last.end
            }
        }
        let hasRemaining = segments.contains { $0.end > speakerPassFinishedThrough && $0.track != .mic }
        lastIdleSpeakerPassState = (segmentChanges, sawOpen || hasRemaining)
    }

    /// Labels the conversations around a time range again, for an iPhone
    /// recording transcribed after its conversation was already labelled.
    /// False when a conversation couldn't be labelled.
    @discardableResult
    private func relabelSpeakers(from start: Date, to end: Date) async -> Bool {
        guard let speakerPass else { return false }
        while isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
        isSpeakerPassRunning = true
        defer { isSpeakerPassRunning = false }
        // Whole conversations, so each voice is judged on everything it said.
        let chunksStarted = DispatchTime.now().uptimeNanoseconds
        let around = SpeakerPass.chunks(segments.filter { $0.track != .mic }).filter { chunk in
            guard let first = chunk.first, let last = chunk.last else { return false }
            return last.end > start.addingTimeInterval(-SpeakerPass.conversationGap)
                && first.start < end.addingTimeInterval(SpeakerPass.conversationGap)
        }
        HangWatch.markIfSlow("speaker chunks: relabel", since: chunksStarted)
        var labelledAll = true
        for chunk in around {
            let update = await speakerPass.label(chunk, audio: audioURLs(chunk), learn: false, keepAudio: false)
            if update.turns.isEmpty { labelledAll = false }
            await applySpeakers(update)
        }
        return labelledAll
    }

    /// Runs speaker detection again over every recording. Every conversation is
    /// diarized first, then the voices from all of them are grouped into
    /// people at once, so each person is recognised with everything they've
    /// said in view, and only then are lines labelled. Lines given a speaker
    /// by hand keep it.
    func recheckSpeakers() {
        guard let speakerPass, let registry, speakerRecheckProgress == nil, backfillRemaining == 0 else { return }
        let countStarted = DispatchTime.now().uptimeNanoseconds
        speakerRecheckProgress = (0, SpeakerPass.chunks(segments.filter { $0.track != .mic }).count)
        HangWatch.markIfSlow("speaker chunks: recheck count", since: countStarted)
        speakerRecheckSummary = nil
        Task {
            while isSpeakerPassRunning { try? await Task.sleep(for: .seconds(1)) }
            isSpeakerPassRunning = true
            defer { isSpeakerPassRunning = false }
            // Read after the wait: the pass that just finished may have changed the lines.
            let chunksStarted = DispatchTime.now().uptimeNanoseconds
            let chunks = SpeakerPass.chunks(segments.filter { $0.track != .mic })
            HangWatch.markIfSlow("speaker chunks: recheck", since: chunksStarted)
            speakerRecheckProgress = (0, chunks.count)

            var heard: [(found: SpeakerPass.Heard, offset: Int)] = []
            var voices: [HeardVoice] = []
            // Voices from the other side of a call, which can't be the owner.
            var remote: Set<Int> = []
            for (index, chunk) in chunks.enumerated() {
                if let found = await speakerPass.listen(chunk, audio: audioURLs(chunk)) {
                    heard.append((found, voices.count))
                    if chunk.first?.track == .remote {
                        remote.formUnion(voices.count..<voices.count + found.voices.count)
                    }
                    voices += found.voices
                }
                speakerRecheckProgress = (index + 1, chunks.count)
            }
            let ids = await registry.rebuild(voices, remote: remote)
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
        HangWatch.mark("apply speakers: \(update.turns.count) lines")
        let indexStarted = DispatchTime.now().uptimeNanoseconds
        let index = Dictionary(segments.indices.map { (segments[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        HangWatch.markIfSlow("apply speakers: index", since: indexStarted)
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

        // Counted off the main thread: it goes through every line ever
        // heard. The count is only used if no line and no speaker changed
        // while it ran: a pruning recount treats a voice no line uses as
        // unused, and a line given to a new voice meanwhile, or a merge undone
        // meanwhile, would make it look unused. Lines that keep changing, such
        // as during a long iPhone import, are counted here on the main thread
        // as before, after a few tries. The registry checks once more that
        // the merges the count went by are still its own (see `recount`).
        var counted: (stats: [UUID: SpeechStats], speakers: [UUID: SpeakerProfile])?
        for _ in 0..<3 {
            let (changes, segments, speakers) = (segmentChanges, segments, speakers)
            let result = await Task.detached(priority: .utility) { Self.speechStats(segments, speakers: speakers) }.value
            if changes == segmentChanges && speakers == self.speakers {
                counted = (result, speakers)
                break
            }
        }
        let used = counted ?? (Self.speechStats(segments, speakers: speakers), speakers)
        await registry?.recount(used.stats, prune: prune, countedWith: used.speakers.mapValues(\.mergedInto))
        return changed
    }

    nonisolated private static func speechStats(
        _ segments: [TranscriptSegment], speakers: [UUID: SpeakerProfile]
    ) -> [UUID: SpeechStats] {
        var stats: [UUID: SpeechStats] = [:]
        for segment in segments {
            for turn in segment.turns ?? [] {
                guard let id = speaker(for: turn.speakerId, in: speakers)?.id ?? turn.speakerId else { continue }
                let time = segment.start.addingTimeInterval(turn.start)
                var stat = stats[id] ?? SpeechStats(seconds: 0, first: time, last: time)
                stat.seconds += turn.end - turn.start
                stat.first = min(stat.first, time)
                stat.last = max(stat.last, time)
                stats[id] = stat
            }
        }
        return stats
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
        Task { await assignNow(segmentId: segmentId, turnIndex: turnIndex, to: speakerId) }
    }

    /// `assign`, finished when the line is saved. Returns the speaker the
    /// line is given to, or nil when the line is gone.
    @discardableResult
    func assignNow(segmentId: UUID, turnIndex: Int, to speakerId: UUID?) async -> UUID? {
        guard let registry,
            let segment = segments.first(where: { $0.id == segmentId })
        else { return nil }
        var turns = segment.turns ?? [
            SpeakerTurn(
                speakerId: nil, start: 0, end: segment.end.timeIntervalSince(segment.start),
                text: segment.text)
        ]
        guard turns.indices.contains(turnIndex) else { return nil }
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
        return destinationId
    }

    func setPaused(_ paused: Bool, reason: PauseReason) {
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
            AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject), &address, Self.deviceListenerQueue
            ) { [weak self] _, _ in
                // Read on `deviceQueue`, then hand over to the main thread
                // without waiting for it.
                Self.deviceQueue.async {
                    let devices = InputDevice.snapshot()
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.devicesChanged(devices) } }
                }
            }
        }
        Self.deviceQueue.async { [weak self] in
            let devices = InputDevice.snapshot()
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.devicesChanged(devices) } }
        }
    }

    /// Where Core Audio tells Hobola about microphones coming and going.
    /// Never the main queue: Core Audio delivers a listener by waiting for
    /// its queue, and if the main thread was meanwhile in a Core Audio call
    /// that waits for that delivery to finish, such as stopping capture on a
    /// microphone that just disappeared, neither could go on and the app
    /// froze for good. The listeners only queue a read and return, so a
    /// delivery never waits on Core Audio either.
    nonisolated private static let deviceListenerQueue = DispatchQueue(
        label: "dev.moulik.hobola.devices.listeners", qos: .userInitiated)
    /// Where the microphones are read. It's serial, so snapshots are read in
    /// the order the changes came and reach the main queue in that order,
    /// and the last one applied is the newest.
    nonisolated private static let deviceQueue = DispatchQueue(label: "dev.moulik.hobola.devices", qos: .userInitiated)

    /// The microphones as they are now, read off the main thread.
    nonisolated private static func readDevices() async -> InputDevice.Snapshot {
        await withCheckedContinuation { done in
            deviceQueue.async { done.resume(returning: InputDevice.snapshot()) }
        }
    }

    /// Counts device lists applied, and keeps the newest, so a capture that
    /// was starting meanwhile can tell its microphone went out of date.
    @ObservationIgnored private var deviceChanges = 0
    @ObservationIgnored private var latestDevices: InputDevice.Snapshot?

    private func devicesChanged(_ devices: InputDevice.Snapshot) {
        deviceChanges += 1
        latestDevices = devices
        let wasConnected = inputDevices.contains { $0.uid == inputDeviceUID }
        if inputDevices != devices.all { inputDevices = devices.all }
        if defaultInput != devices.forDefault { defaultInput = devices.forDefault }
        let isConnected = inputDevices.contains { $0.uid == inputDeviceUID }
        // The chosen microphone came back, so switch to it from the default.
        if inputDeviceUID != nil, !wasConnected, isConnected {
            useChosenDevice()
        }
        // Capture stays on one microphone, so it moves when the
        // one it should use changes, such as the system default.
        // A microphone appearing can also be what a failed start
        // was waiting for.
        if let session = callSession {
            if callInputDevice(in: devices)?.uid != session.micDeviceUID {
                Task { await restartCapture() }
            }
            return
        }
        let wanted = deviceToCapture(in: devices)?.uid
        let moved = captureTask != nil && wanted != captureDeviceUID
        let unblocked = captureTask == nil && isFailed && wanted != nil
        if moved || unblocked {
            Task { await restartCapture() }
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
    private func deviceToCapture(in devices: InputDevice.Snapshot) -> InputDevice? {
        let chosen = usingDefaultForNow ? nil : inputDeviceUID
        return chosen.flatMap { uid in devices.all.first { $0.uid == uid } } ?? devices.forDefault
    }

    /// The microphone for a call: the chosen one, otherwise the system's
    /// default input even if it's a Bluetooth headset. The call app already
    /// put the headset in call mode, and it's the microphone the call hears.
    private func callInputDevice(in devices: InputDevice.Snapshot) -> InputDevice? {
        let chosen = usingDefaultForNow ? nil : inputDeviceUID
        return chosen.flatMap { uid in devices.all.first { $0.uid == uid } } ?? devices.systemDefault
            ?? devices.forDefault
    }

    private var isFailed: Bool {
        if case .failed = status { true } else { false }
    }

    /// Whether in-person listening should be running now, as `reconcileCapture` decides it.
    private var wantsInPersonCapture: Bool {
        pauseReasons.isEmpty && !(recordCalls && detectedCall != nil)
    }

    private func restartCapture() async {
        needsRestart = true
        await reconcileCapture()
    }

    /// Starts or stops capture to match the current pause reasons. Stopping
    /// awaits the capture task, so calls that arrive meanwhile only set a flag
    /// and the running call loops until nothing has changed.
    private func reconcileCapture() async {
        #if DEBUG
            if DebugRun.isOffline { return showOfflineStatus() }
        #endif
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
                if shouldRun, captureTask == nil { await startCapture() }
                await stopCallCapture()
            }
            var startedCall = false
            if captureTask != nil && (!shouldRun || onCall || restart) {
                if onCall, callSession == nil {
                    capture.stop()
                    handsMicToCall = callMicTranscriber != nil && callRemoteTranscriber != nil
                    await startCallCapture(after: captureTask)
                    startedCall = true
                }
                await stopCapture()
                handsMicToCall = false
            }
            if onCall {
                if let callSession {
                    // A call that just started has already tried its microphone.
                    if !startedCall, restart || !callSession.isMicRunning { await startCallMic(callSession) }
                } else {
                    await startCallCapture()
                }
            } else if shouldRun {
                if captureTask == nil { await startCapture() }
            } else {
                status = .paused
            }
        }
        updateCallLead()
    }

    /// Only called from `reconcileCapture`, which runs one at a time, so no
    /// second capture can start while this one waits for the microphone.
    private func startCapture() async {
        guard let transcriber else { return }
        let stream: AsyncStream<[Float]>
        let seenDeviceChanges = deviceChanges
        let devices = await Self.readDevices()
        // Paused, or a call started, while the microphones were read. The
        // reconcile that asked for this runs again and does what's wanted now.
        guard wantsInPersonCapture else { return }
        let device = deviceToCapture(in: devices)
        do {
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
            stream = try await capture.start(device: device?.id)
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
        // Paused, or a call started, while the microphone started. Nothing
        // it heard is kept.
        guard wantsInPersonCapture else {
            UserDefaults.standard.removeObject(forKey: Self.startingDeviceKey)
            capture.stop()
            return
        }
        captureDeviceUID = device?.uid
        // The microphones changed while this one started, and it's no longer
        // the one to use. `devicesChanged` saw no capture running then, so
        // the reconcile running this restarts it.
        if deviceChanges != seenDeviceChanges, let latest = latestDevices,
            deviceToCapture(in: latest)?.uid != device?.uid
        {
            needsRestart = true
            needsReconcile = true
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
            if let self, self.handsMicToCall {
                let unfinished = await transcriber.takeUnfinished()
                // Being said when Forget was chosen: dropped, as its line would have been.
                self.micLead = unfinished.flatMap { taken in
                    let end = taken.start.addingTimeInterval(Double(taken.samples.count) / AudioCapture.sampleRate)
                    let forgotten = self.forgottenRanges.contains { $0.overlaps(taken.start...end) }
                    return forgotten ? nil : .init(samples: taken.samples, start: taken.start)
                }
            } else {
                await self?.handle(await transcriber.flush())
            }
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
        inPersonSpeechSince = nil
    }

    // MARK: - Calls

    private func callChanged(_ event: CallDetection.Event) {
        followCallSkip(event)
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
        updateCallLead()
        guard let callSession, let call = callMonitor.call else { return }
        callSession.retarget(processes: callMonitor.tapTargets(for: call).map(\.objectID))
    }

    /// Listens ahead of a call while an app looks about to be on one, and
    /// stops when none does. Nothing it hears is kept unless the call starts.
    private func updateCallLead() {
        let targets = callMonitor.leadTargets.map(\.objectID)
        guard recordCalls, pauseReasons.isEmpty, callSession == nil, callRemoteTranscriber != nil, !targets.isEmpty else {
            callLead?.stop()
            callLead = nil
            return
        }
        if let callLead {
            callLead.retarget(targets)
        } else {
            callLead = CallLead(processes: targets)
        }
    }

    /// `inPerson` is the in-person capture that is stopping for this call.
    private func startCallCapture(after inPerson: Task<Void, Never>? = nil) async {
        guard let call = detectedCall, let callMicTranscriber, let callRemoteTranscriber else { return }
        let title = callMonitor.label(for: call)
        var record: CallRecord
        let lead = callLead
        callLead = nil
        let targets = callMonitor.tapTargets(for: call)
        lead?.keep(onlyFrom: targets.map(\.objectID))
        if let paused = pausedCall, paused.detectedAt == call.startedAt {
            // Resuming after a pause during the same call continues it.
            record = paused.record
            record.parts = (record.parts ?? 1) + 1
            record.title = title
        } else {
            // The call began when the audio kept from before it did: the
            // other side's, or what the microphone is handing over, which is
            // the utterance being said or its last second. The speech was
            // noticed a little after it began.
            let now = Date()
            let handedOver = inPerson == nil ? 0 : inPersonSpeechSince.map { now.timeIntervalSince($0) + 1.5 } ?? 1
            record = CallRecord.new(
                title: title, appIDs: call.apps.compactMap(\.bundleIDs.first), output: .unknown,
                at: now.addingTimeInterval(-max(lead?.keptSeconds ?? 0, handedOver)))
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
        // Both sides start before anything is awaited, so nothing more is missed.
        print("Recording \(title) call \(callId), tapping \(targets.map { "\($0.bundleID)[\($0.pid)]" })")
        session.startRemote(processes: targets.map(\.objectID), lead: lead)
        await startCallMic(session, after: inPerson)
        // Where the call plays is read once both sides have started, and off
        // the main thread: the read waits on the audio server, which is slow
        // while devices change, as they do when a call begins. It is only
        // kept on the record.
        let output = await OutputRoute.read()
        session.setOutput(output)
        record.output = output
        print("Call \(callId) plays to \(output)")
        // Ended meanwhile: stopping it saved the finished record, which this
        // first one mustn't replace.
        guard callSession === session else { return }
        do {
            try await callStore.save(record)
        } catch {
            print("Couldn't save the call: \(error)")
        }
    }

    private func startCallMic(_ session: CallSession, after inPerson: Task<Void, Never>? = nil) async {
        let devices = await Self.readDevices()
        // The call stopped while the microphones were read.
        guard callSession === session else { return }
        let device = callInputDevice(in: devices)
        do {
            // What the in-person capture was in the middle of hearing goes
            // first. It waits here if the microphone doesn't start, for the retry.
            let lead: @MainActor @Sendable () async -> CallSession.MicLead? = { [weak self] in
                await inPerson?.value
                defer { self?.micLead = nil }
                return self?.micLead
            }
            try await session.startMic(device: device, lead: lead)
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
        // Left by a call whose microphone never started.
        micLead = nil
        // Still counts as recording while the last lines are saved, so
        // quitting waits for them.
        finishingCalls += 1
        defer { finishingCalls -= 1 }
        var record = await session.stop()
        partialText = nil
        // The call is still going, so it keeps its record whether recording
        // is paused or has already been resumed while the last lines saved.
        // A call the owner stopped recording is finished now instead: no
        // more of it will be recorded.
        if let call = detectedCall, recordCalls, !isSkippingCall {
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
        // A call that was just stopped is still saving its last lines.
        while finishingCalls > 0 { try? await Task.sleep(for: .milliseconds(100)) }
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

    /// Calls whose last lines are still being saved after their capture stopped.
    @ObservationIgnored private var finishingCalls = 0

    var isRecordingCall: Bool { callSession != nil || pausedCall != nil || finishingCalls > 0 }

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
        // Said during a stretch that was forgotten.
        if wasForgotten(utterance) { return }
        do {
            let segment = try await store.save(utterance, call: (callId, track))
            if wasForgotten(utterance) {
                try? await store.removeSegments([segment.id], on: [segment.start])
                return
            }
            // The two tracks finish lines out of order, so keep the list sorted.
            let index = segments.lastIndex { $0.start <= segment.start }.map { $0 + 1 } ?? 0
            segments.insert(segment, at: index)
            markUnjudgedIfLate(segment)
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
                inPersonSpeechSince = Date()
            case .speechEnded:
                if status == .hearingSpeech { status = .listening }
                inPersonSpeechSince = nil
                partialText = nil
                hidesPartials = false
            case .partial(let text):
                if !hidesPartials { partialText = text }
            case .utterance(let utterance):
                partialText = nil
                // A long stretch is cut into lines while the speech goes on.
                if inPersonSpeechSince != nil { inPersonSpeechSince = utterance.end }
                // Being said when Forget was chosen.
                if wasForgotten(utterance) { continue }
                do {
                    let segment = try await store.save(utterance)
                    // Forget can run while the line is being saved.
                    if wasForgotten(utterance) {
                        try? await store.removeSegments([segment.id], on: [segment.start])
                        continue
                    }
                    segments.append(segment)
                    markUnjudgedIfLate(segment)
                } catch {
                    print("Failed to save segment: \(error)")
                }
            }
        }
    }

    #if DEBUG
        /// An offline run captures nothing, so its status only follows what
        /// would pause it.
        private func showOfflineStatus() {
            let call = recordCalls ? detectedCall.map { Status.onCall(callMonitor.label(for: $0)) } : nil
            status = pauseReasons.isEmpty ? call ?? .listening : .paused
        }

        /// Puts an offline run in the state its switches ask for (see `DebugRun`).
        private func applyDebugSwitches() {
            let environment = ProcessInfo.processInfo.environment
            switch environment["HOBOLA_PAUSED"] {
            case nil, "0": break
            case "30m": pause(for: .halfHour)
            case "1h": pause(for: .hour)
            case "tomorrow": pause(for: .untilTomorrow)
            case "locked": pauseReasons.insert(.screenLocked)
            case "asleep": pauseReasons.insert(.sleep)
            default: pause(for: .untilResumed)
            }
            // HOBOLA_CALL=Zoom pretends a call on that app is being recorded.
            if let name = environment["HOBOLA_CALL"],
                let app = CallApp.catalog.first(where: { $0.name == name || $0.id == name.lowercased() })
            {
                let call = CallDetection.Call(startedAt: Date().addingTimeInterval(-12 * 60), apps: [app], activeApps: [app])
                detectedCall = call
                followCallSkip(.started(call))
                if environment["HOBOLA_CALL_STOPPED"] == "1" { stopRecordingCall() }
            }
            showOfflineStatus()
        }

        /// Runs the language pass now, for scripted test runs.
        func debugRunLanguagePass() async {
            await runLanguagePass()
        }

        /// Starts or ends a pretend Zoom call, the way call detection does.
        func debugCall(_ start: Bool) {
            let zoom = CallApp.catalog.first { $0.id == "zoom" }!
            if start {
                callChanged(.started(CallDetection.Call(startedAt: Date(), apps: [zoom], activeApps: [zoom])))
            } else if let call = detectedCall {
                callChanged(.ended(call, lastActive: Date()))
            }
        }

        /// `HOBOLA_FEED=1`: pretends someone talks every three seconds, the
        /// way live capture changes the model, without saving anything.
        private func feedTestSpeech() {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(6))
                while let self, let last = self.segments.last {
                    DebugRun.step = "speech"
                    self.status = .hearingSpeech
                    for count in 1...6 {
                        self.partialText = last.text.split(separator: " ").prefix(count * 2).joined(separator: " ")
                        try? await Task.sleep(for: .milliseconds(150))
                    }
                    self.partialText = nil
                    DebugRun.step = "new line"
                    self.segments.append(
                        TranscriptSegment(
                            id: UUID(), start: Date().addingTimeInterval(-2), end: Date(), text: last.text,
                            confidence: last.confidence, audioFile: last.audioFile, turns: last.turns))
                    self.status = .listening
                    try? await Task.sleep(for: .milliseconds(300))
                    DebugRun.step = "idle"
                    try? await Task.sleep(for: .seconds(2))
                }
            }
        }
    #endif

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
