import ApptorPushExtension
import UserNotifications

/// Apptor first; anything that is not Apptor's goes to the second provider,
/// then is delivered. Never drop the not-Apptor branch: iOS would hold the
/// notification until the extension's time runs out.
final class NotificationService: UNNotificationServiceExtension {
    /// STUB: replace with the second provider's extension code
    /// (OneSignal: `OneSignalExtension.didReceiveNotificationExtensionRequest`).
    private func secondProvider(
        _ request: UNNotificationRequest,
        _ contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        contentHandler(request.content)
    }

    override func didReceive(
        _ request: UNNotificationRequest,
        withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void
    ) {
        // The App Group comes from this target's Info.plist key ApptorAppGroup.
        if ApptorNotificationService.didReceive(request, contentHandler: contentHandler) { return }
        secondProvider(request, contentHandler)
    }

    override func serviceExtensionTimeWillExpire() {
        // Forward to the second provider's equivalent here as well.
        ApptorNotificationService.serviceExtensionTimeWillExpire()
    }
}
