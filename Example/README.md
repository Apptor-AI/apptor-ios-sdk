# Apptor Push for iOS: integration guide

iOS 15+, Swift Package Manager. This folder holds the sources of an example app (app plus notification service extension) that routes notifications to Apptor first and a second push provider second. The `.xcodeproj` is not checked in yet; see "Create the Xcode project".

## 1. Install (SPM)

Xcode: File > Add Package Dependencies > add this repository (or a local package). Link **`ApptorPush`** to the app target and **`ApptorPushExtension`** to the notification service extension target.

## 2. Capabilities and App Group

On **both** targets, Signing & Capabilities:

- **Push Notifications** (app target; the extension does not need it).
- **App Groups**, with the **same** group on both, for example `group.com.apptorai.push.example`.

Tell Apptor the group in the app with `ApptorOptions(appGroup:)`, and in the extension with the Info.plist key **`ApptorAppGroup`** (or pass `appGroup:` to `ApptorNotificationService.didReceive`). The group also serves as the keychain access group of the installation id.

## 3. Initialize

Call as early as possible, for example in `didFinishLaunching`:

```swift
Apptor.initialize(
    appKey: "YOUR_APP_KEY",
    options: ApptorOptions(
        baseURL: URL(string: "https://<push api host>/push/v1")!,
        appGroup: "group.com.apptorai.push.example"
    )
)
```

Set `baseURL` explicitly for now. The per-environment URLs behind `ApptorOptions.environment` are not published yet and come later. Calls made before `initialize` are logged and ignored.

## 4. Token hand-off

The SDK never asks iOS for a token and never swizzles. You request notification permission and `registerForRemoteNotifications()` yourself, then pass the token:

```swift
func application(_ application: UIApplication,
                 didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
    Apptor.setDeviceToken(deviceToken)
}
```

## 5. Delegate routing (Apptor first, second provider second)

Set `UNUserNotificationCenter.current().delegate` in `didFinishLaunching`, then:

```swift
func userNotificationCenter(_ c: UNUserNotificationCenter, willPresent n: UNNotification,
                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
    if let o = Apptor.presentationOptions(for: n) { done(o) }
    else if let o = second.presentationOptions(for: n) { done(o) }
    else { done([]) }
}

func userNotificationCenter(_ c: UNUserNotificationCenter, didReceive r: UNNotificationResponse,
                            withCompletionHandler done: @escaping () -> Void) {
    if !Apptor.handleNotificationResponse(r) { _ = second.handleResponse(r) }
    done()
}
```

`handleNotificationResponse` returns false for a notification that is not Apptor's, so the next provider handles it. For an Apptor notification with a link it calls `ApptorOptions.urlHandler` first, else opens an `http`/`https` link itself.

### Add your second provider

`ApptorExample/SecondProvider.swift` is a stub protocol with no provider dependency. Put the real calls in an adapter:

- **OneSignal:** `willPresent` and tap handling go through OneSignal's notification-will-display and click listeners; the service extension calls `OneSignalExtension.didReceiveNotificationExtensionRequest(request, with: content, withContentHandler:)`, and `serviceExtensionTimeWillExpire` calls its `serviceExtensionTimeWillExpireRequest`. Check OneSignal's current docs for exact names.
- **SFMC MobilePush:** the equivalent hooks of its SDK in the same two places.

## 6. Notification service extension

```swift
override func didReceive(_ request: UNNotificationRequest,
                         withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
    if ApptorNotificationService.didReceive(request, contentHandler: contentHandler) { return }
    // Not Apptor's: second provider, then contentHandler. Never drop this branch.
    secondProvider(request, contentHandler)
}

override func serviceExtensionTimeWillExpire() {
    ApptorNotificationService.serviceExtensionTimeWillExpire()
}
```

The extension downloads the image (at most 8 s), reports the `received` receipt, and never touches the keychain. If the receipt cannot be posted in time it is saved in the App Group and sent by the app at next launch.

## 7. Customer and identity token

```swift
Apptor.setCustomer("customer-123")
```

To prove the customer id, supply `authHandler`. It receives the customer id and returns a signed identity token (from your backend), or nil. It is called right before each register that carries a customer, and the SDK waits **at most 10 s**; on timeout the register is sent without a token.

```swift
ApptorOptions(authHandler: { customerId in await myBackend.identityToken(for: customerId) })
```

## 8. Consent

Marketing push is **off** until you call `Apptor.setPushConsent(true)`. Call it again with `false` when the user withdraws.

## 9. Logout

`Apptor.logout()` unlinks the customer from the device. The device stays registered (anonymously).

## 10. What is collected (privacy)

Declared in the SDK's `PrivacyInfo.xcprivacy`: a device identifier (installation id, device token), the user id (the customer id you set), and product interaction (delivery receipts and taps), for analytics and app functionality. No advertising identifier, no tracking. UserDefaults access is declared for the SDK's own state. Messages never log the device or identity token. Add these to your App Store privacy answers.

## Create the Xcode project

No project is checked in. Create it once with Xcode 16 (this folder's sources are already written):

1. File > New > Project > iOS > **App**. Product Name `ApptorExample`, Interface **SwiftUI**, Language **Swift**, Organization Identifier `com.apptorai.push`, Bundle Identifier shown as `com.apptorai.push.ApptorExample`. Save inside `Example/` (so you get `Example/ApptorExample.xcodeproj`). Do not create a Git repository.
2. Select the project > Signing & Capabilities of target `ApptorExample` > set **Bundle Identifier** to `com.apptorai.push.example`, choose the Apptor team. Set iOS Deployment Target to 15.0.
3. File > New > Target > iOS > **Notification Service Extension**. Product Name `ApptorExampleNotificationService`, Language Swift, Embed in Application `ApptorExample`. Activate the scheme if asked. Set its Bundle Identifier to `com.apptorai.push.example.notificationservice` and deployment target 15.0.
4. File > Add Package Dependencies > **Add Local...** > select the repository root (the folder with `Package.swift`) > Add Package. In "Add to Target": `ApptorPush` for `ApptorExample`, `ApptorPushExtension` for `ApptorExampleNotificationService`.
5. Delete the generated `ApptorExampleApp.swift`, `ContentView.swift` (Move to Trash) and the extension's generated `NotificationService.swift`.
6. Right-click the `ApptorExample` group > Add Files to "ApptorExample"... > select `ApptorExample/App.swift`, `AppDelegate.swift`, `ContentView.swift`, `SecondProvider.swift` (uncheck Copy items, target `ApptorExample` only). Do the same for `ApptorExampleNotificationService/NotificationService.swift` with target `ApptorExampleNotificationService` only. (If Xcode's generated folder already holds same-named files on disk, overwrite them with these.)
7. Target `ApptorExample` > Signing & Capabilities > **+ Capability** > **Push Notifications**; **+ Capability** > **App Groups** > **+** > `group.com.apptorai.push.example`.
8. Target `ApptorExampleNotificationService` > Signing & Capabilities > **+ Capability** > **App Groups** > tick the same `group.com.apptorai.push.example`.
9. Target `ApptorExampleNotificationService` > Info tab > add key `ApptorAppGroup` (String) = `group.com.apptorai.push.example`.
10. Select the shared scheme `ApptorExample` > Product > Scheme > Manage Schemes > tick **Shared** (so CI can build it). Build (Cmd-B) for an iPhone simulator, then run on a real iPhone for push.
11. Commit `Example/ApptorExample.xcodeproj`; CI then builds it automatically.
