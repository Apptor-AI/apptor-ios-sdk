import Foundation

enum ApptorExtensionResources {
    /// The privacy manifest shipped in the ApptorPushExtension resource bundle.
    static var privacyManifestURL: URL? {
        Bundle.module.url(forResource: "PrivacyInfo", withExtension: "xcprivacy")
    }
}
