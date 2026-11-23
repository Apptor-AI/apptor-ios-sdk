import Foundation
import Testing
@testable import ApptorPush
@testable import ApptorPushExtension

@Suite struct PrivacyManifestTests {
    static let urls: [URL?] = [ApptorPushResources.privacyManifestURL, ApptorExtensionResources.privacyManifestURL]

    @Test(arguments: urls)
    func declaresWhatTheSDKCollectsAndAccesses(url: URL?) throws {
        let url = try #require(url)
        #expect(url.lastPathComponent == "PrivacyInfo.xcprivacy")
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any]
        )
        #expect(Set(plist.keys) == [
            "NSPrivacyTracking", "NSPrivacyTrackingDomains", "NSPrivacyCollectedDataTypes", "NSPrivacyAccessedAPITypes",
        ])
        #expect(plist["NSPrivacyTracking"] as? Bool == false)
        #expect((plist["NSPrivacyTrackingDomains"] as? [String])?.isEmpty == true)

        let collected = try #require(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        #expect(Set(collected.compactMap { $0["NSPrivacyCollectedDataType"] as? String }) == [
            "NSPrivacyCollectedDataTypeDeviceID",
            "NSPrivacyCollectedDataTypeUserID",
            "NSPrivacyCollectedDataTypeProductInteraction",
        ])
        #expect(collected.count == 3)
        for type in collected {
            #expect(type["NSPrivacyCollectedDataTypeLinked"] as? Bool == true)
            #expect(type["NSPrivacyCollectedDataTypeTracking"] as? Bool == false)
            #expect(Set(type["NSPrivacyCollectedDataTypePurposes"] as? [String] ?? []) == [
                "NSPrivacyCollectedDataTypePurposeAnalytics",
                "NSPrivacyCollectedDataTypePurposeAppFunctionality",
            ])
        }

        let accessed = try #require(plist["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        #expect(accessed.count == 1)
        #expect(accessed.first?["NSPrivacyAccessedAPIType"] as? String == "NSPrivacyAccessedAPICategoryUserDefaults")
        #expect(accessed.first?["NSPrivacyAccessedAPITypeReasons"] as? [String] == ["CA92.1", "1C8F.1"])
    }

    @Test func bothTargetsShipTheSameManifest() throws {
        let app = try Data(contentsOf: try #require(ApptorPushResources.privacyManifestURL))
        let ext = try Data(contentsOf: try #require(ApptorExtensionResources.privacyManifestURL))
        #expect(app == ext)
    }
}
