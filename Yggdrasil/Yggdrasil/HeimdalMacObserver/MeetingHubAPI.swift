import Foundation

/// The owner-approved participant notice as the hub serves it.
struct MeetingNotice: Equatable {
    struct Text: Equatable {
        let text: String
        let sha256: String
    }

    let texts: [String: Text]
    let acknowledged: Bool
}

/// What the hub answered to one outbox step.
enum MeetingHubOutcome: Equatable {
    /// Taken (or already taken): the item leaves the queue.
    case acknowledged
    /// The meeting stopped and the hub saved its transcript: its kept audio can go.
    case finalized
    /// The hub will never take it (the meeting is not recording, or the item is malformed).
    case refused(code: String)
    /// Try again later (offline, timeout, server error); keep the item.
    case retry(String)
}

@MainActor
protocol MeetingHubAPI {
    func notice(deviceID: String) async throws -> MeetingNotice
    func acknowledge(deviceID: String, language: String, sha256: String) async throws
    /// Starts a hub meeting fed by this device and returns its id.
    func start(deviceID: String, source: String, title: String) async throws -> String
    func send(_ item: MeetingOutboxItem, deviceID: String) async -> MeetingHubOutcome
}

enum MeetingHubError: LocalizedError, Equatable {
    case rejected(status: Int, code: String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case let .rejected(status, code):
            code == "capture_start_refused"
                ? "The hub refused to start: the participant notice is not acknowledged on this Mac."
                : "The hub answered HTTP \(status) (\(code))."
        case .invalidResponse:
            "The hub response could not be read."
        }
    }
}

/// HTTP client for the hub's device meeting routes (`/api/heimdal/meeting/device`).
struct MeetingHubClient: MeetingHubAPI {
    let baseURL: URL
    private let apiKey: String?
    private let session: URLSession
    private static let redirectDelegate = MeetingHubRejectRedirects()

    init(baseURL: URL, apiKey: String?, session: URLSession = .shared) throws {
        guard let host = baseURL.host, ScreenControlAPI.isPrivateHost(host) else {
            throw ScreenControlAPI.APIError.nonPrivateHost(baseURL.host ?? "")
        }
        self.baseURL = baseURL
        self.apiKey = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.session = session
    }

    /// The preference holding the hub address, for an app opened without environment variables.
    static let storedAddressKey = "HeimdalMeetingHubURL"

    static func configured(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) throws -> MeetingHubClient {
        let address = environment["HEIMDAL_MEETING_HUB_URL"] ?? environment["HEIMDAL_SCREEN_HUB_URL"]
            ?? defaults.string(forKey: storedAddressKey) ?? "http://127.0.0.1:8000"
        guard let url = URL(string: address) else { throw ScreenControlAPI.APIError.invalidHubAddress }
        return try MeetingHubClient(baseURL: url, apiKey: environment["HEIMDAL_SCREEN_API_KEY"])
    }

    func notice(deviceID: String) async throws -> MeetingNotice {
        let data = try await request("GET", "api/heimdal/meeting/device/notice", query: ["device_id": deviceID])
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let notice = body["notice"] as? [String: Any],
              let texts = notice["texts"] as? [String: [String: Any]] else {
            throw MeetingHubError.invalidResponse
        }
        var parsed: [String: MeetingNotice.Text] = [:]
        for (language, entry) in texts {
            if let text = entry["text"] as? String, let sha = entry["sha256"] as? String {
                parsed[language] = .init(text: text, sha256: sha)
            }
        }
        let acknowledged = (body["notice_acknowledgement"] as? [String: Any]) != nil
        return MeetingNotice(texts: parsed, acknowledged: acknowledged)
    }

    func acknowledge(deviceID: String, language: String, sha256: String) async throws {
        _ = try await request(
            "POST", "api/heimdal/meeting/device/acknowledge",
            json: ["device_id": deviceID, "notice_language": language, "notice_sha256": sha256]
        )
    }

    func start(deviceID: String, source: String, title: String) async throws -> String {
        let data = try await request(
            "POST", "api/heimdal/meeting/device/start",
            json: ["device_id": deviceID, "source": source, "title": title]
        )
        guard let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let capture = body["capture"] as? [String: Any],
              let meetingID = capture["meeting_id"] as? String else {
            throw MeetingHubError.invalidResponse
        }
        return meetingID
    }

    func send(_ item: MeetingOutboxItem, deviceID: String) async -> MeetingHubOutcome {
        let base = "api/heimdal/meeting/device/\(item.sessionID)"
        do {
            switch item.kind {
            case .segment:
                _ = try await request(
                    "POST", "\(base)/audio",
                    query: ["device_id": deviceID, "seq": String(item.seq ?? 0)],
                    body: item.wav ?? Data(), contentType: "audio/wav"
                )
            case .pause, .resume:
                _ = try await request("POST", "\(base)/\(item.kind.rawValue)", json: ["device_id": deviceID])
            case .stop:
                // The last segment number lets the hub report audio lost just before stop as missing.
                var body: [String: Any] = ["device_id": deviceID]
                if let last = item.seq { body["last_seq"] = last }
                let data = try await request("POST", "\(base)/stop", json: body)
                let capture = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["capture"]
                    as? [String: Any]
                if let finalization = capture?["finalization"], !(finalization is NSNull) { return .finalized }
            }
            return .acknowledged
        } catch let MeetingHubError.rejected(status, code) where status == 409 || status == 422 {
            return .refused(code: code)
        } catch {
            return .retry(error.localizedDescription)
        }
    }

    private func request(
        _ method: String,
        _ path: String,
        query: [String: String] = [:],
        json: [String: Any]? = nil,
        body: Data? = nil,
        contentType: String? = nil
    ) async throws -> Data {
        guard var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        else { throw ScreenControlAPI.APIError.invalidHubAddress }
        if !query.isEmpty { components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let url = components.url else { throw ScreenControlAPI.APIError.invalidHubAddress }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        if let apiKey, !apiKey.isEmpty { request.setValue(apiKey, forHTTPHeaderField: "X-API-Key") }
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        } else if let body {
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        // Never follow a redirect: audio and commands go to the configured private hub only.
        let (data, response) = try await session.data(for: request, delegate: Self.redirectDelegate)
        guard let http = response as? HTTPURLResponse else { throw MeetingHubError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            let detail = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["detail"] as? [String: Any]
            let code = detail?["error"] as? String ?? "http_\(http.statusCode)"
            throw MeetingHubError.rejected(status: http.statusCode, code: code)
        }
        return data
    }
}

/// Refuses every redirect, so a hub answer can never send meeting audio to another host.
private final class MeetingHubRejectRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
