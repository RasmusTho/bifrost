import Foundation

/// Receives interleaved float samples, channel count, sample rate and host time in seconds.
typealias MeetingAudioHandler = @Sendable (
    _ samples: [Float], _ channels: Int, _ sampleRate: Double, _ hostTime: Double
) -> Void

/// A source of meeting audio: the microphone plus the system output.
protocol MeetingAudioSource: AnyObject {
    /// Starts delivering interleaved float buffers stamped with host time in seconds.
    /// The handler is called on capture threads.
    func start(_ handler: @escaping MeetingAudioHandler) throws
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

    func add(samples: [Float], channels: Int, sampleRate: Double, hostTime: Double) {
        lock.lock()
        defer { lock.unlock() }
        timeline.add(samples: samples, channels: channels, sampleRate: sampleRate, hostTime: hostTime)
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
    case paused
    /// Capture is off; buffered audio is still being sent before the hub closes the meeting.
    case finishing
    case failed(String)

    var isCapturing: Bool { self == .recording }
}

/// Starts, pauses, resumes and stops a meeting captured on this Mac and fed to the hub.
///
/// - Nothing is captured before the hub has this Mac's acknowledgement of the current notice.
/// - Pause and stop turn capture off on the Mac first, whether or not the hub answers; the step is
///   queued behind the audio captured before it and reaches the hub when it is reachable.
/// - `phase` reports the effective capture state: `.recording` only while the source is running.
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

    init(
        deviceID: String,
        hub: MeetingHubAPI,
        source: MeetingAudioSource,
        outbox: MeetingOutbox,
        segmentSeconds: Double = 10,
        clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.deviceID = deviceID
        self.hub = hub
        self.source = source
        self.outbox = outbox
        self.clock = clock
        self.segmentSeconds = segmentSeconds
        mixer = MeetingMixer(segmentSeconds: segmentSeconds)
        pendingItems = outbox.count
        closeInterruptedMeeting()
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
        guard phase == .recording, let id = meetingID else { return }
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
        guard let id = meetingID, phase == .recording || phase == .paused else { return }
        source.stop()
        phase = .finishing
        enqueueSegments(mixer.drain(), sessionID: id)
        closeMeeting()
        Task { await sendPending() }
    }

    /// Cuts settled audio into segments and sends what is pending. Call about once a second.
    func tick() async {
        if phase == .recording, let id = meetingID {
            enqueueSegments(mixer.segments(now: clock()), sessionID: id)
        }
        await sendPending()
    }

    /// The listener's clock, so the elapsed time uses the same time base as `startedAt`.
    func now() -> Double { clock() }

    // MARK: - Sending

    /// Sends outbox items in order until it is empty or the hub is unreachable.
    func sendPending() async {
        guard !sending else { return }
        sending = true
        defer {
            sending = false
            pendingItems = outbox.count
            keptMeetings = outbox.keptMeetings()
            if phase == .finishing, pendingItems == 0 { phase = .idle }
        }
        while let item = try? outbox.head() {
            let outcome = await hub.send(item, deviceID: deviceID)
            if case let .retry(reason) = outcome {
                lastHubProblem = reason
                return
            }
            do {
                try settle(item, outcome)
            } catch {
                // The item could not leave the queue: stop here instead of re-sending it in a loop.
                lastHubProblem = error.localizedDescription
                return
            }
            pendingItems = outbox.count
        }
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
        case let .refused(code):
            try dequeue(item)
            refusedItems += 1
            lastHubProblem = "The hub refused buffered meeting audio (\(code))."
            if item.sessionID == meetingID, phase == .recording, item.kind == .segment {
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

    // MARK: - Internals

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private func startSource() throws {
        let mixer = self.mixer
        try source.start { samples, channels, sampleRate, hostTime in
            mixer.add(samples: samples, channels: channels, sampleRate: sampleRate, hostTime: hostTime)
        }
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
        // The stop carries the last segment number of the meeting being captured here, so the hub
        // reports audio lost before it as missing. Forget the meeting as open only once its stop is
        // safely queued; otherwise the next launch closes it.
        let lastSeq = id == current && nextSeq > 1 ? nextSeq - 1 : nil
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
            allQueued = enqueue(.stop, sessionID: id) && allQueued
        }
        if allQueued { try? outbox.setOpenMeeting(nil) }
        if !open.isEmpty || !items.isEmpty { phase = .finishing }
    }
}
