import Foundation

package enum APIResult: Equatable, Sendable {
    /// 2xx, with the response body.
    case ok(Data)
    /// Network error, 429, 5xx or any other unexpected answer: keep and retry.
    case retry
    /// 400, 401 or 413: the request can never succeed, drop it.
    case drop
}

/// What the request queue sends through. `APIClient` in the app; a fake in tests.
package protocol RequestSender: Sendable {
    func post(_ path: String, body: Data, identity: String?) async -> APIResult
}

/// Posts JSON to the public push API. `path` is relative to `baseURL`,
/// which already ends in the `push/v1` prefix.
package final class APIClient: RequestSender, @unchecked Sendable {
    package static let timeout: TimeInterval = 15
    package static let appKeyHeader = "X-Apptor-App-Key"
    package static let identityHeader = "X-Apptor-Identity"

    private let baseURL: URL
    private let appKey: String
    private let session: URLSession

    package static func sessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout * 2
        config.waitsForConnectivity = false
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return config
    }

    package init(baseURL: URL, appKey: String, configuration: URLSessionConfiguration = APIClient.sessionConfiguration()) {
        self.baseURL = baseURL
        self.appKey = appKey
        self.session = URLSession(configuration: configuration)
    }

    package func post(_ path: String, body: Data, identity: String?) async -> APIResult {
        var request = URLRequest(url: baseURL.appendingPathComponent(path), timeoutInterval: Self.timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(appKey, forHTTPHeaderField: Self.appKeyHeader)
        // The identity token never goes in Authorization: the backend strips it.
        if let identity, !identity.isEmpty {
            request.setValue(identity, forHTTPHeaderField: Self.identityHeader)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .retry }
            return Self.result(status: http.statusCode, body: data)
        } catch {
            return .retry
        }
    }

    package static func result(status: Int, body: Data) -> APIResult {
        switch status {
        case 200..<300: return .ok(body)
        case 400, 401, 413: return .drop
        default: return .retry
        }
    }
}
