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

    func testKeptAudioIsBounded() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let audio = Data(repeating: 7, count: 3_000)  // about 4 kB as an item file
        func keep(_ meeting: String, in outbox: MeetingOutbox) throws {
            try outbox.retain(outbox.enqueue(sessionID: meeting, kind: .segment, seq: 1, wav: audio))
        }
        let outbox = try MeetingOutbox(directory: directory, keptByteLimit: 10_000)
        try keep("z-oldest", in: outbox)
        try keep("middle", in: outbox)
        XCTAssertEqual(outbox.keptMeetings(), ["middle", "z-oldest"])
        XCTAssertEqual(outbox.droppedMeetings, 0)
        try keep("a-newest", in: outbox)
        XCTAssertEqual(outbox.keptMeetings(), ["a-newest", "middle"], "the oldest meeting goes, not the first name")
        XCTAssertEqual(outbox.droppedMeetings, 1)
        XCTAssertLessThanOrEqual(outbox.keptBytes, 10_000)
        XCTAssertEqual(
            try MeetingOutbox(directory: directory).keptBytes, outbox.keptBytes, "the size is known after a restart"
        )

        let tight = try MeetingOutbox(directory: directory, keptByteLimit: 100)
        try keep("current", in: tight)
        XCTAssertEqual(tight.keptMeetings(), ["current"], "the meeting being sent is never removed")
    }

    func testAnUnreadableItemIsSetAsideAndDoesNotBlockTheNext() throws {
        let directory = makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let outbox = try MeetingOutbox(directory: directory)
        try outbox.enqueue(sessionID: "m1", kind: .segment, seq: 1, wav: Data([1]))
        try outbox.enqueue(sessionID: "m1", kind: .stop)
        try Data("broken".utf8).write(to: directory.appendingPathComponent("000000000001.json"))
        XCTAssertEqual(try outbox.head()?.kind, .stop)
        XCTAssertEqual(outbox.unreadableItems, 1, "it is moved, not deleted")
        XCTAssertEqual(outbox.count, 1)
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
