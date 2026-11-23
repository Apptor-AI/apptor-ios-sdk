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

    /// The APNs device token, exactly as iOS gave it to the app.
    public static func setDeviceToken(_ token: Data) {
        client.setDeviceToken(token)
    }

    /// Whether a notification was sent by Apptor.
    public static func isApptorNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let apptor = userInfo["apptor"] as? [String: Any],
              (apptor["v"] as? NSNumber)?.intValue == 1,
              let sid = apptor["sid"] as? String, !sid.isEmpty,
              let did = apptor["did"] as? String, !did.isEmpty
        else { return false }
        return true
    }

    /// Call from `userNotificationCenter(_:didReceive:withCompletionHandler:)`.
    /// False when the notification is not Apptor's: pass it on to the next handler.
    public static func handleNotificationResponse(_ response: UNNotificationResponse) -> Bool {
        // Recording the tap and opening its link come with the tap handling task.
        isApptorNotification(response.notification.request.content.userInfo)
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
