import Foundation

/// Receives interleaved float samples, channel count, sample rate, host time in seconds and origin.
typealias MeetingAudioHandler = @Sendable (
    _ samples: [Float], _ channels: Int, _ sampleRate: Double, _ hostTime: Double, _ input: MeetingAudioInput
) -> Void

/// Something that happened to a running capture without anyone asking for it.
enum MeetingAudioEvent: Equatable, Sendable {
    /// The microphone stopped, for example because another audio device connected. `restart` is needed.
    case microphoneInterrupted
    /// The other participants' audio is missing for this reason, or is back (nil). The source keeps
    /// trying on its own where that can help; the microphone goes on meanwhile.
    case systemAudio(problem: String?)
}

/// A source of meeting audio: the microphone plus the system output.
protocol MeetingAudioSource: AnyObject {
    /// Starts delivering interleaved float buffers stamped with host time in seconds.
    /// The handler and `onEvent` are called on capture threads.
    func start(_ handler: @escaping MeetingAudioHandler, onEvent: @escaping @Sendable (MeetingAudioEvent) -> Void)
        throws
    /// Starts an interrupted microphone again within the same capture; system audio is left alone.
    func restart() throws
    /// Stops all capture at once. Safe to call when not running.
    func stop()
}

/// Thread-safe wrapper so capture threads can add audio while the main actor cuts segments.
final class MeetingMixer: @unchecked Sendable {
    private let lock = NSLock()
    private var timeline: MeetingAudioTimeline

    init(segmentSeconds: Double = 10, latencySeconds: Double = 1) {
        timeline = MeetingAudioTimeline(segmentSeconds: segmentSeconds, latencySeconds: latencySeconds)
    }

    func add(samples: [Float], channels: Int, sampleRate: Double, hostTime: Double, from input: MeetingAudioInput) {
        lock.lock()
        defer { lock.unlock() }
        timeline.add(samples: samples, channels: channels, sampleRate: sampleRate, hostTime: hostTime, from: input)
    }

    func segments(now: Double) -> [[Int16]] {
        lock.lock()
        defer { lock.unlock() }
        return timeline.segments(now: now)
    }

    func drain() -> [[Int16]] {
        lock.lock()
        defer { lock.unlock() }
        var result: [[Int16]] = []
        while let segment = timeline.flush() { result.append(segment) }
        return result
    }
}

/// The meeting the Mac is capturing, as the user sees it.
enum MeetingListenerPhase: Equatable {
    case idle
    /// The notice must be acknowledged once on this Mac before anything is captured.
    case needsNotice
    case recording
    /// The microphone stopped on its own and is being started again; the meeting goes on.
    case recovering
    case paused
    /// Capture is off; buffered audio is still being sent before the hub closes the meeting.
    case finishing
    case failed(String)

    /// A capture is running or about to run again without the user doing anything.
    var isCapturing: Bool { self == .recording || self == .recovering }
}

/// Starts, pauses, resumes and stops a meeting captured on this Mac and fed to the hub.
///
/// - Nothing is captured before the hub has this Mac's acknowledgement of the current notice.
/// - Pause and stop turn capture off on the Mac first, whether or not the hub answers; the step is
///   queued behind the audio captured before it and reaches the hub when it is reachable.
/// - `phase` reports the effective capture state: `.recording` only while the source is running.
/// - A microphone that stops on its own is started again in the same meeting (`.recovering`); when
///   that keeps failing, the meeting is closed so the hub saves what it has.
@MainActor
final class MeetingListener: ObservableObject {
    @Published private(set) var phase: MeetingListenerPhase = .idle
    @Published private(set) var notice: MeetingNotice?
    @Published private(set) var meetingID: String?
    @Published private(set) var pendingItems = 0
    @Published private(set) var lastHubProblem: String?
    @Published private(set) var refusedItems = 0
    /// Meetings whose audio stays on this Mac until the hub confirms the transcript was saved.
    @Published private(set) var keptMeetings: [String] = []
    /// Of those, meetings the hub saved without all their audio.
    @Published private(set) var incompleteMeetings: [String] = []
    @Published private(set) var keptBytes = 0
    /// Kept meetings removed to stay within the size limit, since launch.
    @Published private(set) var droppedMeetings = 0
    /// Buffered items set aside on this Mac because their file could not be read.
    @Published private(set) var unreadableItems = 0
    /// What is missing from the recording right now, for example the other participants' audio.
    @Published private(set) var captureProblem: String?
    /// Host-clock seconds when the current meeting started, for the elapsed time on the pill.
    @Published private(set) var startedAt: Double?

    let deviceID: String
    private let hub: MeetingHubAPI
    private let source: MeetingAudioSource
    private let outbox: MeetingOutbox
    private let clock: () -> Double
    private let segmentSeconds: Double
    private var mixer: MeetingMixer
    private var nextSeq = 1
    private var sending = false
    /// Set across the awaits in `start`, so a second tap cannot open a second meeting.
    private var starting = false
    /// Changes on every start of the source, so an event from an earlier capture is ignored.
    private var captureRun = 0
    /// Waits before each attempt to start an interrupted microphone; after the last one it is given up.
    private let recoveryDelays: [Double]
    /// How long the hub may deny requests before items are set aside instead of waiting.
    static let deniedPatience: Double = 600
    private var deniedSince: Double?

    init(
        deviceID: String,
        hub: MeetingHubAPI,
        source: MeetingAudioSource,
        outbox: MeetingOutbox,
        segmentSeconds: Double = 10,
        recoveryDelays: [Double] = [0.3, 0.5, 1, 1, 2, 2, 3],
        clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.deviceID = deviceID
        self.hub = hub
        self.source = source
        self.outbox = outbox
        self.clock = clock
        self.segmentSeconds = segmentSeconds
        self.recoveryDelays = recoveryDelays
        mixer = MeetingMixer(segmentSeconds: segmentSeconds)
        closeInterruptedMeeting()
        refreshCounts()
    }

    // MARK: - Notice

    func refreshNotice() async {
        do {
            notice = try await hub.notice(deviceID: deviceID)
            if phase == .needsNotice, notice?.acknowledged == true { phase = .idle }
        } catch {
            lastHubProblem = error.localizedDescription
        }
    }

    /// Records the user's acknowledgement of the notice text shown in `language`.
    func acknowledge(language: String) async {
        guard let text = notice?.texts[language] else { return }
        do {
            try await hub.acknowledge(deviceID: deviceID, language: language, sha256: text.sha256)
            await refreshNotice()
        } catch {
            lastHubProblem = error.localizedDescription
        }
    }

    // MARK: - Control

    /// Starts a meeting. `source` is `manual` or `teams`; the title is optional.
    func start(source meetingSource: String = "manual", title: String = "") async {
        guard !starting, phase == .idle || phase == .needsNotice || isFailed else { return }
        starting = true
        defer { starting = false }
        await refreshNotice()
        guard notice?.acknowledged == true else {
            phase = .needsNotice
            return
        }
        do {
            let id = try await hub.start(deviceID: deviceID, source: meetingSource, title: title)
            meetingID = id
            try outbox.setOpenMeeting(id)
            nextSeq = 1
            deniedSince = nil
            mixer = MeetingMixer(segmentSeconds: segmentSeconds)
            try startSource()
            startedAt = clock()
            phase = .recording
            lastHubProblem = nil
        } catch {
            source.stop()
            closeMeeting()  // close the hub meeting we opened, if any
            phase = .failed(error.localizedDescription)
        }
    }

    func pause() {
        guard phase.isCapturing, let id = meetingID else { return }
        source.stop()  // the microphone is off before anything else happens
        phase = .paused
        enqueueSegments(mixer.drain(), sessionID: id)
        enqueue(.pause, sessionID: id)
        Task { await sendPending() }
    }

    func resume() {
        guard phase == .paused, let id = meetingID else { return }
        enqueue(.resume, sessionID: id)  // the hub resumes before the new audio arrives
        mixer = MeetingMixer(segmentSeconds: segmentSeconds)
        do {
            try startSource()
            phase = .recording
        } catch {
            source.stop()
            closeMeeting()  // the meeting cannot go on: close it so the hub saves what it has
            phase = .failed(error.localizedDescription)
        }
        Task { await sendPending() }
    }

    func stop() {
        guard let id = meetingID, phase.isCapturing || phase == .paused else { return }
        source.stop()
        phase = .finishing
        enqueueSegments(mixer.drain(), sessionID: id)
        closeMeeting()
        Task { await sendPending() }
    }

    /// Cuts settled audio into segments and sends what is pending. Call about once a second.
    func tick() async {
        if phase.isCapturing, let id = meetingID {
            enqueueSegments(mixer.segments(now: clock()), sessionID: id)
        }
        await sendPending()
    }

    /// The listener's clock, so the elapsed time uses the same time base as `startedAt`.
    func now() -> Double { clock() }
}

// MARK: - Sending

extension MeetingListener {
    /// Sends outbox items in order until it is empty or the hub is unreachable.
    func sendPending() async {
        guard !sending else { return }
        sending = true
        defer {
            sending = false
            refreshCounts()
            if phase == .finishing, pendingItems == 0 { phase = .idle }
        }
        while let item = try? outbox.head() {
            let outcome = await hub.send(item, deviceID: deviceID)
            if let reason = reasonToWait(outcome) {
                lastHubProblem = reason
                return
            }
            do {
                try settle(item, outcome)
            } catch {
                // The hub answered but the file could not be moved: go on with the next item. The
                // file stays on this Mac and is sent again after a relaunch, which the hub expects.
                outbox.pass(item)
                lastHubProblem = error.localizedDescription
            }
            pendingItems = outbox.count
        }
    }

    /// Why the item must be sent again later, or nil when the hub's answer settles it. A denied
    /// request may be a passing network or address problem, so it waits a while before it counts.
    private func reasonToWait(_ outcome: MeetingHubOutcome) -> String? {
        switch outcome {
        case let .retry(reason):
            deniedSince = nil
            return reason
        case let .denied(code):
            let since = deniedSince ?? clock()
            deniedSince = since
            return clock() - since < Self.deniedPatience ? "The hub denied the request (\(code))." : nil
        default:
            deniedSince = nil
            return nil
        }
    }

    private func refreshCounts() {
        pendingItems = outbox.count
        keptMeetings = outbox.keptMeetings()
        incompleteMeetings = outbox.incompleteMeetings()
        keptBytes = outbox.keptBytes
        droppedMeetings = outbox.droppedMeetings
        unreadableItems = outbox.unreadableItems
    }

    /// Moves an item the hub answered out of the queue. Sent or refused audio stays on this Mac
    /// until the hub saves the meeting's transcript.
    private func settle(_ item: MeetingOutboxItem, _ outcome: MeetingHubOutcome) throws {
        switch outcome {
        case .acknowledged:
            try dequeue(item)
            lastHubProblem = nil
        case .finalized:
            try outbox.acknowledge(item)
            try outbox.release(sessionID: item.sessionID)
            lastHubProblem = nil
        case let .finalizedIncomplete(missing):
            try outbox.markIncomplete(sessionID: item.sessionID)
            try outbox.acknowledge(item)
            let count = missing > 0 ? " (\(missing) part(s) missing)" : ""
            lastHubProblem = "The hub saved the transcript without all audio\(count)."
        case let .rejected(code), let .denied(code):
            // Only this item is lost to the hub, so a running meeting goes on.
            try dequeue(item)
            refusedItems += 1
            lastHubProblem = item.kind == .segment
                ? "The hub did not take a part of the meeting audio (\(code)); it is kept on this Mac."
                : "The hub did not accept \(item.kind.rawValue) for the meeting (\(code))."
        case let .refused(code):
            try dequeue(item)
            refusedItems += 1
            lastHubProblem = item.kind == .segment
                ? "The hub refused buffered meeting audio (\(code)); it is kept on this Mac."
                : "The hub did not accept \(item.kind.rawValue) for the meeting (\(code))."
            if item.sessionID == meetingID, phase.isCapturing, item.kind == .segment {
                // The meeting was paused or stopped on the hub: stop capturing here and close it.
                source.stop()
                enqueueSegments(mixer.drain(), sessionID: item.sessionID)
                closeMeeting()
                phase = .failed("The meeting is no longer recording on the hub.")
            }
        case .retry:
            break
        }
    }
}

// MARK: - Internals

extension MeetingListener {
    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private func startSource() throws {
        let mixer = self.mixer
        captureRun += 1
        let run = captureRun
        captureProblem = nil
        try source.start({ samples, channels, sampleRate, hostTime, input in
            mixer.add(samples: samples, channels: channels, sampleRate: sampleRate, hostTime: hostTime, from: input)
        }, onEvent: { [weak self] event in
            Task { @MainActor in self?.handle(event, run: run) }
        })
    }

    private func handle(_ event: MeetingAudioEvent, run: Int) {
        guard run == captureRun, phase.isCapturing else { return }
        switch event {
        case let .systemAudio(problem):
            captureProblem = problem
        case .microphoneInterrupted:
            guard phase == .recording else { return }  // already being started again
            phase = .recovering
            Task { await recoverMicrophone(run: run) }
        }
    }

    /// Starts the microphone again in the same meeting, or closes the meeting when it stays away.
    /// A pause or stop meanwhile wins: nothing is started after it.
    private func recoverMicrophone(run: Int) async {
        var problem = "The microphone stopped."
        for delay in recoveryDelays {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard run == captureRun, phase == .recovering else { return }
            do {
                try source.restart()
                phase = .recording
                return
            } catch {
                problem = "The microphone stopped and could not be started again. \(error.localizedDescription)"
            }
        }
        guard let id = meetingID else { return }
        source.stop()
        enqueueSegments(mixer.drain(), sessionID: id)
        closeMeeting()
        phase = .failed(problem)
        await sendPending()
    }

    private func enqueueSegments(_ segments: [[Int16]], sessionID: String) {
        for segment in segments {
            do {
                try outbox.enqueue(sessionID: sessionID, kind: .segment, seq: nextSeq, wav: MeetingWAV.encode(segment))
            } catch {
                lastHubProblem = error.localizedDescription
            }
            nextSeq += 1  // a segment that could not be kept is a gap the hub reports
        }
        pendingItems = outbox.count
    }

    /// Takes an answered item out of the queue; a segment is kept on this Mac, not deleted.
    private func dequeue(_ item: MeetingOutboxItem) throws {
        if item.kind == .segment {
            try outbox.retain(item)
        } else {
            try outbox.acknowledge(item)
        }
    }

    /// Queues the stop for the open meeting and forgets it as open.
    private func closeMeeting() {
        let current = meetingID
        guard let id = current ?? outbox.openMeeting else { return }
        meetingID = nil
        startedAt = nil
        // The stop carries the meeting's last segment number, so the hub reports audio lost before it
        // as missing instead of calling the transcript complete. Forget the meeting as open only once its stop is
        // safely queued; otherwise the next launch closes it.
        let lastSeq = id == current ? (nextSeq > 1 ? nextSeq - 1 : nil) : outbox.lastSeq(sessionID: id)
        if enqueue(.stop, sessionID: id, seq: lastSeq) { try? outbox.setOpenMeeting(nil) }
    }

    @discardableResult
    private func enqueue(_ kind: MeetingOutboxItem.Kind, sessionID: String, seq: Int? = nil) -> Bool {
        defer { pendingItems = outbox.count }
        do {
            try outbox.enqueue(sessionID: sessionID, kind: kind, seq: seq)
            return true
        } catch {
            lastHubProblem = error.localizedDescription
            return false
        }
    }

    /// After a crash or quit mid-meeting, close the meeting left open on the hub, and any queued
    /// meeting that has no stop, so the hub saves its transcript.
    private func closeInterruptedMeeting() {
        let items = (try? outbox.items()) ?? []
        var open: [String] = []
        if let recorded = outbox.openMeeting { open.append(recorded) }
        if let last = items.last, last.kind != .stop, !open.contains(last.sessionID) {
            open.append(last.sessionID)
        }
        var allQueued = true
        for id in open where !items.contains(where: { $0.sessionID == id && $0.kind == .stop }) {
            allQueued = enqueue(.stop, sessionID: id, seq: outbox.lastSeq(sessionID: id)) && allQueued
        }
        if allQueued { try? outbox.setOpenMeeting(nil) }
        if !open.isEmpty || !items.isEmpty { phase = .finishing }
    }
}
