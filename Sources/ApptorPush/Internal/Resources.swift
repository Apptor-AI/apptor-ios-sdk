import Foundation

enum ApptorPushResources {
    /// The privacy manifest shipped in the ApptorPush resource bundle.
    static var privacyManifestURL: URL? {
        Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
    }
}
