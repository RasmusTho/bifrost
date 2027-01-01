import XCTest
@testable import HeimdalMacObserver

@MainActor
final class MeetingPillModelTests: XCTestCase {
    func testThePillShowsOnlyWhileRecordingOrPaused() {
        for phase: MeetingListenerPhase in [.idle, .needsNotice, .finishing, .failed("x")] {
            let model = MeetingPillModel.make(phase: phase, startedAt: 0, now: 5, pendingItems: 0, hubProblem: nil)
            XCTAssertFalse(model.visible, "\(phase)")
        }
        let recording = MeetingPillModel.make(
            phase: .recording, startedAt: 100, now: 165, pendingItems: 0, hubProblem: nil
        )
        XCTAssertEqual(recording.status, .recording)
        XCTAssertEqual(recording.elapsed, "1:05")
        XCTAssertTrue(recording.canPause && recording.canStop && !recording.canResume)

        let paused = MeetingPillModel.make(phase: .paused, startedAt: 0, now: 3_725, pendingItems: 0, hubProblem: nil)
        XCTAssertEqual(paused.status, .paused)
        XCTAssertEqual(paused.elapsed, "1:02:05")
        XCTAssertTrue(paused.canResume && paused.canStop && !paused.canPause)

        let offline = MeetingPillModel.make(
            phase: .recording, startedAt: 0, now: 1, pendingItems: 3, hubProblem: "offline"
        )
        XCTAssertEqual(offline.status, .recording)
        let recovering = MeetingPillModel.make(
            phase: .recovering, startedAt: 0, now: 1, pendingItems: 0, hubProblem: nil
        )
        XCTAssertTrue(recovering.visible)
        XCTAssertEqual(recovering.status, .recovering, "a stopped microphone never reads as recording")
        XCTAssertTrue(recovering.canStop)
        XCTAssertTrue(MeetingPillModel.make(
            phase: .recording, startedAt: 0, now: 1, pendingItems: 0, hubProblem: nil, captureProblem: "mic only"
        ).microphoneOnly)
        XCTAssertTrue(offline.buffering && offline.canPause)
        let pausedOffline = MeetingPillModel.make(
            phase: .paused, startedAt: 0, now: 1, pendingItems: 3, hubProblem: "offline"
        )
        XCTAssertEqual(pausedOffline.status, .paused, "a paused meeting never reads as recording")
        XCTAssertTrue(pausedOffline.buffering && pausedOffline.canResume)
    }

    func testThePillFollowsTheListenersEffectiveState() async throws {
        let hub = AcceptingMeetingHub()
        let source = SilentMeetingSource()
        var clock = 10.0
        let (listener, directory) = try makeTestListener(hub: hub, source: source) { clock }
        defer { try? FileManager.default.removeItem(at: directory) }
        func model() -> MeetingPillModel {
            MeetingPillModel.make(
                phase: listener.phase, startedAt: listener.startedAt, now: listener.now(),
                pendingItems: listener.pendingItems, hubProblem: listener.lastHubProblem
            )
        }

        XCTAssertFalse(model().visible)
        await listener.start()
        clock = 70
        XCTAssertEqual(model().status, .recording)
        XCTAssertEqual(model().elapsed, "1:00")

        listener.pause()  // the pill's pause button
        XCTAssertFalse(source.running)
        XCTAssertEqual(model().status, .paused)
        listener.resume()  // the pill's resume button
        XCTAssertTrue(source.running)
        XCTAssertEqual(model().status, .recording)
        listener.stop()  // the pill's stop button
        XCTAssertFalse(source.running, "stop from the pill ends capture at once")
        XCTAssertFalse(model().visible)
        XCTAssertNil(listener.startedAt)
    }
}
