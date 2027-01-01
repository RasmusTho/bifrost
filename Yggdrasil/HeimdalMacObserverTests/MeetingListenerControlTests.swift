import Foundation
import XCTest
@testable import HeimdalMacObserver

@MainActor
private final class FakeHub: MeetingHubAPI {
    var acknowledged = false
    var reachable = true
    var started: [String] = []
    var sent: [MeetingOutboxItem] = []
    var refuseSegments = false
    var answers: [MeetingOutboxItem.Kind: MeetingHubOutcome] = [:]

    func notice(deviceID: String) async throws -> MeetingNotice {
        guard reachable else { throw URLError(.notConnectedToInternet) }
        return MeetingNotice(texts: ["sv": .init(text: "Notis", sha256: "abc")], acknowledged: acknowledged)
    }

    func acknowledge(deviceID: String, language: String, sha256: String) async throws {
        guard reachable else { throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(sha256, "abc")
        acknowledged = true
    }

    func start(deviceID: String, source: String, title: String) async throws -> String {
        guard reachable else { throw URLError(.notConnectedToInternet) }
        await Task.yield()  // a real suspension, as a network call has
        started.append(source)
        return "meeting-\(started.count)"
    }

    func send(_ item: MeetingOutboxItem, deviceID: String) async -> MeetingHubOutcome {
        guard reachable else { return .retry("offline") }
        if refuseSegments { return .refused(code: "meeting_not_active") }
        sent.append(item)
        if let answer = answers[item.kind] { return answer }
        return item.kind == .stop ? .finalized : .acknowledged
    }
}

private final class FakeSource: MeetingAudioSource, @unchecked Sendable {
    var running = false
    var starts = 0
    var failingStarts: Set<Int> = []
    var restarts = 0
    var failingRestarts = 0
    private var handler: MeetingAudioHandler?
    private(set) var onEvent: (@Sendable (MeetingAudioEvent) -> Void)?

    func start(_ handler: @escaping MeetingAudioHandler, onEvent: @escaping @Sendable (MeetingAudioEvent) -> Void)
        throws {
        starts += 1
        if failingStarts.contains(starts) { throw URLError(.cannotOpenFile) }
        running = true
        self.handler = handler
        self.onEvent = onEvent
    }

    func restart() throws {
        restarts += 1
        if restarts <= failingRestarts { throw URLError(.cannotOpenFile) }
        running = true
    }

    /// The microphone stops without anyone asking, as when AirPods connect.
    func die() {
        running = false
        onEvent?(.microphoneInterrupted)
    }

    func stop() {
        running = false
        handler = nil
    }

    func speak(seconds: Double, at time: Double) {
        handler?([Float](repeating: 0.2, count: Int(seconds * 16_000)), 1, 16_000, time, .microphone)
    }
}

@MainActor
final class MeetingListenerControlTests: XCTestCase {
    private var directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("meeting-listener-\(UUID().uuidString)")
    private var now = 0.0

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeListener(_ hub: FakeHub, _ source: FakeSource) throws -> MeetingListener {
        MeetingListener(
            deviceID: "mac-1", hub: hub, source: source,
            outbox: try MeetingOutbox(directory: directory), segmentSeconds: 1, recoveryDelays: [0, 0, 0],
            clock: { [unowned self] in now }
        )
    }

    func testNothingIsCapturedBeforeTheNoticeIsAcknowledged() async throws {
        let hub = FakeHub()
        let source = FakeSource()
        let listener = try makeListener(hub, source)
        await listener.start()
        XCTAssertEqual(listener.phase, .needsNotice)
        XCTAssertEqual(source.starts, 0)
        XCTAssertTrue(hub.started.isEmpty)

        await listener.acknowledge(language: "sv")
        XCTAssertEqual(listener.phase, .idle)
        await listener.start(source: "teams")
        XCTAssertEqual(listener.phase, .recording)
        XCTAssertTrue(source.running)
        XCTAssertEqual(hub.started, ["teams"])
    }

    func testPauseAndStopEndCaptureWhileTheHubIsUnreachable() async throws {
        let hub = FakeHub()
        hub.acknowledged = true
        let source = FakeSource()
        let listener = try makeListener(hub, source)
        await listener.start()
        source.speak(seconds: 2.5, at: 0)
        now = 4
        hub.reachable = false
        await listener.tick()

        listener.pause()
        XCTAssertFalse(source.running, "pause turns the microphone off at once")
        XCTAssertEqual(listener.phase, .paused)
        listener.resume()
        XCTAssertTrue(source.running)
        listener.stop()
        XCTAssertFalse(source.running, "stop turns the microphone off at once")
        XCTAssertEqual(listener.phase, .finishing)

        let queued = try MeetingOutbox(directory: directory).items().map(\.kind)
        XCTAssertEqual(queued, [.segment, .segment, .segment, .pause, .resume, .stop],
                       "controls wait behind the audio captured before them")

        hub.reachable = true
        await listener.sendPending()
        XCTAssertEqual(hub.sent.map(\.kind), queued)
        XCTAssertEqual(hub.sent.compactMap(\.seq), [1, 2, 3, 3], "the stop carries the last segment number")
        XCTAssertEqual(listener.phase, .idle)
        XCTAssertTrue(listener.keptMeetings.isEmpty, "a saved transcript releases the kept audio")
    }

    func testAMeetingStoppedOnTheHubStopsCaptureHere() async throws {
        let hub = FakeHub()
        hub.acknowledged = true
        hub.refuseSegments = true
        let source = FakeSource()
        let listener = try makeListener(hub, source)
        await listener.start()
        source.speak(seconds: 1.5, at: 0)
        now = 3
        await listener.tick()
        XCTAssertFalse(source.running)
        if case .failed = listener.phase {} else { XCTFail("expected failed, got \(listener.phase)") }
        XCTAssertEqual(listener.keptMeetings, ["meeting-1"], "refused audio is kept on this Mac, not deleted")
        XCTAssertTrue(try MeetingOutbox(directory: directory).items().isEmpty)
        XCTAssertNil(try MeetingOutbox(directory: directory).openMeeting, "the meeting was closed")
    }

    func testAMeetingOpenAtACrashIsStoppedOnLaunchEvenWithAnEmptyQueue() async throws {
        let hub = FakeHub()
        hub.acknowledged = true
        let first = try makeListener(hub, FakeSource())
        await first.start()
        XCTAssertEqual(try MeetingOutbox(directory: directory).openMeeting, "meeting-1")
        XCTAssertTrue(try MeetingOutbox(directory: directory).items().isEmpty)
        // The app quits without stopping; the next launch closes the meeting on the hub.
        let relaunched = try makeListener(hub, FakeSource())
        XCTAssertEqual(relaunched.phase, .finishing)
        await relaunched.sendPending()
        XCTAssertEqual(hub.sent.map(\.kind), [.stop])
        XCTAssertEqual(hub.sent.first?.sessionID, "meeting-1")
        XCTAssertEqual(relaunched.phase, .idle)
    }

    func testADoubleTapOnStartOpensOneMeeting() async throws {
        let hub = FakeHub()
        hub.acknowledged = true
        let listener = try makeListener(hub, FakeSource())
        async let first: Void = listener.start()
        async let second: Void = listener.start()
        _ = await (first, second)
        XCTAssertEqual(hub.started.count, 1)
        XCTAssertEqual(listener.meetingID, "meeting-1")
    }

    func testAFailedResumeClosesTheMeetingInsteadOfLeavingItOpen() async throws {
        let hub = FakeHub()
        hub.acknowledged = true
        let source = FakeSource()
        source.failingStarts = [2]
        let listener = try makeListener(hub, source)
        await listener.start()
        listener.pause()
        listener.resume()
        if case .failed = listener.phase {} else { XCTFail("expected failed, got \(listener.phase)") }
        XCTAssertNil(listener.meetingID)
        XCTAssertEqual(try MeetingOutbox(directory: directory).items().map(\.kind), [.pause, .resume, .stop])
        XCTAssertNil(try MeetingOutbox(directory: directory).openMeeting)
        await listener.start()
        XCTAssertEqual(hub.started.count, 2, "a new meeting can start once the old one is closed")
    }

}

// MARK: - Capture that stops, and answers that keep audio here

extension MeetingListenerControlTests {
    /// Lets the listener's own tasks run until `condition` holds.
    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(condition())
    }

    private func recordingListener(_ hub: FakeHub, _ source: FakeSource) async throws -> MeetingListener {
        hub.acknowledged = true
        let listener = try makeListener(hub, source)
        await listener.start()
        XCTAssertEqual(listener.phase, .recording)
        return listener
    }

    func testAMicrophoneThatStopsIsStartedAgainInTheSameMeeting() async throws {
        let hub = FakeHub()
        let source = FakeSource()
        source.failingRestarts = 2
        let listener = try await recordingListener(hub, source)
        source.speak(seconds: 1, at: 0)
        source.die()
        try await wait { listener.phase == .recording && source.restarts == 3 }
        XCTAssertEqual(listener.meetingID, "meeting-1")
        source.speak(seconds: 1, at: 2)
        now = 5
        await listener.tick()
        XCTAssertEqual(hub.started.count, 1)
        XCTAssertEqual(hub.sent.compactMap(\.seq), [1, 2, 3, 4], "later audio follows in the same timeline")
        XCTAssertFalse(hub.sent.contains { $0.kind == .stop })
    }

    func testCaptureThatDiesStopsTheMeeting() async throws {
        let hub = FakeHub()
        let source = FakeSource()
        source.failingRestarts = .max
        let listener = try await recordingListener(hub, source)
        source.speak(seconds: 0.5, at: 0)
        source.die()
        try await wait { if case .failed = listener.phase { true } else { false } }
        try await wait { hub.sent.last?.kind == .stop }
        XCTAssertFalse(source.running)
        XCTAssertNil(listener.meetingID)
        XCTAssertEqual(source.restarts, 3)
        XCTAssertEqual(hub.sent.map(\.kind), [.segment, .stop], "what was captured reaches the hub first")
        XCTAssertNil(try MeetingOutbox(directory: directory).openMeeting)
    }

    func testAPauseWhileTheMicrophoneIsAwayKeepsItOff() async throws {
        let hub = FakeHub()
        let source = FakeSource()
        let listener = try await recordingListener(hub, source)
        source.die()
        try await wait { listener.phase == .recovering || source.restarts > 0 }
        listener.pause()
        XCTAssertEqual(listener.phase, .paused)
        let restarts = source.restarts
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(source.running)
        XCTAssertEqual(source.restarts, restarts, "nothing starts the microphone after a pause")
        XCTAssertEqual(listener.phase, .paused)
    }

    func testMissingSystemAudioIsShownAndTheMeetingGoesOn() async throws {
        let source = FakeSource()
        let listener = try await recordingListener(FakeHub(), source)
        source.onEvent?(.systemAudio(problem: "Only your microphone is recorded."))
        try await wait { listener.captureProblem != nil }
        XCTAssertEqual(listener.phase, .recording)
        source.onEvent?(.systemAudio(problem: nil))
        try await wait { listener.captureProblem == nil }
    }

    func testAnIncompleteTranscriptKeepsTheAudio() async throws {
        let hub = FakeHub()
        hub.answers[.stop] = .finalizedIncomplete(missing: 1)
        let source = FakeSource()
        let listener = try await recordingListener(hub, source)
        source.speak(seconds: 1.5, at: 0)
        listener.stop()
        await listener.sendPending()
        try await wait { listener.phase == .idle }
        XCTAssertEqual(listener.keptMeetings, ["meeting-1"], "the audio here may be the only copy")
        XCTAssertEqual(listener.incompleteMeetings, ["meeting-1"])
        XCTAssertGreaterThan(listener.keptBytes, 0)
        XCTAssertNotNil(listener.lastHubProblem)
        XCTAssertEqual(try makeListener(hub, FakeSource()).incompleteMeetings, ["meeting-1"], "shown after a relaunch")
    }

    func testAPermanentErrorDoesNotBlockTheQueue() async throws {
        let hub = FakeHub()
        hub.answers[.segment] = .rejected(code: "http_413")
        let source = FakeSource()
        let listener = try await recordingListener(hub, source)
        source.speak(seconds: 2.5, at: 0)
        now = 4
        await listener.tick()
        XCTAssertEqual(listener.phase, .recording, "one refused part does not end the meeting")
        XCTAssertEqual(listener.refusedItems, 3)
        XCTAssertEqual(listener.keptMeetings, ["meeting-1"])
        XCTAssertNotNil(listener.lastHubProblem)

        // A file that cannot be read is set aside too.
        hub.reachable = false
        source.speak(seconds: 1, at: 4)
        now = 6
        await listener.tick()
        let queued = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".json") }
        for name in queued { try Data("broken".utf8).write(to: directory.appendingPathComponent(name)) }
        hub.reachable = true
        listener.stop()
        await listener.sendPending()
        try await wait { listener.phase == .idle }
        XCTAssertEqual(hub.sent.last?.kind, .stop)
        XCTAssertEqual(listener.unreadableItems, queued.count)
        XCTAssertGreaterThan(listener.unreadableItems, 0)
    }

    func testADenialWaitsBeforeItemsAreSetAside() async throws {
        let hub = FakeHub()
        hub.answers[.segment] = .denied(code: "http_403")
        let source = FakeSource()
        let listener = try await recordingListener(hub, source)
        source.speak(seconds: 1, at: 0)
        now = 2.5
        await listener.tick()
        XCTAssertEqual(listener.pendingItems, 1, "a passing network problem costs no audio")
        now = 2.5 + MeetingListener.deniedPatience
        source.speak(seconds: 1, at: now - 1)
        listener.pause()
        await listener.sendPending()
        try await wait { listener.pendingItems == 0 }
        XCTAssertEqual(listener.keptMeetings, ["meeting-1"])
        XCTAssertEqual(hub.sent.last?.kind, .pause)
    }

    func testTheStopAfterACrashNamesTheLastSegment() async throws {
        let outbox = try MeetingOutbox(directory: directory)
        try outbox.setOpenMeeting("m-old")
        try outbox.retain(outbox.enqueue(sessionID: "m-old", kind: .segment, seq: 6, wav: Data([1])))
        try outbox.enqueue(sessionID: "m-old", kind: .segment, seq: 7, wav: Data([1]))
        _ = try makeListener(FakeHub(), FakeSource())
        let stop = try XCTUnwrap(MeetingOutbox(directory: directory).items().last)
        XCTAssertEqual(stop.kind, .stop)
        XCTAssertEqual(stop.seq, 7, "so a lost last part is reported as missing, not as complete")
    }

    func testAnInterruptedMeetingIsClosedOnLaunch() async throws {
        let outbox = try MeetingOutbox(directory: directory)
        try outbox.enqueue(sessionID: "m-old", kind: .segment, seq: 1, wav: Data([1]))
        let listener = try makeListener(FakeHub(), FakeSource())
        XCTAssertEqual(listener.phase, .finishing)
        XCTAssertEqual(try MeetingOutbox(directory: directory).items().last?.kind, .stop)
    }
}
