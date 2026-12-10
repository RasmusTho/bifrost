import Foundation

/// Decides when a Teams meeting starts or stops meeting capture.
///
/// - A Teams meeting starts a capture (source `teams`, the meeting window title as default title)
///   when the listener is idle and auto-start is on; the hub's notice gate still applies, and a
///   start refused for the notice is not retried.
/// - When Teams has not used the microphone for `debounceSeconds`, a capture this policy started
///   is stopped. A capture the user started is never stopped by the policy.
/// - Any stop during a meeting (the pill, the hotkey, the window, or the hub) is respected: no
///   restart until that meeting ends.
struct TeamsAutoStartPolicy {
    enum Decision: Equatable {
        case start(title: String)
        case stop
        case none
    }

    let debounceSeconds: Double
    let retrySeconds: Double
    /// Starts tried per meeting; a start that keeps failing is not retried forever.
    let maxAttempts = 3
    /// How long Teams merely being open keeps a web meeting going without a named meeting window.
    let maxSustainSeconds: Double = 120

    private(set) var inMeeting = false
    private var lastSeenAt: Double?
    private var lastNamedAt: Double?
    private var startedByPolicy = false
    private var attemptedAt: Double?
    private var attempts = 0
    private var wasCapturing = false
    /// The user stopped a capture during a meeting. It holds, across however the meeting is tracked,
    /// until neither Teams nor a browser has used the microphone for `debounceSeconds`.
    private var heldByUser = false
    private var micOffSince: Double?
    /// The policy itself asked for a stop on the previous step: that capture's end is no user stop.
    private var stoppedLastStep = false

    init(debounceSeconds: Double = 10, retrySeconds: Double = 30) {
        self.debounceSeconds = debounceSeconds
        self.retrySeconds = retrySeconds
    }

    mutating func decide(
        signal: TeamsMeetingSignal, phase: MeetingListenerPhase, enabled: Bool, now: Double
    ) -> Decision {
        let capturing = phase == .recording || phase == .paused
        defer { wasCapturing = capturing }

        followMicrophone(signal, now: now)
        let policyStopped = stoppedLastStep
        stoppedLastStep = false
        if wasCapturing, !capturing {
            // Stopped while Teams is in a meeting or still has the microphone: that is the user's
            // stop (unless it was ours), and a capture started later is not ours either.
            if !policyStopped, inMeeting || Self.microphoneInUse(signal) { heldByUser = true }
            startedByPolicy = false
        }
        if let ended = track(signal: signal, capturing: capturing, now: now) {
            stoppedLastStep = ended == .stop
            return ended
        }
        guard inMeeting else { return .none }

        guard signal.inMeeting, enabled, !heldByUser, !capturing, mayAttempt(phase, now: now) else { return .none }
        attemptedAt = now
        attempts += 1
        startedByPolicy = true
        return .start(title: signal.title ?? "")
    }

    /// Each meeting gets a first attempt, even if the listener still shows an earlier failure; a
    /// failed attempt is retried, not too often and not forever.
    private func mayAttempt(_ phase: MeetingListenerPhase, now: Double) -> Bool {
        switch phase {
        case .idle:
            return attemptedAt == nil
        case .failed:
            guard let attempted = attemptedAt else { return true }
            return now - attempted >= retrySeconds && attempts < maxAttempts
        default:
            return false
        }
    }

    /// A user's stop is lifted only once Teams and the browsers have left the microphone alone.
    private mutating func followMicrophone(_ signal: TeamsMeetingSignal, now: Double) {
        if Self.microphoneInUse(signal) {
            micOffSince = nil
            return
        }
        let off = micOffSince ?? now
        micOffSince = off
        if now - off >= debounceSeconds { heldByUser = false }
    }

    private static func microphoneInUse(_ signal: TeamsMeetingSignal) -> Bool {
        signal.micActive || signal.inMeeting || signal.sustains
    }

    /// Follows the meeting; returns the decision when it has just ended.
    private mutating func track(signal: TeamsMeetingSignal, capturing: Bool, now: Double) -> Decision? {
        if signal.inMeeting {
            if !inMeeting { resetMeeting(inMeeting: true) }
            lastSeenAt = now
            lastNamedAt = now
        } else if inMeeting, signal.sustains, let named = lastNamedAt, now - named < maxSustainSeconds {
            lastSeenAt = now
        } else if inMeeting, let seen = lastSeenAt, now - seen >= debounceSeconds {
            let stop = startedByPolicy && capturing
            resetMeeting(inMeeting: false)
            return stop ? .stop : Decision.none
        }
        return nil
    }

    private mutating func resetMeeting(inMeeting: Bool) {
        self.inMeeting = inMeeting
        lastSeenAt = nil
        lastNamedAt = nil
        startedByPolicy = false
        attemptedAt = nil
        attempts = 0
    }
}

/// Runs the policy against the live Teams signal and the meeting listener, about every 2 s.
@MainActor
final class TeamsAutoStarter: ObservableObject {
    static let enabledKey = "HeimdalTeamsAutoStart"
    static let webKey = "HeimdalTeamsAutoStartWeb"

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }
    /// Also watch Teams in a web browser. Off by default: another call in the same browser can be
    /// taken for a Teams meeting, so the owner chooses it knowingly.
    @Published var includeWeb: Bool {
        didSet { defaults.set(includeWeb, forKey: Self.webKey) }
    }

    private let listener: MeetingListener
    private let probe: TeamsMeetingProbe
    private let defaults: UserDefaults
    private var policy = TeamsAutoStartPolicy()
    private var loop: Task<Void, Never>?
    /// The hub meeting the policy started; only that capture is ever stopped by it.
    private var policyMeetingID: String?

    init(
        listener: MeetingListener,
        probe: TeamsMeetingProbe = LiveTeamsMeetingProbe(),
        defaults: UserDefaults = .standard
    ) {
        self.listener = listener
        self.probe = probe
        self.defaults = defaults
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        includeWeb = defaults.bool(forKey: Self.webKey)
    }

    /// One detection step: reads the signal and starts or stops the capture.
    func step() async {
        if policyMeetingID != nil, listener.meetingID != policyMeetingID { policyMeetingID = nil }
        // Off and nothing of ours to stop: Teams is not watched at all.
        guard enabled || policyMeetingID != nil || policy.inMeeting else { return }
        let signal = await probe.sample(includeWeb: includeWeb)
        switch policy.decide(signal: signal, phase: listener.phase, enabled: enabled, now: listener.now()) {
        case let .start(title):
            guard listener.meetingID == nil else { return }
            await listener.start(source: "teams", title: title)
            policyMeetingID = listener.meetingID
        case .stop:
            if let ours = policyMeetingID, listener.meetingID == ours { listener.stop() }
            policyMeetingID = nil
        case .none:
            break
        }
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self {
                await self.step()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }
}
