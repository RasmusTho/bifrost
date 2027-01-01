import Foundation
@testable import HeimdalMacObserver

/// An acknowledged hub that takes everything, for listener-driven tests.
@MainActor
final class AcceptingMeetingHub: MeetingHubAPI {
    var acknowledged = true
    var started: [(source: String, title: String)] = []

    func notice(deviceID: String) async throws -> MeetingNotice {
        MeetingNotice(texts: ["sv": .init(text: "Notis", sha256: "abc")], acknowledged: acknowledged)
    }

    func acknowledge(deviceID: String, language: String, sha256: String) async throws {
        acknowledged = true
    }

    func start(deviceID: String, source: String, title: String) async throws -> String {
        started.append((source, title))
        return "meeting-\(started.count)"
    }

    func send(_ item: MeetingOutboxItem, deviceID: String) async -> MeetingHubOutcome {
        item.kind == .stop ? .finalized : .acknowledged
    }
}

final class SilentMeetingSource: MeetingAudioSource, @unchecked Sendable {
    private(set) var running = false

    func start(_ handler: @escaping MeetingAudioHandler, onEvent: @escaping @Sendable (MeetingAudioEvent) -> Void)
        throws { running = true }
    func restart() throws {}
    func stop() { running = false }
}

@MainActor
func makeTestListener(hub: AcceptingMeetingHub, source: SilentMeetingSource, now: @escaping () -> Double = { 0 })
    throws -> (MeetingListener, URL) {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-\(UUID().uuidString)")
    let listener = MeetingListener(
        deviceID: "mac-1", hub: hub, source: source,
        outbox: try MeetingOutbox(directory: directory), segmentSeconds: 1, clock: now
    )
    return (listener, directory)
}
