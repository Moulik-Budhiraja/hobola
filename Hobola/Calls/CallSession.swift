import CoreAudio
import Foundation

/// Records one call as two tracks kept apart: the owner's microphone and
/// what the call apps play. Each track has its own transcriber, so the
/// microphone's lines are the owner's and the call's lines are split
/// between the other people on it. Both tracks are also saved whole.
///
/// When the call plays through speakers, the microphone hears the other
/// side too. Microphone lines wait until the call's audio has been
/// transcribed past them, and lines that only repeat what the call said
/// are dropped (`EchoFilter`).
@MainActor
final class CallSession {
    private(set) var record: CallRecord
    private let micCapture = AudioCapture(chunkSize: Transcriber.chunkSize)
    private var tap = ProcessTapCapture(chunkSize: Transcriber.chunkSize)
    private let micTranscriber: Transcriber
    private let remoteTranscriber: Transcriber
    private let micWriter: CallTrackWriter?
    private let remoteWriter: CallTrackWriter?
    private var micTask: Task<Void, Never>?
    /// The tap this call took over, if it was listening before the call started.
    private var lead: CallLead?
    private var remoteTask: Task<Void, Never>?

    /// Microphone lines waiting for the call's audio to catch up.
    private var pendingMic: [Utterance] = []
    /// Recent lines from the call's audio, to check microphone lines against.
    private var remoteHeard: [EchoFilter.Heard] = []
    /// How far the call's audio has been transcribed.
    private var remoteThrough: Date
    private var remoteSpeaking = false
    private(set) var micDeviceUID: String?

    /// Saves a line. The app model owns the transcript.
    private let save: (Utterance, CallTrack) async -> Void
    /// Speech starting and stopping and live text on the microphone, for the menu bar.
    private let onMicEvent: (TranscriberEvent) -> Void

    /// How long a microphone line waits at most for the call's audio.
    private static let maxHold: TimeInterval = 20

    init(
        record: CallRecord, micTranscriber: Transcriber, remoteTranscriber: Transcriber,
        save: @escaping (Utterance, CallTrack) async -> Void, onMicEvent: @escaping (TranscriberEvent) -> Void
    ) {
        self.record = record
        self.micTranscriber = micTranscriber
        self.remoteTranscriber = remoteTranscriber
        self.save = save
        self.onMicEvent = onMicEvent
        // Now, not when the call began: a session that resumes a call has
        // heard nothing of what came before it.
        remoteThrough = Date()
        func writer(_ url: URL) -> CallTrackWriter? {
            do {
                return try CallTrackWriter(url: url, start: record.startedAt)
            } catch {
                print("Couldn't create \(url.lastPathComponent): \(error)")
                return nil
            }
        }
        micWriter = writer(record.micURL)
        remoteWriter = writer(record.remoteURL)
    }

    /// Called when the microphone disconnects or changes format, like `AudioCapture`'s.
    var onMicConfigurationChange: (() -> Void)? {
        get { micCapture.onConfigurationChange }
        set { micCapture.onConfigurationChange = newValue }
    }

    /// Starts tapping the call's audio. The microphone starts separately, so
    /// a microphone that won't start doesn't lose the other side. With `lead`,
    /// a tap that was already listening carries on, starting with the last
    /// few seconds it heard.
    func startRemote(processes: [AudioObjectID], lead: CallLead? = nil) {
        // The stream's clock starts now. Starting it when the call began made
        // a session that resumes an hour-old call feed an hour of silence
        // through the transcriber first. The track's file is still lined up
        // with the call's start by its writer.
        var start = Date()
        let stream: AsyncStream<[Float]>
        if let lead {
            self.lead = lead
            tap = lead.tap
            (stream, start) = lead.handOver()
            tap.retarget(processes)
        } else {
            stream = tap.start(processes: processes, clockStart: start)
        }
        let transcriber = remoteTranscriber
        let writer = remoteWriter
        remoteTask = Task { [weak self] in
            await transcriber.reset(streamStartDate: start)
            var samples = 0
            for await chunk in stream {
                writer?.append(chunk, at: start.addingTimeInterval(Double(samples) / AudioCapture.sampleRate))
                samples += chunk.count
                let events = await transcriber.process(chunk)
                await self?.handleRemote(events, through: start.addingTimeInterval(Double(samples) / AudioCapture.sampleRate))
            }
            await self?.handleRemote(await transcriber.flush(), through: .distantFuture)
        }
    }

    /// Moves the tap when the call's processes change.
    func retarget(processes: [AudioObjectID]) {
        tap.retarget(processes)
    }

    func updateTitle(_ title: String, appIDs: [String]) {
        record.title = title
        record.appIDs = appIDs
    }

    /// Where the call plays, read once both sides have started.
    func setOutput(_ output: OutputRoute) {
        record.output = output
    }

    /// What the microphone heard just before the call's own capture began.
    struct MicLead: Sendable {
        let samples: [Float]
        let start: Date
    }

    /// How long after the lead the live microphone may begin and still
    /// carry straight on from it, with silence between.
    static let joinWithin: TimeInterval = 5

    /// Whether live audio that began at `captureStart` carries on from the lead.
    nonisolated static func joins(_ lead: MicLead, captureStart: Date, rate: Double = AudioCapture.sampleRate) -> Bool {
        let end = lead.start.addingTimeInterval(Double(lead.samples.count) / rate)
        return captureStart.timeIntervalSince(end) <= joinWithin
    }

    /// The audio to run through before the live microphone: the lead, with
    /// silence after it up to when capture began if it `joins`, and silence
    /// in front to make whole chunks. It ends where the live audio begins,
    /// or where the lead did.
    nonisolated static func head(_ lead: MicLead, captureStart: Date, chunkSize: Int, rate: Double = AudioCapture.sampleRate) -> [Float] {
        var head = lead.samples
        if joins(lead, captureStart: captureStart, rate: rate) {
            let gap = Int(captureStart.timeIntervalSince(lead.start) * rate) - lead.samples.count
            head += [Float](repeating: 0, count: max(gap, 0))
        }
        let over = head.count % chunkSize
        return over > 0 ? [Float](repeating: 0, count: chunkSize - over) + head : head
    }

    /// Starts, or restarts, the microphone side on `device`. `lead` gives
    /// what the microphone heard just before, once that is known; the live
    /// audio waits in the stream meanwhile.
    func startMic(device: InputDevice?, lead: (@MainActor @Sendable () async -> MicLead?)? = nil) async throws {
        await stopMic()
        guard !isStopped else { return }
        let stream = try await micCapture.start(device: device?.id)
        // Stopped while the microphone started. `stop` already ended the
        // microphone side, and its transcriber may be in use by the next
        // call, so nothing may read from it now.
        guard !isStopped else {
            micCapture.stop()
            return
        }
        micDeviceUID = device?.uid
        let captureStart = Date()
        let transcriber = micTranscriber
        let writer = micWriter
        micTask = Task { [weak self] in
            let rate = AudioCapture.sampleRate
            var start = captureStart
            var samples = 0
            func take(_ chunk: [Float]) async {
                writer?.append(chunk, at: start.addingTimeInterval(Double(samples) / rate))
                samples += chunk.count
                await self?.handleMic(await transcriber.process(chunk))
            }
            if let lead = await lead?() {
                let head = Self.head(lead, captureStart: captureStart, chunkSize: Transcriber.chunkSize)
                let joins = Self.joins(lead, captureStart: captureStart)
                // The head ends where the live audio begins, or where the lead did.
                let end = joins ? captureStart : lead.start.addingTimeInterval(Double(lead.samples.count) / rate)
                start = end.addingTimeInterval(-Double(head.count) / rate)
                await transcriber.reset(streamStartDate: start)
                for offset in stride(from: 0, to: head.count, by: Transcriber.chunkSize) {
                    await take(Array(head[offset..<offset + Transcriber.chunkSize]))
                }
                if !joins {
                    // The microphone took a while to start: the lead is a
                    // line of its own, at the time it was said.
                    await self?.handleMic(await transcriber.flush())
                    start = captureStart
                    samples = 0
                    await transcriber.reset(streamStartDate: start)
                }
            } else {
                await transcriber.reset(streamStartDate: start)
            }
            for await chunk in stream { await take(chunk) }
            await self?.handleMic(await transcriber.flush())
        }
    }

    func stopMic() async {
        micCapture.stop()
        await micTask?.value
        micTask = nil
        micDeviceUID = nil
    }

    var isMicRunning: Bool { micTask != nil }

    /// Stops recording both tracks now. `stop` then finishes transcribing them.
    func stopCapturing() {
        isStopped = true
        micCapture.stop()
        tap.stop()
    }

    /// Set once the session stops. A microphone start still waiting then
    /// gives up instead of recording for a session nobody owns.
    private var isStopped = false

    /// Stops both tracks, saves what's left and returns the finished record.
    func stop() async -> CallRecord {
        stopCapturing()
        await stopMic()
        await remoteTask?.value
        remoteTask = nil
        await release(force: true)
        micWriter?.close()
        remoteWriter?.close()
        record.endedAt = Date()
        record.heardRemoteAudio = tap.heardSound
        return record
    }

    private func handleRemote(_ events: [TranscriberEvent], through: Date) async {
        for event in events {
            switch event {
            case .speechStarted: remoteSpeaking = true
            case .speechEnded: remoteSpeaking = false
            case .partial: break
            case .utterance(let utterance):
                remoteHeard.append(Self.heard(utterance))
                await save(utterance, .remote)
            }
        }
        remoteThrough = through
        let cutoff = Date().addingTimeInterval(-120)
        remoteHeard.removeAll { $0.end < cutoff }
        await release(force: false)
    }

    private func handleMic(_ events: [TranscriberEvent]) async {
        for event in events {
            if case .utterance(let utterance) = event {
                pendingMic.append(utterance)
            } else {
                onMicEvent(event)
            }
        }
        await release(force: false)
    }

    private static func heard(_ utterance: Utterance) -> EchoFilter.Heard {
        EchoFilter.Heard(start: utterance.start, end: utterance.end, text: utterance.text, timed: utterance.words)
    }

    /// Saves microphone lines once the call's audio has been transcribed past
    /// them, unless they turn out to be its echo.
    private func release(force: Bool) async {
        guard !pendingMic.isEmpty else { return }
        // Reading the output device waits on the audio server, which can
        // take a while when devices are changing, so it happens off the main
        // thread. Lines are taken off `pendingMic` one at a time after this,
        // with no wait in between, so a release running alongside another
        // never handles the same line twice.
        let route = await OutputRoute.read()
        let now = Date()
        while let utterance = pendingMic.first {
            let caughtUp = remoteThrough > utterance.end.addingTimeInterval(EchoFilter.slack) && !remoteSpeaking
            guard force || !route.canEcho || caughtUp || now.timeIntervalSince(utterance.end) > Self.maxHold
            else { return }
            pendingMic.removeFirst()
            if route.canEcho, EchoFilter.isEcho(Self.heard(utterance), remote: remoteHeard) {
                record.echoesDropped += 1
                print("Call: dropped a microphone line heard from the speakers: \(utterance.text)")
                continue
            }
            onMicEvent(.utterance(utterance))
            await save(utterance, .mic)
        }
    }
}
