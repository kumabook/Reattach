//
//  ContentView.swift
//  Reattach
//

import SwiftUI

struct ContentView: View {
    var api = ReattachAPI.shared
    @State private var configManager = ServerConfigManager.shared
    @State private var isCheckingAuth = true
    @State private var showCloudflareAuth = false
    @State private var showQRScanner = false
    @State private var showServiceTokenError = false

    var body: some View {
        Group {
            if !configManager.isConfigured {
                SetupView(onTryDemo: { configManager.enableDemoMode() })
            } else if isCheckingAuth && !configManager.isDemoMode {
                ProgressView(String(localized: "Connecting..."))
            } else {
                SessionListView()
            }
        }
        .task {
            if configManager.isConfigured {
                await checkAuthentication()
            }
        }
        .onChange(of: configManager.isConfigured) { _, isConfigured in
            if isConfigured {
                Task {
                    await checkAuthentication()
                }
            }
        }
        .onChange(of: api.authErrorType) { _, errorType in
            guard let errorType else { return }
            switch errorType {
            case .cloudflareExpired:
                // Service Tokenが設定されている場合は自動で認証されるのでWebViewは不要
                if let server = configManager.activeServer,
                   let clientId = server.cfAccessClientId,
                   let clientSecret = server.cfAccessClientSecret,
                   !clientId.isEmpty, !clientSecret.isEmpty {
                    api.clearAuthError()
                } else {
                    showCloudflareAuth = true
                }
            case .cloudflareServiceTokenInvalid:
                showServiceTokenError = true
            case .deviceTokenInvalid:
                showQRScanner = true
            }
        }
        .fullScreenCover(isPresented: $showCloudflareAuth) {
            CloudflareAuthWebView(api: api, isPresented: $showCloudflareAuth)
                .onDisappear {
                    api.clearAuthError()
                    NotificationCenter.default.post(name: .authenticationRestored, object: nil)
                }
        }
        .sheet(isPresented: $showQRScanner) {
            QRScannerView()
                .onDisappear {
                    api.clearAuthError()
                    NotificationCenter.default.post(name: .authenticationRestored, object: nil)
                }
        }
        .alert(String(localized: "Service Token Error"), isPresented: $showServiceTokenError) {
            Button(String(localized: "OK")) {
                api.clearAuthError()
            }
        } message: {
            Text(String(localized: "Cloudflare Access denied. Please check your Service Token credentials in server settings."))
        }
    }

    private func checkAuthentication() async {
        do {
            try await withTimeout(seconds: 5) {
                _ = try await api.listSessions()
            }
            AppDelegate.shared?.registerDeviceTokenWithServer()
        } catch {
            print("Auth check failed: \(error)")
        }
        isCheckingAuth = false
    }

    private func withTimeout<T>(seconds: Double, operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw URLError(.timedOut)
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}

struct SetupView: View {
    var onTryDemo: () -> Void
    @State private var path: [SetupStep] = []

    var body: some View {
        NavigationStack(path: $path) {
            SetupWelcomeView(
                onHome: { path.append(.commands(.lan)) },
                onTheGo: { path.append(.onTheGo) },
                onTryDemo: onTryDemo
            )
            .navigationDestination(for: SetupStep.self) { step in
                switch step {
                case .onTheGo:
                    SetupOnTheGoView { path.append(.commands($0)) }
                case .commands(let connection):
                    SetupCommandView(connection: connection)
                }
            }
        }
    }
}

enum SetupStep: Hashable {
    case onTheGo
    case commands(SetupConnection)
}

enum SetupConnection: Hashable {
    case lan, anywhere, tailscale, cloudflare

    var initCommand: String {
        switch self {
        case .lan: "reattachd init --lan"
        case .anywhere: "reattachd init --anywhere"
        case .tailscale: "reattachd init"
        case .cloudflare: "reattachd init --url https://your-host"
        }
    }

    var note: String? {
        switch self {
        case .lan:
            String(localized: "Keep this iPhone on the same Wi-Fi as the computer.")
        case .cloudflare:
            String(localized: "Replace https://your-host with your tunnel's HTTPS address.")
        case .anywhere, .tailscale:
            nil
        }
    }
}

private struct SetupWelcomeView: View {
    let onHome: () -> Void
    let onTheGo: () -> Void
    let onTryDemo: () -> Void

    var body: some View {
        SetupPage {
            VStack(spacing: 12) {
                Image(systemName: "terminal.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(.tint)
                Text(verbatim: "Reattach")
                    .font(.largeTitle.bold())
                Text(String(localized: "Your tmux, from your phone."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 32)

            VStack(alignment: .leading, spacing: 12) {
                Text(String(localized: "Where will you use it?"))
                    .font(.headline)
                SetupChoice(
                    title: String(localized: "At home only"),
                    detail: String(localized: "While this iPhone is on the same Wi-Fi as the computer. The quickest way to try Reattach."),
                    action: onHome
                )
                SetupChoice(
                    title: String(localized: "On the go too"),
                    detail: String(localized: "Also reach the computer over mobile data or other Wi-Fi."),
                    action: onTheGo
                )
            }

            Button(String(localized: "Try Demo Mode"), action: onTryDemo)
                .frame(maxWidth: .infinity)
        }
    }
}

private struct SetupOnTheGoView: View {
    let onChoose: (SetupConnection) -> Void
    @State private var purchaseManager = PurchaseManager.shared

    var body: some View {
        SetupPage {
            Text(String(localized: "How do you want to connect?"))
                .font(.title2.bold())
                .padding(.top, 16)
            SetupChoice(
                title: String(localized: "Use Reattach Anywhere"),
                detail: anywhereDetail,
                action: { onChoose(.anywhere) }
            )
            SetupChoice(
                title: String(localized: "Use Tailscale"),
                detail: String(localized: "If you use Tailscale. Install it on the computer and this iPhone, and turn on HTTPS certificates in the Tailscale admin console."),
                action: { onChoose(.tailscale) }
            )
            SetupChoice(
                title: String(localized: "Use your own domain"),
                detail: String(localized: "Serve reattachd over HTTPS with Cloudflare Tunnel or another proxy."),
                action: { onChoose(.cloudflare) }
            )
        }
        .setupNavigationTitle()
    }

    private var anywhereDetail: String {
        let summary = String(localized: "Reattach's service for reaching your computer on the go. No VPN or domain needed. Traffic passes through Reattach's servers, but it's encrypted, so its contents can't be seen.")
        let pricing = purchaseManager.relayPrice.map {
            String(localized: "First month free, then \($0) per month.")
        } ?? String(localized: "First month free.")
        return "\(summary)\n\(pricing)"
    }
}

private struct SetupCommandView: View {
    let connection: SetupConnection
    @State private var platform = SetupPlatform.macOS
    @State private var copied = false
    @State private var showQRScanner = false
    @State private var showSubscription = false
    @State private var purchaseManager = PurchaseManager.shared

    var body: some View {
        SetupPage {
            VStack(alignment: .leading, spacing: 12) {
                stepTitle(1, String(localized: "Run this on the computer running tmux"))
                    .padding(.top, 16)
                Picker(String(localized: "Platform"), selection: $platform) {
                    ForEach(SetupPlatform.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                commandBlock
                if let note = connection.note {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Link(String(localized: "Setup guide"),
                     destination: URL(string: "https://reattach.tmux.kumabook.tokyo/setup.html")!)
                    .font(.footnote)
            }

            VStack(alignment: .leading, spacing: 12) {
                stepTitle(2, String(localized: "Scan the QR code it shows"))
                Button {
                    showQRScanner = true
                } label: {
                    Label(String(localized: "Scan QR Code to Connect"), systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
            }

            if connection == .anywhere {
                subscriptionRow
            }
        }
        .setupNavigationTitle()
        .sheet(isPresented: $showQRScanner) {
            QRScannerView()
        }
        .sheet(isPresented: $showSubscription) {
            RelaySubscriptionView()
        }
    }

    private var commands: String {
        "\(platform.installCommand)\n\(connection.initCommand)"
    }

    @ViewBuilder private var subscriptionRow: some View {
        if purchaseManager.isRelaySubscribed {
            Label(String(localized: "Reattach Anywhere: Subscribed"), systemImage: "checkmark.seal.fill")
                .font(.subheadline)
                .foregroundStyle(.green)
                .frame(maxWidth: .infinity)
        } else {
            Button {
                showSubscription = true
            } label: {
                Text(String(localized: "Subscribe or Restore Reattach Anywhere"))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.bordered)
        }
    }

    private func stepTitle(_ number: Int, _ title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(number, format: .number)
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .frame(width: 24, height: 24)
                .background(.tint, in: Circle())
            Text(title).font(.headline)
        }
    }

    private var commandBlock: some View {
        HStack(alignment: .top) {
            Text(verbatim: commands)
                .font(.system(.footnote, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                UIPasteboard.general.string = commands
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(2))
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .accessibilityLabel(copied ? String(localized: "Copied") : String(localized: "Copy"))
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
    }
}

private extension View {
    func setupNavigationTitle() -> some View {
        navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Label {
                        Text(verbatim: "Reattach").font(.headline)
                    } icon: {
                        Image(systemName: "terminal.fill").foregroundStyle(.tint)
                    }
                    .labelStyle(.titleAndIcon)
                }
            }
    }
}

private struct SetupPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                content
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct SetupChoice: View {
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text(detail)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
    }
}

enum SetupPlatform: String, CaseIterable, Identifiable {
    case macOS, linux

    var id: Self { self }

    var title: String {
        switch self {
        case .macOS: "macOS"
        case .linux: "Linux"
        }
    }

    var installCommand: String {
        switch self {
        case .macOS:
            "brew install kumabook/reattach/reattachd"
        case .linux:
            "curl -fsSL https://raw.githubusercontent.com/kumabook/Reattach/main/install.sh | sh"
        }
    }
}

#Preview("Content") {
    ContentView()
}

#Preview("Setup") {
    SetupView(onTryDemo: {})
}
