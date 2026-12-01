import SwiftUI
import StoreKit

struct AppSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("autoOpenPermissionInbox") private var autoOpenPermissionInbox = false

    @AppStorage("autoClosePermissionInbox") private var autoClose = true
    @AppStorage(PushNotificationPreference.key) private var notificationMode = PushNotificationPreference.all.rawValue
    @AppStorage(PushNotificationPreference.permissionContentKey) private var permissionContent = true
    @State private var syncing = false
    @State private var failures: [String] = []
    @State private var purchaseManager = PurchaseManager.shared
    @State private var showUpgrade = false
    @State private var showAnywhere = false
    @State private var manageSubscriptions = false
    private var usesAnywhere: Bool {
        ServerConfigManager.shared.servers.contains { $0.relay?.url.isRelayDeviceURL == true }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if purchaseManager.isPro {
                        Label(String(localized: "Purchased"), systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button(String(localized: "Upgrade to Pro")) { showUpgrade = true }
                    }
                    Button {
                        Task { await purchaseManager.restore() }
                    } label: {
                        HStack {
                            Text(String(localized: "Restore Purchase"))
                            if purchaseManager.isLoading { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(purchaseManager.isLoading)
                } header: {
                    Label(String(localized: "Reattach Pro"), systemImage: "star")
                } footer: {
                    Text("Unlimited servers, bookmarks and favorite directories, and replies from Apple Watch.")
                }

                if usesAnywhere || purchaseManager.isRelaySubscribed {
                    Section {
                        if purchaseManager.isRelaySubscribed {
                            Label(String(localized: "Subscribed"), systemImage: "checkmark.seal.fill")
                                .foregroundStyle(.green)
                            Button(String(localized: "Manage Subscription")) { manageSubscriptions = true }
                        } else {
                            Button(String(localized: "Subscribe or Restore")) { showAnywhere = true }
                        }
                    } header: {
                        Label(String(localized: "Reattach Anywhere"), systemImage: "antenna.radiowaves.left.and.right")
                    }
                }

                Section {
                    Picker(String(localized: "Push notifications"), selection: $notificationMode) {
                        ForEach(PushNotificationPreference.allCases, id: \.rawValue) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .accessibilityIdentifier("pushNotificationPreference")
                    Toggle(String(localized: "Show request details in notifications"), isOn: $permissionContent)
                        .disabled(notificationMode == PushNotificationPreference.off.rawValue)
                        .accessibilityIdentifier("pushPermissionContent")
                    if syncing { ProgressView() }
                    if !failures.isEmpty {
                        Text(String(localized: "Notification settings could not be applied to all servers. They will be retried when the app opens."))
                            .foregroundStyle(.orange)
                        Text(failures.joined(separator: ", ")).font(.caption)
                    }
                } header: {
                    Label(String(localized: "Notifications"), systemImage: "bell")
                } footer: {
                    Text("Applies to all servers on this device. Unread indicators and widgets update independently of push notification settings. Servers must run the latest reattachd.")
                    + Text(verbatim: " ")
                    + Text("Request details add the prompt and its choices to the notification. The text is delivered through Apple Push Notification service.")
                }

                Section {
                    Toggle(String(localized: "Open permission requests automatically"), isOn: $autoOpenPermissionInbox)
                        .accessibilityIdentifier("autoOpenPermissionInbox")
                    Toggle(String(localized: "Close when no requests remain"), isOn: $autoClose)
                        .accessibilityIdentifier("autoClosePermissionInbox")
                } header: {
                    Label(String(localized: "Permission Requests"), systemImage: "hand.raised")
                } footer: {
                    Text("Applies to all servers on this device. While using Reattach, new requests open the inbox automatically. Requests you dismiss stay dismissed.")
                }

                Section {
                    Link(destination: ReviewPrompt.writeReviewURL) {
                        Label(String(localized: "Write a Review"), systemImage: "star")
                    }
                }
            }
            .task(id: "\(notificationMode)|\(permissionContent)") {
                syncing = true
                let result = await AppDelegate.shared?.synchronizeNotificationPreferences() ?? []
                guard !Task.isCancelled else { return }
                failures = result
                syncing = false
            }
            .sheet(isPresented: $showUpgrade) { UpgradeView() }
            .sheet(isPresented: $showAnywhere) { RelaySubscriptionView() }
            .manageSubscriptionsSheet(isPresented: $manageSubscriptions)
            .alert(String(localized: "Error"), isPresented: .constant(!showUpgrade && purchaseManager.errorMessage != nil)) {
                Button(String(localized: "OK")) { purchaseManager.errorMessage = nil }
            } message: {
                Text(purchaseManager.errorMessage ?? "")
            }
            .navigationTitle(String(localized: "App Settings"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Close"), systemImage: "xmark") { dismiss() } } }
        }
    }
}
