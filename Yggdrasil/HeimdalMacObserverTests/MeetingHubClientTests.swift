import Foundation
import XCTest
@testable import HeimdalMacObserver

/// Answers every request with a fixed status and body, and records what was asked.
private final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var status = 200
    nonisolated(unsafe) static var body = "{}"
    nonisolated(unsafe) static var urls: [URL] = []

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil, headerFields: nil)
        else { return }
        Self.urls.append(url)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class MeetingHubClientTests: XCTestCase {
    private func outcome(
        _ kind: MeetingOutboxItem.Kind = .segment, status: Int = 200, body: String = "{}"
    ) async throws -> MeetingHubOutcome {
        StubProtocol.status = status
        StubProtocol.body = body
        StubProtocol.urls = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubProtocol.self]
        let hub = try MeetingHubClient(
            baseURL: XCTUnwrap(URL(string: "http://127.0.0.1:9")), apiKey: nil,
            session: URLSession(configuration: configuration)
        )
        let item = MeetingOutboxItem(ordinal: 1, sessionID: "m1", kind: kind, seq: 4, wav: Data([1]))
        return await hub.send(item, deviceID: "mac 1")
    }

    func testASegmentCarriesItsNumberAndDevice() async throws {
        let result = try await outcome()
        XCTAssertEqual(result, .acknowledged)
        let url = try XCTUnwrap(StubProtocol.urls.first)
        XCTAssertEqual(url.path, "/api/heimdal/meeting/device/m1/audio")
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "seq" }?.value, "4")
        XCTAssertEqual(query.first { $0.name == "device_id" }?.value, "mac 1")
    }

    func testStatusesMapToWhatHappensToTheItem() async throws {
        let expected: [Int: MeetingHubOutcome] = [
            400: .rejected(code: "http_400"), 413: .rejected(code: "http_413"), 422: .rejected(code: "http_422"),
            401: .denied(code: "http_401"), 403: .denied(code: "http_403"), 404: .denied(code: "http_404"),
            409: .refused(code: "http_409")
        ]
        for (status, wanted) in expected {
            let result = try await outcome(status: status)
            XCTAssertEqual(result, wanted, "HTTP \(status)")
        }
        for status in [408, 429, 500, 502, 503] {
            guard case .retry = try await outcome(status: status) else {
                XCTFail("HTTP \(status) must be tried again")
                continue
            }
        }
    }

    func testAStopTheHubIsStillWorkingOnIsSentAgain() async throws {
        let busy = #"{"detail": {"error": "meeting_still_processing"}}"#
        guard case .retry = try await outcome(.stop, status: 409, body: busy) else {
            return XCTFail("the meeting would never be closed on the hub")
        }
        let gone = try await outcome(.stop, status: 409, body: #"{"detail": {"error": "meeting_not_active"}}"#)
        XCTAssertEqual(gone, .refused(code: "meeting_not_active"))
    }

    func testOnlyACompleteReceiptReleasesTheAudio() async throws {
        func stop(_ finalization: String) async throws -> MeetingHubOutcome {
            try await outcome(.stop, body: #"{"capture": {"finalization": \#(finalization)}}"#)
        }
        let unsaved = try await stop("null")
        XCTAssertEqual(unsaved, .acknowledged)
        let complete = try await stop(
            #"{"status": "finalized", "receipt": {"completeness": "complete", "missing_seqs": []}}"#
        )
        XCTAssertEqual(complete, .finalized)
        let partial = try await stop(
            #"{"status": "finalized", "receipt": {"completeness": "needs_attention", "missing_seqs": [2, 5]}}"#
        )
        XCTAssertEqual(partial, .finalizedIncomplete(missing: 2))
        let unknown = try await stop(#"{"status": "finalized"}"#)
        XCTAssertEqual(unknown, .finalizedIncomplete(missing: 0), "an unreadable receipt never deletes audio")
    }
}
