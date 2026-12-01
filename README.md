# Apptor Push for iOS

Swift Package that registers an iOS app's devices with Apptor push notifications and reports receipts and taps, with a companion `ApptorPushExtension` library for the app's notification service extension; iOS 15+, Swift Package Manager or CocoaPods, no third-party dependencies, MIT licensed, and currently pre-release 0.1.1, so its API may still change.


## Install

### Swift Package Manager

Xcode: File > Add Package Dependencies, enter `https://github.com/Apptor-AI/apptor-ios-sdk`, and choose "Up to Next Major Version" from 0.1.1. Then link **`ApptorPush` to the app target** and **`ApptorPushExtension` to the notification service extension target** (never `ApptorPush` to the extension: it uses `UIApplication.shared`, which extensions cannot).

In a `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/Apptor-AI/apptor-ios-sdk", from: "0.1.1"),
],
targets: [
    .target(name: "MyApp", dependencies: [.product(name: "ApptorPush", package: "apptor-ios-sdk")]),
    .target(name: "MyNotificationService", dependencies: [.product(name: "ApptorPushExtension", package: "apptor-ios-sdk")]),
]
```

Import `ApptorPush` in the app and `ApptorPushExtension` in the extension.

### CocoaPods

The pod is not on CocoaPods trunk (trunk is read-only from 2 December 2026); install it from the git tag:

```ruby
target 'MyApp' do
  pod 'ApptorPush/Core', :git => 'https://github.com/Apptor-AI/apptor-ios-sdk.git', :tag => 'v0.1.1'
end

target 'MyNotificationService' do
  pod 'ApptorPush/Extension', :git => 'https://github.com/Apptor-AI/apptor-ios-sdk.git', :tag => 'v0.1.1'
end
```

To upgrade, change the tag.

With CocoaPods both subspecs build into one module, so the extension also writes `import ApptorPush` (not `import ApptorPushExtension`).

## Quick start

```swift
Apptor.initialize(appKey: "...", options: ApptorOptions(appGroup: "group.com.example.app"))
Apptor.setCustomer("customer-123")
Apptor.setPushConsent(true)
// in didRegisterForRemoteNotificationsWithDeviceToken:
Apptor.setDeviceToken(deviceToken)
// in the requestAuthorization completion handler:
Apptor.refreshPermission()
```

The SDK talks to the public push gateway, `https://apptor-apim.azure-api.net/push/v1`, the same address for every environment: the gateway picks dev, staging or production from the app key's prefix (`pk.<env>.…`), so use the app key of the environment you want. `ApptorOptions.environment` is kept for compatibility and changes nothing. Set `ApptorOptions.baseURL` (including its `push/v1` prefix) only to reach another server, such as a backend on your machine.

The gateway rate-limits per app key and IP address. A `429 Too Many Requests` (or a `503`) never loses a request: it stays queued, and nothing is sent until its `Retry-After` has passed (at most an hour); without the header the queue retries with exponential backoff from 30 s.

## Identity token (required by default)

Under the backend's default app setting (`identity_mode = required`), a customer receives pushes only when the SDK sends a valid identity token, so set `ApptorOptions.authHandler`. Only an app whose identity mode is `off` can skip it.

The identity token is a JWT minted by **your own backend** (never by the app):

- signed with **ES256** (P-256) or **RS256**, using a private key whose public half is configured on the Apptor push app (at most two keys, for rotation; `kid` is optional);
- `sub` = the customer id, exactly the string `authHandler` receives (the id you passed to `setCustomer`, trimmed);
- `aud` = the **app key id**, as a string or as an array containing it. The app key id is the first 12 characters of the random part of your app key `pk.<env>.<tenant>.<random>`;
- `iat` and `exp` are required, with `exp - iat` at most **3600 s**; 60 s of clock skew is allowed;
- no `tenant` claim: a token carrying one is rejected.

The SDK asks `authHandler` for the token right before each register that carries a customer, and waits at most 10 s.

## Notification links

The SDK never opens a URL itself. When a tapped Apptor notification carries a link, the SDK records the tap (`opened`) and gives the link, whatever its scheme, to `ApptorOptions.urlHandler`. Without a handler, or when it returns false, the tap only brings the app to the foreground. To route links, provide the handler:

```swift
ApptorOptions(urlHandler: { url in
    DeepLinkRouter.shared.open(url)   // the app's own routing
    return true
})
```

## Find this install's id (for test pushes)

A test push is sent to one installation id. Read it after `Apptor.initialize` with `Apptor.installationId`: the lower-case UUID the SDK registers the device with (`installationId` on every register). It stays the same until the app is deleted (a reinstall gets a new one). It is `nil` before `initialize` has been applied (calls are applied in order on a background task, so read it a moment after), and while the keychain cannot be read, before the first unlock after a reboot. It is safe to read from any thread. The Example app shows it with a copy button.

```swift
print("Apptor installation id:", Apptor.installationId ?? "not yet")
```

## Links

- [Integration guide and example app](Example/README.md)
- [Changelog](CHANGELOG.md)
- [Releasing](RELEASING.md)
