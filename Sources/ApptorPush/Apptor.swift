#if SWIFT_PACKAGE
import ApptorPushCore // under CocoaPods the shared files compile into this module
#endif
import Foundation
import UserNotifications

/// The Apptor push SDK.
///
/// Every call returns at once and is applied in the order it was made. The
/// SDK never asks iOS for a device token, never becomes the notification
/// center's delegate and never swizzles: the app passes the token from
/// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)` to
/// `setDeviceToken(_:)`, and calls the notification helpers from its own
/// `UNUserNotificationCenterDelegate`.
///
/// Calls made before `initialize` are logged and ignored.
public enum Apptor {
    static let client = ApptorClient(dependencies: .live())

    public static func initialize(appKey: String, options: ApptorOptions = .init()) {
        client.initialize(appKey: appKey, options: options)
    }

    /// The tenant's own customer id for the signed-in user.
    public static func setCustomer(_ customerId: String) {
        client.setCustomer(customerId)
    }

    /// Unlinks the customer from this device. The device stays registered.
    public static func logout() {
        client.logout()
    }

    /// The user's marketing-push consent. Off until this is called with true.
    public static func setPushConsent(_ enabled: Bool) {
        client.setPushConsent(enabled)
    }

    /// Re-reads the notification permission and registers it when it
    /// changed. Call it from the `requestAuthorization` completion handler:
    /// the backend sends only to devices whose permission is on. The SDK also
    /// checks each time the app becomes active, so this only makes the grant
    /// reach the backend sooner. Never sends an unchanged state.
    public static func refreshPermission() {
        client.refreshPermission()
    }

    /// The APNs device token, exactly as iOS gave it to the app.
    public static func setDeviceToken(_ token: Data) {
        client.setDeviceToken(token)
    }

    /// This install's installation id: the lower-case UUID the SDK sends as
    /// `installationId` on every register, and the id a test push is sent to.
    ///
    /// Nil before `initialize` has been applied (an instant after the call,
    /// since every call is applied in order on a background task), after an
    /// `initialize` that failed, and while the keychain cannot be read (a
    /// launch before the first unlock after a reboot). Before `initialize` it
    /// touches nothing; after it, the first read may create the id the first
    /// register would create anyway. Safe to read from any thread; it reads
    /// the keychain on the calling thread.
    public static var installationId: String? {
        client.installationId
    }

    /// Whether a notification was sent by Apptor.
    public static func isApptorNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        PushPayload(userInfo: userInfo) != nil
    }

    /// Call from `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    /// False when the notification is not Apptor's: pass it on to the next
    /// handler. Otherwise records the tap (`opened`) and, when the notification
    /// carries a link, gives it to `ApptorOptions.urlHandler`. The SDK never
    /// opens a link itself: without a handler, or when it returns false,
    /// nothing more happens. Returns true.
    public static func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        client.handleNotificationResponse(userInfo: response.notification.request.content.userInfo)
    }

    /// Call from `userNotificationCenter(_:willPresent:withCompletionHandler:)`.
    /// Nil when the notification is not Apptor's.
    public static func presentationOptions(for notification: UNNotification) -> UNNotificationPresentationOptions? {
        presentationOptions(userInfo: notification.request.content.userInfo)
    }

    static func presentationOptions(userInfo: [AnyHashable: Any]) -> UNNotificationPresentationOptions? {
        isApptorNotification(userInfo) ? [.banner, .sound] : nil
    }
}
