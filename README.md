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
// in the requestAuthorization completion handler:
Apptor.refreshPermission()
```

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
ApptorOptions(baseURL: url, urlHandler: { url in
    DeepLinkRouter.shared.open(url)   // the app's own routing
    return true
})
```

## Links

- [Integration guide and example app](Example/README.md)
- [Changelog](CHANGELOG.md)
