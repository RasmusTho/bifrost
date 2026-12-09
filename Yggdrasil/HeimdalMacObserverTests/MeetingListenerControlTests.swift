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
        started.append(source)
        return "meeting-\(started.count)"
    }

    func send(_ item: MeetingOutboxItem, deviceID: String) async -> MeetingHubOutcome {
        guard reachable else { return .retry("offline") }
        if refuseSegments, item.kind == .segment { return .refused(code: "capture_not_recording") }
        sent.append(item)
        return item.kind == .stop ? .finalized : .acknowledged
    }
}

private final class FakeSource: MeetingAudioSource, @unchecked Sendable {
    var running = false
    var starts = 0
    private var handler: (@Sendable ([Float], Int, Double, Double) -> Void)?

    func start(_ handler: @escaping @Sendable ([Float], Int, Double, Double) -> Void) throws {
        running = true
        starts += 1
        self.handler = handler
    }

    func stop() {
        running = false
        handler = nil
    }

    func speak(seconds: Double, at time: Double) {
        handler?([Float](repeating: 0.2, count: Int(seconds * 16_000)), 1, 16_000, time)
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
            outbox: try MeetingOutbox(directory: directory), segmentSeconds: 1,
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
        XCTAssertEqual(hub.sent.compactMap(\.seq), [1, 2, 3])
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
    }

    func testAnInterruptedMeetingIsClosedOnLaunch() async throws {
        let outbox = try MeetingOutbox(directory: directory)
        try outbox.enqueue(sessionID: "m-old", kind: .segment, seq: 1, wav: Data([1]))
        let listener = try makeListener(FakeHub(), FakeSource())
        XCTAssertEqual(listener.phase, .finishing)
        XCTAssertEqual(try MeetingOutbox(directory: directory).items().last?.kind, .stop)
    }
}
