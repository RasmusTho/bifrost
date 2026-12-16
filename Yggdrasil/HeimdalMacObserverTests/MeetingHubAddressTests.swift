import XCTest
@testable import HeimdalMacObserver

@MainActor
final class MeetingHubAddressTests: XCTestCase {
    private let stored = ["http://100.64.0.1:18001", "http://example.com"]

    private func defaults(address: String) throws -> UserDefaults {
        let suite = "meeting-hub-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        defaults.set(address, forKey: MeetingHubClient.storedAddressKey)
        return defaults
    }

    func testStoredAddressIsUsedWithoutEnvironment() throws {
        let defaults = try defaults(address: stored[0])
        let hub = try MeetingHubClient.configured(environment: [:], defaults: defaults)
        XCTAssertEqual(hub.baseURL.absoluteString, stored[0])

        let override = try MeetingHubClient.configured(
            environment: ["HEIMDAL_MEETING_HUB_URL": "http://10.0.0.1:8000"], defaults: defaults
        )
        XCTAssertEqual(override.baseURL.host, "10.0.0.1", "the environment wins over the stored address")
    }

    func testStoredPublicAddressIsRefused() throws {
        let defaults = try defaults(address: stored[1])
        XCTAssertThrowsError(try MeetingHubClient.configured(environment: [:], defaults: defaults))
    }

    /// Runs inside the app, so the app's own App Transport Security settings decide.
    func testTailnetHubIsReachableOverPlainHTTPButPublicHostsAreNot() async throws {
        let blocked = URLError.Code.appTransportSecurityRequiresSecureConnection
        let tailnet = await errorCode("http://100.127.255.254:9/")
        let publicAddress = await errorCode("http://8.8.8.8:9/")
        let publicName = await errorCode("http://example.com/")
        XCTAssertNotEqual(tailnet, blocked)
        XCTAssertEqual(publicAddress, blocked)
        XCTAssertEqual(publicName, blocked)
    }

    /// The error of a request that cannot succeed; a blocked one fails before it touches the network.
    private func errorCode(_ address: String) async -> URLError.Code? {
        guard let url = URL(string: address) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 3
        do {
            _ = try await URLSession(configuration: configuration).data(from: url)
            return nil
        } catch {
            return (error as? URLError)?.code
        }
    }
}
