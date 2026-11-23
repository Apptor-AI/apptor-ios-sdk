import ApptorPush
import UIKit
import UserNotifications

/// The same App Group must be enabled on this target and on the notification
/// service extension, and be the one in Info.plist `ApptorAppGroup` there.
enum ExampleConfig {
    static let appGroup = "group.com.apptorai.push.example"
}

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Replace with the real provider's adapter (see Example/README.md).
    private let second: SecondProvider = SecondProviderStub()

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // The delegate must be set before launch finishes so a tap that
        // launched the app is delivered to it.
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // The token hand-off: Apptor never asks iOS for a token itself.
    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Apptor.setDeviceToken(deviceToken)
        // A second provider that takes the token this way gets it here too.
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("APNs registration failed: \(error.localizedDescription)")
    }

    // MARK: UNUserNotificationCenterDelegate. Apptor first, the second provider second.

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        if let options = Apptor.presentationOptions(for: notification) {
            completionHandler(options)
        } else if let options = second.presentationOptions(for: notification) {
            completionHandler(options)
        } else {
            completionHandler([])
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if !Apptor.handleNotificationResponse(response) {
            _ = second.handleResponse(response)
        }
        completionHandler()
    }
}
