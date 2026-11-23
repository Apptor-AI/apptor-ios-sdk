import Foundation

/// Everything a register carries besides the installation id and `seq`.
/// The SDK re-registers when this differs from what it last sent.
struct RegistrationState: Codable, Equatable, Sendable {
    var token: String?
    var tokenType: String?
    /// `sandbox` or `production`; required by the backend for iOS.
    var apnsEnvironment: String?
    var customerId: String?
    var pushConsent: Bool
    var osPushAllowed: Bool
    var appVersion: String
    var sdkVersion: String
    var osVersion: String
    var locale: String
    var timezone: String

    func differsFrom(_ last: RegistrationState?) -> Bool {
        guard let last else { return true }
        return self != last
    }
}
