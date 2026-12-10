import XCTest
@testable import HeimdalMacObserver

final class TeamsAutoStartPolicyTests: XCTestCase {
    private let meeting = TeamsMeetingSignal(inMeeting: true, title: "Orion weekly")
    private let start = TeamsAutoStartPolicy.Decision.start(title: "Orion weekly")

    func testAMeetingStartsACaptureAndItsEndStopsItAfterTheDebounce() {
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: .none, phase: .idle, enabled: true, now: 0), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 1), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 3), .none)
        // Teams briefly releases the microphone: no stop inside the debounce.
        XCTAssertEqual(policy.decide(signal: .none, phase: .recording, enabled: true, now: 8), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 9), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .recording, enabled: true, now: 15), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .recording, enabled: true, now: 19), .stop)
        XCTAssertEqual(policy.decide(signal: .none, phase: .finishing, enabled: true, now: 21), .none)
    }

    func testAManualStopIsRespectedUntilTheMeetingEnds() {
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 2), .none)
        // The user stops from the pill; the meeting goes on.
        XCTAssertEqual(policy.decide(signal: meeting, phase: .finishing, enabled: true, now: 4), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 6), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 60), .none)
        // The meeting ends, nothing to stop; the next meeting starts again.
        XCTAssertEqual(policy.decide(signal: .none, phase: .idle, enabled: true, now: 70), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .idle, enabled: true, now: 80), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 90), start)
    }

    func testAUserRestartAfterAManualStopIsNotStoppedByTheMeetingsEnd() {
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 2), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 4), .none)  // stopped
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 6), .none)  // user
        XCTAssertEqual(policy.decide(signal: .none, phase: .recording, enabled: true, now: 7), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .recording, enabled: true, now: 20), .none)
    }

    func testLookingAtChatDuringAWebMeetingNeitherStopsNorStartsACapture() {
        let chat = TeamsMeetingSignal(inMeeting: false, title: nil, sustains: true)
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: chat, phase: .idle, enabled: true, now: 0), .none, "chat starts nothing")
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 1), start)
        XCTAssertEqual(policy.decide(signal: chat, phase: .recording, enabled: true, now: 2), .none)
        XCTAssertEqual(policy.decide(signal: chat, phase: .recording, enabled: true, now: 30), .none, "no split")
        XCTAssertEqual(policy.decide(signal: .none, phase: .recording, enabled: true, now: 35), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .recording, enabled: true, now: 41), .stop)
    }

    func testTeamsMerelyOpenKeepsAMeetingGoingForTwoMinutesAtMost() {
        // Back to back: the Teams meeting ends, the user stays on Calendar and joins another call.
        let chat = TeamsMeetingSignal(inMeeting: false, title: nil, sustains: true)
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 10), .none)
        XCTAssertEqual(policy.decide(signal: chat, phase: .recording, enabled: true, now: 129), .none)
        XCTAssertEqual(policy.decide(signal: chat, phase: .recording, enabled: true, now: 135), .none)
        XCTAssertEqual(policy.decide(signal: chat, phase: .recording, enabled: true, now: 139), .stop)
    }

    func testAManualStopSurvivesTheTwoMinuteCapWhileTeamsStaysOpen() {
        let chat = TeamsMeetingSignal(inMeeting: false, title: nil, sustains: true)
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 2), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 4), .none)  // stopped
        for second in stride(from: 6.0, through: 200, by: 2) {
            XCTAssertEqual(policy.decide(signal: chat, phase: .idle, enabled: true, now: second), .none)
        }
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 202), .none, "no restart")
        // Only once the browser is quiet does the next meeting start again.
        XCTAssertEqual(policy.decide(signal: .none, phase: .idle, enabled: true, now: 220), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .idle, enabled: true, now: 231), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 240), start)
    }

    func testAManualStopHoldsWhileTheMicIsOnInAnUnnamedTab() {
        // The user stops, then reads mail in the same browser window; the meeting keeps the mic.
        let elsewhere = TeamsMeetingSignal(inMeeting: false, title: nil, micActive: true)
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 2), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 4), .none)  // stopped
        for second in stride(from: 6.0, through: 300, by: 2) {
            XCTAssertEqual(policy.decide(signal: elsewhere, phase: .idle, enabled: true, now: second), .none)
        }
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 302), .none, "no restart")
    }

    func testAStopAfterTheTitleTrackedMeetingEndedStillHolds() {
        let elsewhere = TeamsMeetingSignal(inMeeting: false, title: nil, micActive: true)
        // The user started by hand, read mail past the debounce, then stopped there.
        var userStarted = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(userStarted.decide(signal: meeting, phase: .recording, enabled: true, now: 0), .none)
        for second in stride(from: 2.0, through: 14, by: 2) {
            XCTAssertEqual(userStarted.decide(signal: elsewhere, phase: .recording, enabled: true, now: second), .none)
        }
        XCTAssertEqual(userStarted.decide(signal: elsewhere, phase: .idle, enabled: true, now: 16), .none)
        XCTAssertEqual(userStarted.decide(signal: meeting, phase: .idle, enabled: true, now: 20), .none, "no restart")

        // The user stops on the very step the debounce ends the policy's meeting.
        var sameStep = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(sameStep.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(sameStep.decide(signal: meeting, phase: .recording, enabled: true, now: 2), .none)
        XCTAssertEqual(sameStep.decide(signal: elsewhere, phase: .idle, enabled: true, now: 12), .none)
        XCTAssertEqual(sameStep.decide(signal: meeting, phase: .idle, enabled: true, now: 14), .none, "no restart")
    }

    func testThePolicysOwnStopIsNoUserStop() {
        let elsewhere = TeamsMeetingSignal(inMeeting: false, title: nil, micActive: true)
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .recording, enabled: true, now: 2), .none)
        XCTAssertEqual(policy.decide(signal: elsewhere, phase: .recording, enabled: true, now: 12), .stop)
        XCTAssertEqual(policy.decide(signal: elsewhere, phase: .finishing, enabled: true, now: 14), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 20), start)
    }

    func testAFailedMeetingDoesNotBlockTheNextOne() {
        // The listener stays failed until a new start; the next meeting must still start.
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10, retrySeconds: 30)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .failed("x"), enabled: true, now: 2), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .failed("x"), enabled: true, now: 4), .none)
        XCTAssertEqual(policy.decide(signal: .none, phase: .failed("x"), enabled: true, now: 20), .none)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .failed("x"), enabled: true, now: 60), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .failed("x"), enabled: true, now: 62), .none)
    }

    func testAStartThatKeepsFailingIsTriedAtMostThreeTimes() {
        var policy = TeamsAutoStartPolicy(debounceSeconds: 10, retrySeconds: 30)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .failed("x"), enabled: true, now: 30), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .failed("x"), enabled: true, now: 60), start)
        XCTAssertEqual(policy.decide(signal: meeting, phase: .failed("x"), enabled: true, now: 90), .none)
    }

    func testTheSettingDisablesAutoStartAndAUserStartIsNeverStopped() {
        var off = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(off.decide(signal: meeting, phase: .idle, enabled: false, now: 0), .none)
        XCTAssertEqual(off.decide(signal: meeting, phase: .idle, enabled: false, now: 5), .none)

        var userStarted = TeamsAutoStartPolicy(debounceSeconds: 10)
        XCTAssertEqual(userStarted.decide(signal: meeting, phase: .recording, enabled: true, now: 0), .none)
        XCTAssertEqual(userStarted.decide(signal: .none, phase: .recording, enabled: true, now: 1), .none)
        XCTAssertEqual(userStarted.decide(signal: .none, phase: .recording, enabled: true, now: 20), .none)
    }

    func testARefusedNoticeIsNotRetriedAndAHubFailureIsRetriedSlowly() {
        var notice = TeamsAutoStartPolicy(debounceSeconds: 10, retrySeconds: 30)
        XCTAssertEqual(notice.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(notice.decide(signal: meeting, phase: .needsNotice, enabled: true, now: 2), .none)
        XCTAssertEqual(notice.decide(signal: meeting, phase: .needsNotice, enabled: true, now: 100), .none)

        var offline = TeamsAutoStartPolicy(debounceSeconds: 10, retrySeconds: 30)
        XCTAssertEqual(offline.decide(signal: meeting, phase: .idle, enabled: true, now: 0), start)
        XCTAssertEqual(offline.decide(signal: meeting, phase: .failed("offline"), enabled: true, now: 2), .none)
        XCTAssertEqual(
            offline.decide(signal: meeting, phase: .failed("offline"), enabled: true, now: 31),
            start
        )
    }

    @MainActor
    func testTheStarterDrivesTheListenerFromTheProbe() async throws {
        final class Probe: TeamsMeetingProbe {
            var signal = TeamsMeetingSignal.none
            var includedWeb = false
            func sample(includeWeb: Bool) async -> TeamsMeetingSignal {
                includedWeb = includeWeb
                return signal
            }
        }
        let hub = AcceptingMeetingHub()
        let source = SilentMeetingSource()
        var clock = 0.0
        let (listener, directory) = try makeTestListener(hub: hub, source: source) { clock }
        defer { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "teams-\(UUID().uuidString)"))
        let probe = Probe()
        let starter = TeamsAutoStarter(listener: listener, probe: probe, defaults: defaults)
        XCTAssertTrue(starter.enabled, "auto-start is on by default")
        XCTAssertFalse(starter.includeWeb, "Teams in a browser is the owner's choice")

        probe.signal = TeamsMeetingSignal(inMeeting: true, title: "Orion weekly")
        await starter.step()
        XCTAssertFalse(probe.includedWeb)
        XCTAssertEqual(listener.phase, .recording)
        XCTAssertEqual(hub.started.first?.source, "teams")
        XCTAssertEqual(hub.started.first?.title, "Orion weekly")

        starter.includeWeb = true
        XCTAssertTrue(defaults.bool(forKey: TeamsAutoStarter.webKey))
        probe.signal = .none
        clock = 1
        await starter.step()
        XCTAssertTrue(probe.includedWeb)
        clock = 12
        await starter.step()
        XCTAssertFalse(source.running, "the meeting's end stopped the capture")

        starter.enabled = false
        XCTAssertEqual(defaults.object(forKey: TeamsAutoStarter.enabledKey) as? Bool, false)
    }
}
