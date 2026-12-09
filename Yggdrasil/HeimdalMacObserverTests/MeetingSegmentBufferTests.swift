import Foundation
import XCTest
@testable import HeimdalMacObserver

final class MeetingSegmentBufferTests: XCTestCase {
    private func makeDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("meeting-outbox-\(UUID().uuidString)")
    }

    func testItemsSurviveARestartAndLeaveOnlyWhenAcknowledgedInOrder() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = try MeetingOutbox(directory: directory)
        try first.enqueue(sessionID: "m1", kind: .segment, seq: 1, wav: Data([1]))
        try first.enqueue(sessionID: "m1", kind: .segment, seq: 2, wav: Data([2]))
        try first.enqueue(sessionID: "m1", kind: .pause)

        let reopened = try MeetingOutbox(directory: directory)
        XCTAssertEqual(try reopened.items().map(\.kind), [.segment, .segment, .pause])
        let head = try XCTUnwrap(reopened.head())
        XCTAssertEqual(head.seq, 1)
        XCTAssertEqual(try reopened.head()?.seq, 1, "an unacknowledged item is retried, not skipped")
        try reopened.acknowledge(head)
        XCTAssertEqual(try reopened.head()?.seq, 2)
        try reopened.enqueue(sessionID: "m1", kind: .stop)
        XCTAssertEqual(try reopened.items().last?.kind, .stop, "new items go after the reopened ones")
    }

    func testSentSegmentsAreKeptUntilTheTranscriptIsSaved() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try MeetingOutbox(directory: directory)
        let segment = try outbox.enqueue(sessionID: "m1", kind: .segment, seq: 1, wav: Data([1]))
        try outbox.retain(segment)
        XCTAssertNil(try outbox.head())
        XCTAssertEqual(outbox.keptMeetings(), ["m1"])
        XCTAssertEqual(try MeetingOutbox(directory: directory).keptMeetings(), ["m1"])
        try outbox.release(sessionID: "m1")
        XCTAssertTrue(outbox.keptMeetings().isEmpty)
    }

    func testAFullBufferRefusesAudioButStillTakesTheStop() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try MeetingOutbox(directory: directory, limit: 1)
        try outbox.enqueue(sessionID: "m1", kind: .segment, seq: 1, wav: Data([1]))
        XCTAssertThrowsError(try outbox.enqueue(sessionID: "m1", kind: .segment, seq: 2, wav: Data([2])))
        XCTAssertNoThrow(try outbox.enqueue(sessionID: "m1", kind: .stop))
    }
}
