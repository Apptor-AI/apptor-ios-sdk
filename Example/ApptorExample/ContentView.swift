import ApptorPush
import SwiftUI
import UIKit
import UserNotifications

struct ContentView: View {
    @AppStorage("appKey") private var appKey = ""
    @AppStorage("baseURL") private var baseURL = ""
    @AppStorage("customerId") private var customerId = ""
    @AppStorage("consent") private var consent = false
    @State private var status = "Not initialised"
    @State private var installationId: String?

    var body: some View {
        NavigationView {
            Form {
                Section("Apptor") {
                    TextField("App key", text: $appKey)
                    TextField("Base URL (optional, including push/v1)", text: $baseURL)
                        .keyboardType(.URL)
                    TextField("Customer id", text: $customerId)
                    Button("Initialise and register") { start() }
                        .disabled(appKey.isEmpty || (!baseURL.isEmpty && URL(string: baseURL)?.scheme == nil))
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
                Section("Installation id (for test pushes)") {
                    Text(installationId ?? "Not initialised")
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Copy installation id") {
                        UIPasteboard.general.string = installationId
                        status = "Installation id copied"
                    }
                    .disabled(installationId == nil)
                }
                Section("Status") { Text(status) }
            }
            .navigationTitle("Apptor Push")
            // Initialize is applied on a background task, so read the id once it has run.
            .task(id: status) { await refreshInstallationId() }
        }
        .navigationViewStyle(.stack)
        .disableAutocorrection(true)
        .textInputAutocapitalization(.never)
    }

    private func refreshInstallationId() async {
        for _ in 0..<20 {
            if let id = Apptor.installationId {
                installationId = id
                return
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func start() {
        // Writes to UserDefaults happen through @AppStorage; the same values
        // are read back at launch by ExampleSetup.
        guard ExampleSetup.initializeFromStoredValues() else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            Apptor.refreshPermission() // registers the answer now, not at the next foreground
            DispatchQueue.main.async {
                status = granted ? "Initialised; registering with APNs" : "Notifications not allowed"
                if granted { UIApplication.shared.registerForRemoteNotifications() }
            }
        }
    }
}
