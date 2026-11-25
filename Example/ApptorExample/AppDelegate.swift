import ApptorPush
import UIKit
import UserNotifications

/// The same App Group must be enabled on this target and on the notification
/// service extension, and be the one in Info.plist `ApptorAppGroup` there.
enum ExampleConfig {
    static let appGroup = "group.com.apptorai.push.example"
}

/// Initialises Apptor from the values the screen stored. Used both at launch
/// (so a tap that cold-launches the app, or a token hand-off on relaunch, finds
/// an initialised SDK) and by the screen's button on first setup.
/// The keys match the screen's @AppStorage properties.
enum ExampleSetup {
    @discardableResult
    static func initializeFromStoredValues() -> Bool {
        let defaults = UserDefaults.standard
        guard let appKey = defaults.string(forKey: "appKey"), !appKey.isEmpty else { return false }
        // Empty: the public gateway, which picks the environment from the app key.
        let base = defaults.string(forKey: "baseURL")?.trimmingCharacters(in: .whitespaces) ?? ""
        let url = base.isEmpty ? nil : URL(string: base)
        if !base.isEmpty, url?.scheme == nil { return false }
        Apptor.initialize(
            appKey: appKey,
            options: ApptorOptions(
                baseURL: url,
                appGroup: ExampleConfig.appGroup,
                // Return the tenant backend's signed identity token for this
                // customer, or nil. The SDK waits at most 10 s for it.
                authHandler: { _ in nil },
                logLevel: .debug
            )
        )
        if let customer = defaults.string(forKey: "customerId"), !customer.isEmpty {
            Apptor.setCustomer(customer)
        }
        Apptor.setPushConsent(defaults.bool(forKey: "consent"))
        return true
    }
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
        // Initialise before any tap or token arrives. The first time there are
        // no stored values and the screen's button does it instead.
        if ExampleSetup.initializeFromStoredValues() {
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                guard settings.authorizationStatus == .authorized else { return }
                DispatchQueue.main.async { application.registerForRemoteNotifications() }
            }
        }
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
