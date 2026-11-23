import Testing
@testable import ApptorPush

@Suite struct RegistrationStateTests {
    @Test func identicalStatesDoNotDiffer() {
        #expect(sampleState().differsFrom(sampleState()) == false)
    }

    @Test func onlyPushConsentChangedDiffers() {
        #expect(sampleState(pushConsent: false).differsFrom(sampleState(pushConsent: true)))
    }

    @Test func noLastStateDiffers() {
        #expect(sampleState().differsFrom(nil))
    }
}
