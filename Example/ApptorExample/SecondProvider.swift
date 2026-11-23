import UserNotifications

/// STUB for a second push provider (OneSignal, SFMC MobilePush, ...).
///
/// The example has no dependency on any provider SDK. This protocol marks the
/// places where the real provider's calls go; see Example/README.md,
/// "Add your second provider". Apptor is always asked first, and the second
/// provider only sees notifications that are not Apptor's.
protocol SecondProvider {
    /// Foreground presentation. Return the options to show the notification
    /// with, or nil when this provider does not handle it either.
    func presentationOptions(for notification: UNNotification) -> UNNotificationPresentationOptions?
    /// A tap. Return true when the provider handled it.
    func handleResponse(_ response: UNNotificationResponse) -> Bool
}

/// Does nothing. Replace the bodies with the real provider's calls.
struct SecondProviderStub: SecondProvider {
    func presentationOptions(for notification: UNNotification) -> UNNotificationPresentationOptions? {
        // OneSignal: its own willPresent handling decides here.
        [.banner, .sound]
    }

    func handleResponse(_ response: UNNotificationResponse) -> Bool {
        // OneSignal: its notification-opened handler runs here.
        false
    }
}
