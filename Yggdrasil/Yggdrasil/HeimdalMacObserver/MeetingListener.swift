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

    let deviceID: String
    private let hub: MeetingHubAPI
    private let source: MeetingAudioSource
    private let outbox: MeetingOutbox
    private let clock: () -> Double
    private let segmentSeconds: Double
    private var mixer: MeetingMixer
    private var nextSeq = 1
    private var sending = false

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
        guard phase == .idle || phase == .needsNotice || isFailed else { return }
        await refreshNotice()
        guard notice?.acknowledged == true else {
            phase = .needsNotice
            return
        }
        do {
            let id = try await hub.start(deviceID: deviceID, source: meetingSource, title: title)
            meetingID = id
            nextSeq = 1
            mixer = MeetingMixer(segmentSeconds: segmentSeconds)
            try startSource()
            phase = .recording
            lastHubProblem = nil
        } catch {
            source.stop()
            if let id = meetingID {
                enqueue(.stop, sessionID: id)  // close the hub meeting we opened
            }
            meetingID = nil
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
            phase = .failed(error.localizedDescription)
        }
        Task { await sendPending() }
    }

    func stop() {
        guard let id = meetingID, phase == .recording || phase == .paused else { return }
        source.stop()
        phase = .finishing
        enqueueSegments(mixer.drain(), sessionID: id)
        enqueue(.stop, sessionID: id)
        meetingID = nil
        Task { await sendPending() }
    }

    /// Cuts settled audio into segments and sends what is pending. Call about once a second.
    func tick() async {
        if phase == .recording, let id = meetingID {
            enqueueSegments(mixer.segments(now: clock()), sessionID: id)
        }
        await sendPending()
    }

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
            switch await hub.send(item, deviceID: deviceID) {
            case .acknowledged:
                if item.kind == .segment {
                    try? outbox.retain(item)  // kept until the hub saves the transcript
                } else {
                    try? outbox.acknowledge(item)
                }
                lastHubProblem = nil
            case .finalized:
                try? outbox.acknowledge(item)
                try? outbox.release(sessionID: item.sessionID)
                lastHubProblem = nil
            case let .refused(code):
                // The hub will never take this item (its meeting is not recording there).
                try? outbox.acknowledge(item)
                refusedItems += 1
                lastHubProblem = "The hub refused buffered meeting audio (\(code))."
                if item.sessionID == meetingID, phase == .recording, item.kind == .segment {
                    // The meeting was paused or stopped on the hub: stop capturing here too.
                    source.stop()
                    phase = .failed("The meeting is no longer recording on the hub.")
                    meetingID = nil
                }
            case let .retry(reason):
                lastHubProblem = reason
                return
            }
            pendingItems = outbox.count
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

    private func enqueue(_ kind: MeetingOutboxItem.Kind, sessionID: String) {
        do {
            try outbox.enqueue(sessionID: sessionID, kind: kind)
        } catch {
            lastHubProblem = error.localizedDescription
        }
        pendingItems = outbox.count
    }

    /// After a crash or quit mid-meeting the outbox may hold a meeting with no stop: close it.
    private func closeInterruptedMeeting() {
        guard let items = try? outbox.items(), let last = items.last, last.kind != .stop else { return }
        enqueue(.stop, sessionID: last.sessionID)
        phase = .finishing
    }
}
