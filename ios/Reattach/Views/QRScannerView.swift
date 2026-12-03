//
//  QRScannerView.swift
//  Reattach
//

import SwiftUI
import AVFoundation
import WebKit
import ReattachNoise

struct ScannedServer: Identifiable {
    let id = UUID()
    let serverURL: String
    let setupToken: String
    var relay: RelayPairing? = nil
}

struct QRScannerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var isScanning = true
    @State private var cameraUnavailable = false
    @State private var isRegistering = false
    @State private var errorMessage: String?
    @State private var showError = false
    @State private var showCloudflareAuth = false
    @State private var scannedServer: ScannedServer?
    @State private var pendingServerURL: String?
    @State private var pendingSetupToken: String?
    @State private var serverName: String = ""
    @State private var cfAccessClientId: String = ""
    @State private var cfAccessClientSecret: String = ""
    @State private var pendingRelay: (pairing: RelayPairing, setupToken: String)?
    @State private var showRelaySubscription = false
    @State private var relaySubscribed = false
    @State private var pendingOwnRelay: (pairing: RelayPairing, setupToken: String)?
    @State private var purchaseManager = PurchaseManager.shared
    /// Runs once the sheet on screen has gone, so a follow-up sheet or alert isn't dropped mid-dismissal.
    @State private var afterSheetDismissal: (() -> Void)?

    var body: some View {
        NavigationStack {
            ZStack {
                QRCodeScannerRepresentable(
                    isScanning: $isScanning,
                    onCodeScanned: handleScannedCode,
                    onCameraUnavailable: { cameraUnavailable = true }
                )
                .ignoresSafeArea()

                if cameraUnavailable {
                    ContentUnavailableView {
                        Label(String(localized: "Camera Unavailable"), systemImage: "camera.fill")
                    } description: {
                        Text(String(localized: "Allow camera access for Reattach in Settings to scan the QR code."))
                    } actions: {
                        Button(String(localized: "Open Settings")) {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .foregroundStyle(.white)
                }

                VStack {
                    Spacer()

                    if isRegistering {
                        VStack(spacing: 12) {
                            ProgressView()
                                .scaleEffect(1.5)
                            Text(String(localized: "Registering device..."))
                                .font(.headline)
                        }
                        .padding(32)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                    }

                    Spacer()

                    VStack(spacing: 12) {
                        Text(String(localized: "Scan QR code from your PC"))
                            .font(.headline)
                            .foregroundStyle(.white)

                        Text(String(localized: "Run this command on your computer:"))
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.8))

                        Text(verbatim: "reattachd init")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(.white.opacity(0.2), in: RoundedRectangle(cornerRadius: 6))

                        Link(destination: URL(string: "https://reattach.tmux.kumabook.tokyo/setup.html")!) {
                            Text(String(localized: "Setup guide"))
                                .font(.caption)
                                .foregroundStyle(.blue)
                        }
                    }
                    .padding()
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
                    .padding(.bottom, 50)
                }
            }
            .navigationTitle(String(localized: "Scan QR Code"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black.opacity(0.7), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel"), systemImage: "xmark") {
                        dismiss()
                    }
                }
            }
            .alert(String(localized: "Error"), isPresented: $showError) {
                Button(String(localized: "OK")) {
                    isScanning = true
                }
            } message: {
                Text(errorMessage ?? String(localized: "Unknown error"))
            }
            .sheet(item: $scannedServer, onDismiss: runAfterSheetDismissal) { server in
                ServerConfirmView(
                    serverURL: server.serverURL,
                    serverName: $serverName,
                    cfAccessClientId: $cfAccessClientId,
                    cfAccessClientSecret: $cfAccessClientSecret,
                    showsCloudflareAccess: server.relay == nil,
                    usesAnywhere: server.relay?.url.isAnywhereRelay == true,
                    usesOwnRelay: server.relay?.url.isOwnRelay == true,
                    onRegister: {
                        afterSheetDismissal = {
                            if let relay = server.relay, relay.url.isOwnRelay, !purchaseManager.isPro {
                                pendingOwnRelay = (relay, server.setupToken)
                                return
                            }
                            if let relay = server.relay {
                                registerRelayDevice(relay, setupToken: server.setupToken)
                                return
                            }
                            pendingServerURL = server.serverURL
                            pendingSetupToken = server.setupToken
                            registerDevice(serverURL: server.serverURL, setupToken: server.setupToken)
                        }
                        scannedServer = nil
                    },
                    onCancel: {
                        scannedServer = nil
                        serverName = ""
                        cfAccessClientId = ""
                        cfAccessClientSecret = ""
                        isScanning = true
                    }
                )
            }
            .sheet(isPresented: Binding(get: { pendingOwnRelay != nil }, set: { if !$0 { finishOwnRelayUpgrade() } })) {
                UpgradeView()
            }
            .sheet(isPresented: $showRelaySubscription, onDismiss: {
                guard let pending = pendingRelay else { return }
                pendingRelay = nil
                if relaySubscribed {
                    relaySubscribed = false
                    registerRelayDevice(pending.pairing, setupToken: pending.setupToken, justSubscribed: true)
                } else {
                    isScanning = true
                }
            }) {
                RelaySubscriptionView {
                    relaySubscribed = true
                }
            }
            .fullScreenCover(isPresented: $showCloudflareAuth) {
                if let serverURL = pendingServerURL {
                    CloudflareAuthView(
                        serverURL: serverURL,
                        onAuthenticated: {
                            showCloudflareAuth = false
                            if let url = pendingServerURL, let token = pendingSetupToken {
                                registerDevice(serverURL: url, setupToken: token)
                            }
                        },
                        onCancel: {
                            showCloudflareAuth = false
                            isScanning = true
                        }
                    )
                }
            }
        }
    }

    private func handleScannedCode(_ code: String) {
        guard isScanning else { return }
        isScanning = false

        guard let url = URL(string: code),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let setupToken = components.queryItems?.first(where: { $0.name == "setup_token" })?.value
        else {
            errorMessage = String(localized: "Invalid QR code format")
            showError = true
            return
        }

        var baseComponents = components
        baseComponents.queryItems = nil
        guard let baseURL = baseComponents.url?.absoluteString else {
            errorMessage = String(localized: "Invalid server URL")
            showError = true
            return
        }

        serverName = URL(string: baseURL)?.host ?? baseURL
        if ["wss", "ws"].contains(components.scheme?.lowercased() ?? "") {
            guard let relay = RelayPairing(components: components) else {
                errorMessage = String(localized: "Invalid QR code format")
                showError = true
                return
            }
            if let name = components.queryItems?.first(where: { $0.name == "name" })?.value, !name.isEmpty {
                serverName = name
            }
            scannedServer = ScannedServer(serverURL: relay.url.absoluteString, setupToken: setupToken, relay: relay)
            return
        }
        scannedServer = ScannedServer(serverURL: baseURL, setupToken: setupToken)
    }

    private func runAfterSheetDismissal() {
        let action = afterSheetDismissal
        afterSheetDismissal = nil
        action?()
    }

    private func finishOwnRelayUpgrade() {
        guard let pending = pendingOwnRelay else { return }
        pendingOwnRelay = nil
        if purchaseManager.isPro {
            registerRelayDevice(pending.pairing, setupToken: pending.setupToken)
        } else {
            isScanning = true
        }
    }

    private func registerRelayDevice(_ relay: RelayPairing, setupToken: String, justSubscribed: Bool = false) {
        isRegistering = true
        Task {
            do {
                let serverConfig = try await RelayConnections.shared.pair(
                    relay, setupToken: setupToken, deviceName: UIDevice.current.name, justSubscribed: justSubscribed,
                    serverName: serverName.isEmpty ? (relay.url.host ?? relay.url.absoluteString) : serverName)
                ServerConfigManager.shared.addServer(serverConfig)
                ServerConfigManager.shared.setActiveServer(serverConfig.id)
                AppDelegate.shared?.setupNotifications()
                AppDelegate.shared?.registerDeviceTokenWithServer()
                dismiss()
            } catch NoiseChannelError.subscriptionRequired {
                isRegistering = false
                pendingRelay = (relay, setupToken)
                showRelaySubscription = true
            } catch {
                isRegistering = false
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }

    private func registerDevice(serverURL: String, setupToken: String) {
        isRegistering = true

        Task {
            do {
                let deviceName = UIDevice.current.name
                let registerURL = URL(string: "\(serverURL)/register")!

                let config = URLSessionConfiguration.default
                config.httpCookieAcceptPolicy = .always
                config.httpShouldSetCookies = true
                config.httpCookieStorage = .shared
                let delegate = NonRedirectingDelegate()
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

                var request = URLRequest(url: registerURL)
                request.httpMethod = "POST"
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpShouldHandleCookies = true

                if !cfAccessClientId.isEmpty && !cfAccessClientSecret.isEmpty {
                    request.setValue(cfAccessClientId, forHTTPHeaderField: "CF-Access-Client-Id")
                    request.setValue(cfAccessClientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
                }

                let body = ["setup_token": setupToken, "device_name": deviceName]
                request.httpBody = try JSONEncoder().encode(body)

                let (data, response) = try await session.data(for: request)

                guard let httpResponse = response as? HTTPURLResponse else {
                    throw NSError(domain: "Reattach", code: -1, userInfo: [NSLocalizedDescriptionKey: String(localized: "Invalid response")])
                }

                if let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type"),
                   contentType.contains("text/html") {
                    await MainActor.run {
                        isRegistering = false
                        showCloudflareAuth = true
                    }
                    return
                }

                if httpResponse.statusCode == 302 || httpResponse.statusCode == 303 || httpResponse.statusCode == 405 {
                    await MainActor.run {
                        isRegistering = false
                        showCloudflareAuth = true
                    }
                    return
                }

                guard httpResponse.statusCode == 200 else {
                    struct RegisterError: Decodable {
                        let error: String
                        let code: String
                    }
                    if let errorResponse = try? JSONDecoder().decode(RegisterError.self, from: data) {
                        throw NSError(domain: "Reattach", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: errorResponse.error])
                    }
                    throw NSError(domain: "Reattach", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: String(localized: "Registration failed: \(httpResponse.statusCode)")])
                }

                struct RegisterResponse: Decodable {
                    let device_id: String
                    let device_token: String
                }

                let registerResponse = try JSONDecoder().decode(RegisterResponse.self, from: data)
                let finalServerName = serverName.isEmpty ? (URL(string: serverURL)?.host ?? serverURL) : serverName

                let serverConfig = ServerConfig(
                    serverURL: serverURL,
                    deviceToken: registerResponse.device_token,
                    deviceId: registerResponse.device_id,
                    deviceName: deviceName,
                    serverName: finalServerName,
                    registeredAt: Date(),
                    cfAccessClientId: cfAccessClientId.isEmpty ? nil : cfAccessClientId,
                    cfAccessClientSecret: cfAccessClientSecret.isEmpty ? nil : cfAccessClientSecret
                )

                await MainActor.run {
                    ServerConfigManager.shared.addServer(serverConfig)
                    ServerConfigManager.shared.setActiveServer(serverConfig.id)
                    AppDelegate.shared?.setupNotifications()
                    AppDelegate.shared?.registerDeviceTokenWithServer()
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    isRegistering = false
                    errorMessage = error.localizedDescription
                    showError = true
                }
            }
        }
    }
}

struct ServerConfirmView: View {
    let serverURL: String
    @Binding var serverName: String
    @Binding var cfAccessClientId: String
    @Binding var cfAccessClientSecret: String
    var showsCloudflareAccess = true
    var usesAnywhere = false
    var usesOwnRelay = false
    let onRegister: () -> Void
    let onCancel: () -> Void

    @State private var showCloudflareFields = false
    @State private var purchaseManager = PurchaseManager.shared

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(String(localized: "Name")) {
                        TextField(String(localized: "Server Name"), text: $serverName)
                            .multilineTextAlignment(.trailing)
                    }
                    LabeledContent(String(localized: "URL"), value: serverURL)
                } header: {
                    Text(String(localized: "Server"))
                } footer: {
                    if let relayNote {
                        Text(relayNote)
                    }
                }

                if showsCloudflareAccess {
                    Section {
                        Toggle(String(localized: "Use Service Token"), isOn: $showCloudflareFields)

                        if showCloudflareFields {
                            TextField(String(localized: "Client ID"), text: $cfAccessClientId)
                                .textContentType(.username)
                                .autocapitalization(.none)
                                .autocorrectionDisabled()
                            SecureField(String(localized: "Client Secret"), text: $cfAccessClientSecret)
                                .textContentType(.password)
                        }
                    } header: {
                        Text(String(localized: "Cloudflare Access"))
                    } footer: {
                        Text(String(localized: "Enable this if your server uses Cloudflare Access with Service Token authentication."))
                    }
                }

                Section {
                    Button(action: onRegister) {
                        HStack {
                            Spacer()
                            Text(String(localized: "Register Device"))
                                .fontWeight(.semibold)
                            Spacer()
                        }
                    }
                    .disabled(showCloudflareFields && (cfAccessClientId.isEmpty || cfAccessClientSecret.isEmpty))
                }
            }
            .navigationTitle(String(localized: "Add Server"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel"), action: onCancel)
                }
            }
        }
    }
}

extension ServerConfirmView {
    private var relayNote: String? {
        if usesOwnRelay {
            return purchaseManager.isPro ? nil : String(localized: "Connects through your own relay, which Reattach Pro unlocks.")
        }
        guard usesAnywhere, !purchaseManager.isRelaySubscribed else { return nil }
        return purchaseManager.isRelayTrialAvailable
            ? String(localized: "Connects through Reattach Anywhere, a subscription in this app. The first month is free.")
            : String(localized: "Connects through Reattach Anywhere, a subscription in this app.")
    }
}

struct CloudflareAuthView: View {
    let serverURL: String
    let onAuthenticated: () -> Void
    let onCancel: () -> Void
    @State private var isLoading = true

    var body: some View {
        NavigationStack {
            ZStack {
                CloudflareWebView(
                    url: URL(string: serverURL)!,
                    isLoading: $isLoading,
                    onAuthenticated: onAuthenticated
                )

                if isLoading {
                    ProgressView()
                }
            }
            .navigationTitle(String(localized: "Sign In"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Cancel"), systemImage: "xmark") {
                        onCancel()
                    }
                }
            }
        }
    }
}

struct CloudflareWebView: UIViewRepresentable {
    let url: URL
    @Binding var isLoading: Bool
    let onAuthenticated: () -> Void

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    class Coordinator: NSObject, WKNavigationDelegate {
        let parent: CloudflareWebView
        private var hasCheckedAuth = false

        init(_ parent: CloudflareWebView) {
            self.parent = parent
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.isLoading = true
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.isLoading = false

            if let currentURL = webView.url,
               currentURL.host == parent.url.host {
                webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                    for cookie in cookies {
                        HTTPCookieStorage.shared.setCookie(cookie)
                    }

                    let hasCFAuth = cookies.contains { $0.name == "CF_Authorization" }
                    if hasCFAuth && !self.hasCheckedAuth {
                        self.hasCheckedAuth = true
                        DispatchQueue.main.async {
                            self.parent.onAuthenticated()
                        }
                    }
                }
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            parent.isLoading = false
        }
    }
}

struct QRCodeScannerRepresentable: UIViewControllerRepresentable {
    @Binding var isScanning: Bool
    let onCodeScanned: (String) -> Void
    let onCameraUnavailable: () -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {
        if isScanning {
            uiViewController.startScanning()
        } else {
            uiViewController.stopScanning()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onCodeScanned: onCodeScanned, onCameraUnavailable: onCameraUnavailable)
    }

    class Coordinator: NSObject, QRScannerViewControllerDelegate {
        let onCodeScanned: (String) -> Void
        let onCameraUnavailable: () -> Void

        init(onCodeScanned: @escaping (String) -> Void, onCameraUnavailable: @escaping () -> Void) {
            self.onCodeScanned = onCodeScanned
            self.onCameraUnavailable = onCameraUnavailable
        }

        func didScanCode(_ code: String) {
            onCodeScanned(code)
        }

        func cameraUnavailable() {
            onCameraUnavailable()
        }
    }
}

protocol QRScannerViewControllerDelegate: AnyObject {
    func didScanCode(_ code: String)
    func cameraUnavailable()
}

class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    weak var delegate: QRScannerViewControllerDelegate?

    private var captureSession: AVCaptureSession?
    private var previewLayer: AVCaptureVideoPreviewLayer?

    override func viewDidLoad() {
        super.viewDidLoad()
        print("CAMDBG status=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue) default=\(String(describing: AVCaptureDevice.default(for: .video)))")
        for name in [AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification, AVCaptureSession.interruptionEndedNotification, AVCaptureSession.didStartRunningNotification, AVCaptureSession.didStopRunningNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { n in print("CAMDBG \(n.name.rawValue) \(n.userInfo ?? [:])") }
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setupCamera()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [weak self] in
                    if granted {
                        self?.setupCamera()
                    } else {
                        self?.delegate?.cameraUnavailable()
                    }
                }
            }
        default:
            delegate?.cameraUnavailable()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        print("CAMDBG layout bounds=\(view.bounds) layer=\(previewLayer != nil)")
        previewLayer?.frame = view.bounds
    }

    private func setupCamera() {
        let session = AVCaptureSession()

        guard let videoCaptureDevice = AVCaptureDevice.default(for: .video),
              let videoInput = try? AVCaptureDeviceInput(device: videoCaptureDevice),
              session.canAddInput(videoInput)
        else {
            print("CAMDBG setup failed device=\(String(describing: AVCaptureDevice.default(for: .video)))")
            delegate?.cameraUnavailable()
            return
        }

        session.addInput(videoInput)

        let metadataOutput = AVCaptureMetadataOutput()
        if session.canAddOutput(metadataOutput) {
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            metadataOutput.metadataObjectTypes = [.qr]
        }

        let previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.frame = view.bounds
        previewLayer.videoGravity = .resizeAspectFill
        view.layer.addSublayer(previewLayer)

        self.captureSession = session
        self.previewLayer = previewLayer

        startScanning()
    }

    func startScanning() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.captureSession?.startRunning()
            print("CAMDBG startRunning running=\(String(describing: self?.captureSession?.isRunning)) interrupted=\(String(describing: self?.captureSession?.isInterrupted))")
        }
    }

    func stopScanning() {
        print("CAMDBG stopScanning")
        captureSession?.stopRunning()
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let metadataObject = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let code = metadataObject.stringValue
        else {
            return
        }

        AudioServicesPlaySystemSound(SystemSoundID(kSystemSoundID_Vibrate))
        delegate?.didScanCode(code)
    }
}

class NonRedirectingDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Don't follow redirects - return nil to stop the redirect
        completionHandler(nil)
    }
}

#Preview {
    QRScannerView()
}
