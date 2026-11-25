// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ApptorPush",
    // iOS 15 is the SDK's real floor and its only supported platform. The macOS
    // entry exists only so `swift test` can run on a Mac without an iOS
    // simulator; it does not constrain iOS consumers.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "ApptorPush", targets: ["ApptorPush"]),
        .library(name: "ApptorPushExtension", targets: ["ApptorPushExtension"]),
    ],
    targets: [
        // What the app and the notification service extension share (the
        // API client, the App Group stores, the payload). Not a product: the
        // extension links it without the app SDK, which uses
        // `UIApplication.shared` and so cannot be built for an extension.
        .target(name: "ApptorPushCore"),
        .target(
            name: "ApptorPush",
            dependencies: ["ApptorPushCore"],
            resources: [.copy("Resources/PrivacyInfo.xcprivacy")]
        ),
        .target(
            name: "ApptorPushExtension",
            dependencies: ["ApptorPushCore"],
            resources: [.copy("Resources/PrivacyInfo.xcprivacy")]
        ),
        .testTarget(
            name: "ApptorPushTests",
            dependencies: ["ApptorPush", "ApptorPushCore", "ApptorPushExtension"]
        ),
    ]
)
