import Foundation
import Testing
@testable import ApptorPush
@testable import ApptorPushCore

/// Answers every request from `StubProtocol.handler`.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> Result<(Int, Data), Error>)?
    nonisolated(unsafe) static var lastRequest: URLRequest?
    nonisolated(unsafe) static var lastBody: Data?
    /// Response headers of the next answers.
    nonisolated(unsafe) static var headers: [String: String]?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        StubProtocol.lastRequest = request
        StubProtocol.lastBody = request.httpBody ?? request.httpBodyStream.map(Self.read)
        switch StubProtocol.handler?(request) ?? .success((202, Data("{}".utf8))) {
        case let .success((status, data)):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: StubProtocol.headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream) -> Data {
        stream.open(); defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let n = stream.read(&buffer, maxLength: buffer.count)
            if n <= 0 { break }
            data.append(buffer, count: n)
        }
        return data
    }
}

@Suite(.serialized) struct APIClientTests {
    let base = URL(string: "https://push.example.invalid/push/v1")!

    func client() -> APIClient {
        let config = APIClient.sessionConfiguration()
        config.protocolClasses = [StubProtocol.self]
        return APIClient(baseURL: base, appKey: "pk.dev.cerule.abc", configuration: config)
    }

    func answer(_ status: Int, retryAfter: String? = nil) async -> APIResult {
        StubProtocol.handler = { _ in .success((status, Data(#"{"ok":1}"#.utf8))) }
        StubProtocol.headers = retryAfter.map { ["Retry-After": $0] }
        defer { StubProtocol.headers = nil }
        return await client().post("devices", body: Data("{}".utf8), identity: nil)
    }

    @Test func tooManyRequestsWithRetryAfterCarriesTheWait() async {
        #expect(await answer(429, retryAfter: "120") == .retryAfter(120))
        #expect(await answer(503, retryAfter: "30") == .retryAfter(30))
    }

    @Test func aRetryAfterOverAnHourIsCappedAtAnHour() async {
        #expect(await answer(429, retryAfter: "86400") == .retryAfter(3600))
        #expect(APIClient.maxRetryAfter == 3600)
    }

    @Test func tooManyRequestsWithoutAUsableRetryAfterIsAPlainRetry() async {
        for header in [nil, "soon", "-5", "0", "1.5"] as [String?] {
            #expect(await answer(429, retryAfter: header) == .retry, "Retry-After \(header ?? "none")")
        }
    }

    @Test func aRetryAfterOnAnotherStatusIsIgnored() async {
        #expect(await answer(500, retryAfter: "60") == .retry)
        #expect(await answer(400, retryAfter: "60") == .drop)
    }

    @Test func retryAfterIsReadAsSecondsOrAnHTTPDate() {
        let now = Date(timeIntervalSince1970: 1_445_412_000) // Wed, 21 Oct 2015 07:20:00 GMT
        #expect(APIClient.retryAfter("Wed, 21 Oct 2015 07:28:00 GMT", now: now) == 480)
        #expect(APIClient.retryAfter(" 15 ", now: now) == 15)
        #expect(APIClient.retryAfter("Wed, 21 Oct 2015 07:00:00 GMT", now: now) == nil) // in the past
        #expect(APIClient.retryAfter(nil, now: now) == nil)
    }

    @Test func successIsOkWithTheBody() async {
        #expect(await answer(202) == .ok(Data(#"{"ok":1}"#.utf8)))
        #expect(await answer(200) == .ok(Data(#"{"ok":1}"#.utf8)))
    }

    @Test func tooManyRequestsAndServerErrorsRetry() async {
        for status in [429, 500, 502, 503] {
            #expect(await answer(status) == .retry, "status \(status)")
        }
    }

    @Test func badRequestUnauthorizedAndTooLargeDrop() async {
        for status in [400, 401, 413] {
            #expect(await answer(status) == .drop, "status \(status)")
        }
    }

    @Test func networkErrorRetries() async {
        StubProtocol.handler = { _ in .failure(URLError(.notConnectedToInternet)) }
        #expect(await client().post("events", body: Data("{}".utf8), identity: nil) == .retry)
    }

    @Test func requestCarriesPathHeadersAndBody() async throws {
        StubProtocol.handler = nil
        let id = "3f2c7a1e-0000-4000-8000-000000000001"
        _ = await client().post("devices/\(id)/logout", body: Data(#"{"seq":2}"#.utf8), identity: "jwt")
        let request = try #require(StubProtocol.lastRequest)
        #expect(request.url?.absoluteString == "https://push.example.invalid/push/v1/devices/\(id)/logout")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "X-Apptor-App-Key") == "pk.dev.cerule.abc")
        #expect(request.value(forHTTPHeaderField: "X-Apptor-Identity") == "jwt")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.timeoutInterval == 15)
        #expect(StubProtocol.lastBody == Data(#"{"seq":2}"#.utf8))
    }

    @Test func noIdentityHeaderWhenThereIsNone() async throws {
        StubProtocol.handler = nil
        _ = await client().post("devices", body: Data("{}".utf8), identity: nil)
        #expect(StubProtocol.lastRequest?.value(forHTTPHeaderField: "X-Apptor-Identity") == nil)
        _ = await client().post("devices", body: Data("{}".utf8), identity: "")
        #expect(StubProtocol.lastRequest?.value(forHTTPHeaderField: "X-Apptor-Identity") == nil)
    }

    @Test func timeoutsAre15Seconds() {
        #expect(APIClient.sessionConfiguration().timeoutIntervalForRequest == 15)
        #expect(APIClient.timeout == 15)
    }

    @Test func everyEnvironmentUsesThePublicGateway() {
        let gateway = URL(string: "https://apptor-apim.azure-api.net/push/v1")!
        #expect(Endpoints.gateway == gateway)
        for environment in [ApptorEnvironment.development, .staging, .production] {
            #expect(Endpoints.url(for: environment) == gateway)
            #expect(Endpoints.baseURL(for: ApptorOptions(environment: environment)) == gateway)
        }
    }

    @Test func anExplicitBaseURLOverridesTheGateway() {
        let local = URL(string: "http://localhost:3000/push/v1")!
        #expect(Endpoints.baseURL(for: ApptorOptions(environment: .staging, baseURL: local)) == local)
    }
}
