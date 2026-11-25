import Foundation

/// The APNs environment a device token belongs to, read from the app's
/// `aps-environment` entitlement. A token only works against its own APNs
/// host, so the backend needs it on every iOS register.
enum ProvisioningProfile {
    /// `development` -> `sandbox`, `production` -> `production`. No profile is
    /// an App Store (or TestFlight) build, which is production; so is a
    /// profile that cannot be read. Simulator tokens are always sandbox.
    static func apnsEnvironment(profile: Data?, simulator: Bool = isSimulator) -> String {
        if simulator { return "sandbox" }
        guard let profile, let value = apsEnvironment(in: profile) else { return "production" }
        return value == "development" ? "sandbox" : "production"
    }

    static var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    /// The raw `aps-environment` value. The profile is a PKCS7 envelope with
    /// the plist inside it as plain text, so the plist is cut out of it.
    static func apsEnvironment(in profile: Data) -> String? {
        guard let start = profile.range(of: Data("<?xml".utf8)),
              let end = profile.range(of: Data("</plist>".utf8), in: start.lowerBound..<profile.endIndex)
        else { return nil }
        let plist = Data(profile[start.lowerBound..<end.upperBound])
        guard let root = try? PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any],
              let entitlements = root["Entitlements"] as? [String: Any]
        else { return nil }
        return entitlements["aps-environment"] as? String
    }

    /// `embedded.mobileprovision` in the app bundle; nil in App Store builds.
    static func embedded(bundle: Bundle = .main) -> Data? {
        bundle.url(forResource: "embedded", withExtension: "mobileprovision").flatMap { try? Data(contentsOf: $0) }
    }
}
