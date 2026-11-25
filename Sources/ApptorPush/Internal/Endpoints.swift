import Foundation

/// The base URL of the public push API, including the `push/v1` prefix;
/// request paths (`devices`, `events`, ...) are relative to it.
///
/// Every environment is served by the same public gateway: it picks the
/// environment from the app key's prefix (`pk.<env>.…`), so the app key, not
/// `ApptorEnvironment`, decides which backend a request reaches. The same is
/// true of the Android SDK (`Endpoints.kt`).
enum Endpoints {
    static let gateway = URL(string: "https://apptor-apim.azure-api.net/push/v1")!

    /// Kept per environment so a dedicated address can return without an API change.
    static func url(for environment: ApptorEnvironment) -> URL {
        gateway
    }

    /// `options.baseURL` when set, else the gateway.
    static func baseURL(for options: ApptorOptions) -> URL {
        options.baseURL ?? url(for: options.environment)
    }
}
