extension Apptor {
    /// The SDK's version, sent to the backend as `sdkVersion` on every register.
    ///
    /// This line is the only place the version is written: `ApptorPush.podspec`
    /// reads it, and the release workflow refuses a `v*` tag that does not match it.
    public static let sdkVersion = "0.1.0"
}
