//
//  RelaySubscriptionView.swift
//  Reattach
//

import SwiftUI

struct RelaySubscriptionView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var purchaseManager = PurchaseManager.shared
    var onSubscribed: () -> Void = {}

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 32) {
                    headerSection
                    featuresSection
                    purchaseSection
                }
                .padding()
            }
            .navigationTitle(String(localized: "Reattach Anywhere"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close"), systemImage: "xmark") {
                        dismiss()
                    }
                }
            }
            .alert(String(localized: "Error"), isPresented: .constant(purchaseManager.errorMessage != nil)) {
                Button(String(localized: "OK")) {
                    purchaseManager.errorMessage = nil
                }
            } message: {
                Text(purchaseManager.errorMessage ?? "")
            }
        }
    }

    private var headerSection: some View {
        VStack(spacing: 16) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .font(.system(size: 56))
                .foregroundStyle(.blue)

            Text(String(localized: "Reattach Anywhere"))
                .font(.largeTitle)
                .fontWeight(.bold)

            Text(String(localized: "Reach your tmux from anywhere, with nothing to set up"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(.top, 20)
    }

    private var featuresSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            FeatureRow(
                icon: "wifi",
                title: String(localized: "No VPN or Domain"),
                description: String(localized: "Run reattachd init --anywhere and scan the QR code")
            )

            FeatureRow(
                icon: "lock.fill",
                title: String(localized: "End-to-End Encrypted"),
                description: String(localized: "Only your iPhone and your machine hold the keys. The relay can't read what passes through it.")
            )

            FeatureRow(
                icon: "server.rack",
                title: String(localized: "Up to \(PurchaseManager.relayMachineLimit) Servers"),
                description: String(localized: "One subscription covers up to \(PurchaseManager.relayMachineLimit) machines")
            )
        }
        .padding()
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var purchaseSection: some View {
        VStack(spacing: 16) {
            Button {
                guard !purchaseManager.isLoading else { return }
                Task {
                    if await purchaseManager.purchaseRelay() {
                        dismiss()
                        onSubscribed()
                    }
                }
            } label: {
                Group {
                    if purchaseManager.isLoading {
                        ProgressView()
                            .tint(.white)
                    } else if purchaseManager.isRelayTrialAvailable {
                        Text(String(localized: "Try Free for 1 Month"))
                    } else {
                        Text(String(localized: "Subscribe"))
                    }
                }
                .frame(maxWidth: .infinity)
                .padding()
            }
            .buttonStyle(.borderedProminent)
            .disabled(purchaseManager.relayProduct == nil)

            if let price = purchaseManager.relayPrice {
                Text(purchaseManager.isRelayTrialAvailable
                     ? String(localized: "Free for 1 month, then \(price) per month. Cancel anytime.")
                     : String(localized: "\(price) per month. Cancel anytime."))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button {
                Task {
                    await purchaseManager.restore()
                    if purchaseManager.isRelaySubscribed {
                        dismiss()
                        onSubscribed()
                    }
                }
            } label: {
                Text(String(localized: "Restore Purchase"))
                    .font(.footnote)
            }
            .disabled(purchaseManager.isLoading)

            HStack(spacing: 16) {
                Link(String(localized: "Terms of Use"),
                     destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                Link(String(localized: "Privacy Policy"),
                     destination: URL(string: "https://reattach.tmux.kumabook.tokyo/privacy.html")!)
            }
            .font(.caption)
        }
    }
}

#Preview {
    RelaySubscriptionView()
}
