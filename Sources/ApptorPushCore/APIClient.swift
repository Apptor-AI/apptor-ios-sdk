import Foundation

package enum APIResult: Equatable, Sendable {
    /// 2xx, with the response body.
    case ok(Data)
    /// Network error, 429, 5xx or any other unexpected answer: keep and retry.
    case retry
    /// 429 or 503 with a usable `Retry-After`: keep, and send nothing for
    /// this many seconds (more than 0, at most `APIClient.maxRetryAfter`).
    case retryAfter(TimeInterval)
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
    package static let retryAfterHeader = "Retry-After"
    /// A longer `Retry-After` (or a clock far off) never holds the queue for more than an hour.
    package static let maxRetryAfter: TimeInterval = 3600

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
            return Self.result(status: http.statusCode, body: data, retryAfter: http.value(forHTTPHeaderField: Self.retryAfterHeader))
        } catch {
            return .retry
        }
    }

    /// 429 (the gateway's per app key and IP rate limit) and 503 with a
    /// usable `Retry-After` wait it out; without one they are a plain retry,
    /// so the queue's own backoff applies. Neither is ever dropped.
    package static func result(status: Int, body: Data, retryAfter header: String? = nil, now: Date = Date()) -> APIResult {
        switch status {
        case 200..<300: return .ok(body)
        case 400, 401, 413: return .drop
        case 429, 503: return retryAfter(header, now: now).map { .retryAfter($0) } ?? .retry
        default: return .retry
        }
    }

    /// `Retry-After` in whole seconds from `now`, capped at `maxRetryAfter`:
    /// delay-seconds or an HTTP-date. Nil when absent, unreadable, or not in
    /// the future.
    package static func retryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let value = header?.trimmingCharacters(in: .whitespaces), !value.isEmpty else { return nil }
        let seconds: TimeInterval
        if value.allSatisfy({ ("0"..."9").contains($0) }) {
            seconds = Double(value) ?? maxRetryAfter
        } else {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "GMT")
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
            guard let date = formatter.date(from: value) else { return nil }
            seconds = date.timeIntervalSince(now).rounded(.up) // never retry before the date
        }
        guard seconds > 0 else { return nil }
        return min(seconds, maxRetryAfter)
    }
}
