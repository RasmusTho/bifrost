import XCTest
@testable import HeimdalMacObserver

@MainActor
final class MeetingHubRedirectTests: XCTestCase {
    func testARedirectedSegmentIsNotForwarded() async throws {
        let server = try ScreenAPIRedirectServer()
        try await server.start()
        defer { server.stop() }
        let port = try XCTUnwrap(server.port?.rawValue)
        let hub = try MeetingHubClient(baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)")), apiKey: nil)
        let audio = Data("sensitive-meeting-audio".utf8)
        let item = MeetingOutboxItem(ordinal: 1, sessionID: "meeting-1", kind: .segment, seq: 0, wav: audio)

        let outcome = await hub.send(item, deviceID: "owner-mac")

        guard case .retry = outcome else {
            return XCTFail("a redirect must not count as delivered; got \(outcome)")
        }
        XCTAssertEqual(server.recordedRequests.count, 1, "the redirect was not followed")
    }
}
