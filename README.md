# Apptor Push for iOS

Swift Package that registers an iOS app's devices with Apptor push notifications and reports receipts and taps, with a companion `ApptorPushExtension` library for the app's notification service extension; iOS 15+, Swift Package Manager only, no third-party dependencies, MIT licensed, and currently pre-release 0.1.0, so its API may still change.


## Install

Xcode: File > Add Package Dependencies, add this repository, and link `ApptorPush` to the app and `ApptorPushExtension` to the notification service extension.

```swift
.package(path: "../apptor-ios-sdk") // or the repository URL once published
```

## Quick start

```swift
Apptor.initialize(appKey: "...", options: ApptorOptions(baseURL: url, appGroup: "group.com.example.app"))
Apptor.setCustomer("customer-123")
Apptor.setPushConsent(true)
// in didRegisterForRemoteNotificationsWithDeviceToken:
Apptor.setDeviceToken(deviceToken)
```

## Links

- [Integration guide and example app](Example/README.md)
- [Changelog](CHANGELOG.md)
