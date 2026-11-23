import Foundation

/// The per-environment base URLs of the public push API. Each one includes
/// the `push/v1` prefix; request paths (`devices`, `events`, ...) are
/// relative to it.
///
/// Not decided yet: the values are fixed by publishing task 5.1. Until then
/// they are nil and the app must pass `baseURL` itself.
enum Endpoints {
    static let development: URL? = nil
    static let staging: URL? = nil
    static let production: URL? = nil

    static func url(for environment: ApptorEnvironment) -> URL? {
        switch environment {
        case .development: return development
        case .staging: return staging
        case .production: return production
        }
    }
}
