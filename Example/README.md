# Apptor Push for iOS: integration guide

iOS 15+, Swift Package Manager. This folder holds the sources of an example app (app plus notification service extension) that routes notifications to Apptor first and a second push provider second. The `.xcodeproj` is not checked in yet; see "Create the Xcode project".

## 1. Install (SPM)

Xcode: File > Add Package Dependencies > add this repository (or a local package). Link **`ApptorPush`** to the app target and **`ApptorPushExtension`** to the notification service extension target.

## 2. Capabilities and App Group

On **both** targets, Signing & Capabilities:

- **Push Notifications** on the app target only.
- **App Groups** on both targets, with the **same** group, for example `group.com.apptorai.push.example`.

Tell Apptor the group in the app with `ApptorOptions(appGroup:)`, and in the extension with the Info.plist key **`ApptorAppGroup`** (or pass `appGroup:` to `ApptorNotificationService.didReceive`). The group also serves as the keychain access group of the installation id.

## 3. Initialize

Call as early as possible, for example in `didFinishLaunching`:

```swift
Apptor.initialize(
    appKey: "YOUR_APP_KEY",
    options: ApptorOptions(appGroup: "group.com.apptorai.push.example")
)
```

Without `baseURL` the SDK uses the public gateway, `https://apptor-apim.azure-api.net/push/v1`, for every environment: the app key's prefix (`pk.<env>.…`) decides whether dev, staging or production answers, and `ApptorOptions.environment` changes nothing. Set `baseURL` only to reach another server (for example a backend on your machine); the example app's Base URL field is optional for the same reason. Calls made before `initialize` are logged and ignored.

## 4. Token hand-off

The SDK never asks iOS for a token and never swizzles. You request notification permission and `registerForRemoteNotifications()` yourself, then pass the token. The backend sends only to devices whose notification permission is on. The SDK re-reads the permission each time the app becomes active; also call `Apptor.refreshPermission()` from the `requestAuthorization` completion handler so a grant is registered at once:

```swift
UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
    Apptor.refreshPermission()
    if granted { DispatchQueue.main.async { UIApplication.shared.registerForRemoteNotifications() } }
}
```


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

`handleNotificationResponse` returns false for a notification that is not Apptor's, so the next provider handles it. For an Apptor notification it records the tap (`opened`) and, when the notification carries a link, gives it to `ApptorOptions.urlHandler`. The SDK never opens a link itself: without a handler, or when it returns false, the tap only brings the app to the foreground. To route links, pass a handler to `initialize`:

```swift
ApptorOptions(
    urlHandler: { url in
        DeepLinkRouter.shared.open(url)   // the app's own routing
        return true
    }
)
```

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

**Under the backend's default app setting (`identity_mode = required`), a customer receives pushes only when the register carries a valid identity token, so `authHandler` is required.** Without a token, or with an invalid one, the backend answers `identity: "anonymous"`: the device keeps its earlier customer (none for a new device), and the SDK logs a warning. Only an app whose identity mode is set to `off` can skip it.

`authHandler` receives the customer id and returns the identity token, or nil. It is called right before each register that carries a customer, and the SDK waits **at most 10 s**; on timeout the register is sent without a token.

```swift
ApptorOptions(authHandler: { customerId in await myBackend.identityToken(for: customerId) })
```

The identity token is a JWT minted by **your own backend** (never by the app):

- signed with **ES256** (P-256) or **RS256**, using a private key whose public half is configured on the Apptor push app (at most two keys, for rotation; `kid` is optional);
- `sub` = the customer id, exactly the string `authHandler` receives (the id you passed to `setCustomer`, trimmed);
- `aud` = the **app key id**, as a string or as an array containing it. The app key id is the first 12 characters of the random part of your app key `pk.<env>.<tenant>.<random>`;
- `iat` and `exp` are required, with `exp - iat` at most **3600 s**; 60 s of clock skew is allowed;
- no `tenant` claim: a token carrying one is rejected.

## 8. Consent

Marketing push is **off** until you call `Apptor.setPushConsent(true)`. Call it again with `false` when the user withdraws.

## 9. Logout

`Apptor.logout()` unlinks the customer from the device. The device stays registered (anonymously): once the backend confirms the logout, the SDK registers the device again. With no customer set (and no logout still owed) it does nothing.

## 10. What is collected (privacy)

Declared in the SDK's `PrivacyInfo.xcprivacy`: a device identifier (installation id, device token), the user id (the customer id you set), and product interaction (delivery receipts and taps), for analytics and app functionality. No advertising identifier, no tracking. UserDefaults access is declared for the SDK's own state. Messages never log the device or identity token. Add these to your App Store privacy answers.

## Create the Xcode project

No project is checked in. The Swift sources in this folder are already written; the project only has to point at them. These steps were written without Xcode at hand and may need small adjustments (menu wording differs a little between Xcode 16 point releases).

The project must end up at `Example/ApptorExample.xcodeproj` (CI builds only if that path exists), with the sources staying in `Example/ApptorExample/` and `Example/ApptorExampleNotificationService/`.

1. Create the project in a scratch folder, not in `Example/`. File > New > Project > iOS > **App**. Product Name `ApptorExample`, Interface **SwiftUI**, Language **Swift**, Organization Identifier `com.apptorai.push`. Save to a scratch folder such as `~/Desktop/scratch`, no Git repository. Close the project.
2. In Finder move `~/Desktop/scratch/ApptorExample/ApptorExample.xcodeproj` to `Example/ApptorExample.xcodeproj` in this repository. Leave the scratch source folder behind. Open the moved project.
3. In the project navigator the generated `ApptorExample` group now points at a folder that does not exist (red). Select it > Delete > **Remove References** (not Move to Trash).
4. Drag the existing `Example/ApptorExample/` folder from Finder into the navigator. Xcode 16 adds a folder dragged in as a synchronized folder; tick target `ApptorExample` only, untick Copy items if needed. The four Swift files appear and compile with the target. If Xcode left a generated `Assets.xcassets`/`Preview Content` reference, remove its reference too.
5. Set target `ApptorExample` > General > Minimum Deployments to iOS 15.0. Signing & Capabilities: Bundle Identifier `com.apptorai.push.example`, choose the Apptor team.
6. File > New > Target > iOS > **Notification Service Extension**. Product Name `ApptorExampleNotificationService`, Language Swift, Embed in Application `ApptorExample`; activate the scheme if asked. Set its Bundle Identifier to `com.apptorai.push.example.notificationservice` and iOS 15.0.
7. Xcode generated an `ApptorExampleNotificationService` group (and a file inside it) at the project root next to the project. Select that group > Delete > **Move to Trash** (this removes the generated file and folder; the checked-in sources live in `Example/ApptorExampleNotificationService/`, which must be recreated if the folder was removed: restore it with `git checkout -- Example/ApptorExampleNotificationService`). Then drag `Example/ApptorExampleNotificationService/` into the navigator as a synchronized folder, target `ApptorExampleNotificationService` only. Add its `Info.plist` handling in step 10.
8. File > Add Package Dependencies > **Add Local...** > select the repository root (the folder with `Package.swift`). Add `ApptorPush` to `ApptorExample` and `ApptorPushExtension` to `ApptorExampleNotificationService`.
9. Target `ApptorExample` > Signing & Capabilities > **+ Capability** > **Push Notifications**, then **+ Capability** > **App Groups** > **+** > `group.com.apptorai.push.example`. Target `ApptorExampleNotificationService` > **+ Capability** > **App Groups** > tick the same group.
10. Target `ApptorExampleNotificationService` > Info tab > add key `ApptorAppGroup` (String) = `group.com.apptorai.push.example`.
11. Product > Scheme > Manage Schemes > tick **Shared** for `ApptorExample`. Build (Cmd-B) for an iPhone simulator; run on a real iPhone for push.
12. Check `git status`: only `Example/ApptorExample.xcodeproj` (and shared scheme) should be new; no duplicated source files. Commit it; CI then builds it.
