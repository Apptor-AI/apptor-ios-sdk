// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ApptorPush",
    // iOS 15 is the SDK's real floor. The macOS entry exists only so
    // `swift test` can run on a Mac without an iOS simulator.
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .library(name: "ApptorPush", targets: ["ApptorPush"]),
        .library(name: "ApptorPushExtension", targets: ["ApptorPushExtension"]),
    ],
    targets: [
        .target(name: "ApptorPush"),
        .target(name: "ApptorPushExtension"),
        .testTarget(name: "ApptorPushTests", dependencies: ["ApptorPush"]),
    ]
)
