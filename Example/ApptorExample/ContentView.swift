import ApptorPush
import SwiftUI
import UIKit
import UserNotifications

struct ContentView: View {
    @AppStorage("appKey") private var appKey = ""
    @AppStorage("baseURL") private var baseURL = ""
    @AppStorage("customerId") private var customerId = ""
    @State private var consent = false
    @State private var status = "Not initialised"

    var body: some View {
        NavigationView {
            Form {
                Section("Apptor") {
                    TextField("App key", text: $appKey)
                    TextField("Base URL (including push/v1)", text: $baseURL)
                        .keyboardType(.URL)
                    TextField("Customer id", text: $customerId)
                    Button("Initialise and register") { start() }
                        .disabled(appKey.isEmpty || URL(string: baseURL) == nil)
                }
                Section("Consent") {
                    Toggle("Marketing push", isOn: $consent)
                        .onChange(of: consent) { Apptor.setPushConsent($0) }
                }
                Section {
                    Button("Log out", role: .destructive) {
                        Apptor.logout()
                        customerId = ""
                        status = "Logged out"
                    }
                }
                Section("Status") { Text(status) }
            }
            .navigationTitle("Apptor Push")
        }
        .navigationViewStyle(.stack)
        .disableAutocorrection(true)
        .textInputAutocapitalization(.never)
    }

    private func start() {
        guard let url = URL(string: baseURL) else { return }
        // initialize is idempotent for the process; the app key and base URL
        // are read at launch of a real app, here they come from the fields.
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
        if !customerId.isEmpty { Apptor.setCustomer(customerId) }
        Apptor.setPushConsent(consent)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            DispatchQueue.main.async {
                status = granted ? "Initialised; registering with APNs" : "Notifications not allowed"
                if granted { UIApplication.shared.registerForRemoteNotifications() }
            }
        }
    }
}
