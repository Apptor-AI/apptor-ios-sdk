import Foundation

/// Which Apptor push API the SDK talks to when `ApptorOptions.baseURL` is not set.
public enum ApptorEnvironment: String, Sendable {
    case development, staging, production
}

/// How much the SDK writes to the system log. Messages never contain the
/// device token or the identity token.
public enum ApptorLogLevel: Int, Comparable, Sendable {
    case debug, info, warning, error, none

    public static func < (lhs: ApptorLogLevel, rhs: ApptorLogLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct ApptorOptions: Sendable {
    public var environment: ApptorEnvironment
    /// The push API base, including its `push/v1` prefix. Overrides `environment`.
    public var baseURL: URL?
    /// The App Group shared with the notification service extension. Also
    /// used as the keychain access group of the installation id.
    public var appGroup: String?
    /// Returns a signed identity token for the customer id it is given, or nil.
    /// Called right before each register that carries a customer is sent, so
    /// a queued register always gets a fresh token. Sent as `X-Apptor-Identity`.
    ///
    /// Required under the backend's default `identity_mode = required`:
    /// without a valid token the customer is not linked and gets no pushes.
    /// The token is a JWT minted by the app's own backend: ES256 (P-256) or
    /// RS256 with a key configured on the push app, `sub` = this customer id,
    /// `aud` = the app key id (the first 12 characters of the random part of
    /// `pk.<env>.<tenant>.<random>`), `exp - iat` at most 3600 s, and no
    /// `tenant` claim. See the README.
    public var authHandler: (@Sendable (String) async -> String?)?
    /// Gets the link of every tapped Apptor notification that carries one,
    /// whatever its scheme. The SDK never opens links itself, so this is the
    /// only way a link is routed: without it a tap just brings the app to
    /// the foreground. Return true when the app handled the link; false is
    /// accepted and changes nothing.
    public var urlHandler: (@Sendable (URL) -> Bool)?
    public var logLevel: ApptorLogLevel

    public init(
        environment: ApptorEnvironment = .production,
        baseURL: URL? = nil,
        appGroup: String? = nil,
        authHandler: (@Sendable (String) async -> String?)? = nil,
        urlHandler: (@Sendable (URL) -> Bool)? = nil,
        logLevel: ApptorLogLevel = .warning
    ) {
        self.environment = environment
        self.baseURL = baseURL
        self.appGroup = appGroup
        self.authHandler = authHandler
        self.urlHandler = urlHandler
        self.logLevel = logLevel
    }
}
