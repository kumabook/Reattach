//
//  ReattachAPI.swift
//  Reattach
//

import Foundation
import Observation
import ReattachNoise

enum AuthErrorType {
    case cloudflareExpired
    case cloudflareServiceTokenInvalid
    case deviceTokenInvalid
}

enum APIError: LocalizedError {
    case invalidURL
    case networkError(Error)
    case serverError(String)
    case decodingError(Error)
    case unauthorized(AuthErrorType)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return String(localized: "Invalid URL")
        case .networkError(let error):
            return String(localized: "Network error: \(error.localizedDescription)")
        case .serverError(let message):
            return String(localized: "Server error: \(message)")
        case .decodingError(let error):
            return String(localized: "Decoding error: \(error.localizedDescription)")
        case .unauthorized(let type):
            switch type {
            case .cloudflareExpired:
                return String(localized: "Session expired - please sign in again")
            case .cloudflareServiceTokenInvalid:
                return String(localized: "Cloudflare Access denied - please check your Service Token credentials")
            case .deviceTokenInvalid:
                return String(localized: "Device not registered - please scan QR code again")
            }
        }
    }
}

@MainActor
@Observable
class ReattachAPI {
    static let shared = ReattachAPI()

    var isAuthenticated: Bool = false
    var authErrorType: AuthErrorType?

    private let configuredServer: ServerConfig?
    private var server: ServerConfig? { configuredServer ?? ServerConfigManager.shared.activeServer }

    var baseURL: String { server?.serverURL ?? "" }

    var deviceToken: String? {
        server?.deviceToken
    }

    var cfAccessClientId: String? {
        server?.cfAccessClientId
    }

    var cfAccessClientSecret: String? {
        server?.cfAccessClientSecret
    }

    var isConfigured: Bool {
        ServerConfigManager.shared.isConfigured
    }

    var isDemoMode: Bool {
        configuredServer == nil && ServerConfigManager.shared.isDemoMode
    }

    private let session: URLSession
    private var demoInputHistory: [String: [String]] = [:]
    private var windowCreationFixtureSessions: [Session]?

    static var usesWindowCreationUITestFixture: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-window-create-ui-fixture")
        #else
        false
        #endif
    }

    init(server: ServerConfig? = nil, session: URLSession? = nil) {
        configuredServer = server
        let config = URLSessionConfiguration.default
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        config.httpCookieStorage = .shared
        if server != nil {
            config.timeoutIntervalForRequest = 8
            config.timeoutIntervalForResource = 12
        }
        self.session = session ?? URLSession(configuration: config)
    }

    func clearAuthError() {
        authErrorType = nil
    }

    func listSessions() async throws -> [Session] {
        if isDemoMode {
            return windowCreationFixtureSessions ?? (StoreScreenshot.isActive ? Self.storeSessions : Self.demoSessions)
        }
        let data = try await request(path: "/sessions", method: "GET")
        return try JSONDecoder().decode([Session].self, from: data)
    }

    func permissionAttention() async throws -> [PermissionAttention] {
        if isDemoMode {
            let entries = PermissionStatus.uiTestEntries
            if PermissionStatus.usesUITestFixture,
               ProcessInfo.processInfo.arguments.contains("-permission-complete-fixture") {
                return entries.filter { demoInputHistory[$0.target, default: []].isEmpty }
            }
            return entries
        }
        let data = try await request(path: "/attention", method: "GET")
        return try JSONDecoder().decode([PermissionAttention].self, from: data)
    }

    func createSession(name: String, cwd: String) async throws -> String {
        let body = CreateSessionRequest(name: name, cwd: cwd)
        let data = try await request(path: "/sessions", method: "POST", body: body)
        return try JSONDecoder().decode(CreatedTarget.self, from: data).target
    }

    func createWindow(target: String, cwd: String) async throws -> String {
        if isDemoMode, Self.usesWindowCreationUITestFixture {
            var sessions = windowCreationFixtureSessions ?? Self.demoSessions
            guard let index = sessions.firstIndex(where: { $0.windows.contains { $0.panes.contains { $0.target == target } } }) else {
                throw APIError.serverError("Unknown fixture target")
            }
            let session = sessions[index]
            let windowIndex = (session.windows.map(\.index).max() ?? 0) + 1
            let createdTarget = "\(session.name):\(windowIndex).0"
            let pane = Pane(index: 0, active: true, target: createdTarget, currentPath: cwd)
            let window = Window(index: windowIndex, name: "created-window", active: true, panes: [pane])
            sessions[index] = Session(name: session.name, attached: session.attached, windows: session.windows + [window])
            windowCreationFixtureSessions = sessions
            return createdTarget
        }
        let data = try await request(path: "/windows", method: "POST", body: CreateWindowRequest(target: target, cwd: cwd, independent: !ServerConfigManager.shared.synchronizesSelection))
        return try JSONDecoder().decode(CreatedTarget.self, from: data).target
    }

    func splitPane(target: String, direction: PaneSplitDirection) async throws -> String {
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
        let body = SplitPaneRequest(direction: direction, independent: !ServerConfigManager.shared.synchronizesSelection)
        let data = try await request(path: "/panes/\(encodedTarget)/split", method: "POST", body: body)
        return try JSONDecoder().decode(CreatedTarget.self, from: data).target
    }

    func selectPane(target: String) async throws {
        if isDemoMode { return }
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
        _ = try await request(path: "/panes/\(encodedTarget)/select", method: "POST")
    }

    func sendInput(target: String, text: String) async throws {
        if isDemoMode {
            var history = demoInputHistory[target] ?? []
            history.append(text)
            demoInputHistory[target] = history
            return
        }
        let body = SendInputRequest(text: text)
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
        _ = try await request(path: "/panes/\(encodedTarget)/input", method: "POST", body: body)
    }

    func sendEscape(target: String) async throws {
        if isDemoMode { return }
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
        _ = try await request(path: "/panes/\(encodedTarget)/escape", method: "POST")
    }

    func getOutput(target: String, lines: Int = 200) async throws -> String {
        if isDemoMode {
            let baseOutput: String
            if PermissionStatus.usesUITestFixture,
               ProcessInfo.processInfo.arguments.contains("-permission-store-fixture") {
                baseOutput = """
                Would you like to run the following command?
                $ npm test

                › 1. Yes, proceed (y)
                  2. Yes, allow npm test (p)
                  3. No, go back (esc)
                """
            } else if PermissionStatus.usesUITestFixture,
               ProcessInfo.processInfo.arguments.contains("-permission-scroll-fixture") {
                baseOutput = (1...12).map { index in
                    "\(index == 1 ? "›" : " ") \(index). " + String(repeating: "Long option for testing whole-card scrolling. ", count: 4)
                }.joined(separator: "\n")
            } else if PermissionStatus.usesUITestFixture,
               ProcessInfo.processInfo.arguments.contains("-permission-choice-fixture") {
                baseOutput = """
                Would you like to run the following command?
                Environment: local
                Reason: Build the app
                $ xcodebuild -project App.xcodeproj

                › 1. Yes, proceed (y)
                  2. Yes, and don't ask again for commands that start with `xcodebuild
                  -project App.xcodeproj` (p)
                  3. No, and tell Codex what to do differently (esc)

                Press enter to confirm or esc to cancel
                """
            } else {
                baseOutput = Self.demoOutput(for: target)
            }
            let history = demoInputHistory[target] ?? []
            if history.isEmpty {
                return baseOutput
            }
            return baseOutput + Self.demoResponse(for: history)
        }
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
        let data = try await request(path: "/panes/\(encodedTarget)/output?lines=\(lines)", method: "GET")
        let response = try JSONDecoder().decode(OutputResponse.self, from: data)
        return response.output
    }

    func makeSessionListWebSocket() throws -> any PaneStreamSocket {
        if let server, server.isRelay { return relayStream(server, path: "/sessions/stream") }
        guard var components = URLComponents(string: baseURL + "/sessions/stream") else {
            throw APIError.invalidURL
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: throw APIError.invalidURL
        }
        guard let url = components.url else { throw APIError.invalidURL }
        var request = URLRequest(url: url)
        applyAuthenticationHeaders(to: &request)
        return session.webSocketTask(with: request)
    }

    func makePaneWebSocket(target: String, lines: Int = 500, independent: Bool = false) throws -> any PaneStreamSocket {
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
        if let server, server.isRelay {
            return relayStream(server, path: "/panes/\(encodedTarget)/stream?lines=\(lines)&independent=\(independent)")
        }
        guard var components = URLComponents(string: baseURL + "/panes/\(encodedTarget)/stream?lines=\(lines)&independent=\(independent)") else {
            throw APIError.invalidURL
        }

        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        default: throw APIError.invalidURL
        }

        guard let url = components.url else {
            throw APIError.invalidURL
        }

        var request = URLRequest(url: url)
        applyAuthenticationHeaders(to: &request)
        return session.webSocketTask(with: request)
    }

    func deletePane(target: String) async throws {
        if isDemoMode { return }
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target
        _ = try await request(path: "/panes/\(encodedTarget)", method: "DELETE")
    }

    func paneActivity() async throws -> [PaneActivity] {
        try JSONDecoder().decode([PaneActivity].self, from: await request(path: "/activity", method: "GET"))
    }

    func markActivityRead(_ entry: PaneActivity) async throws {
        _ = try await request(path: "/activity/read", method: "POST", body: ["target": entry.target, "revision": entry.revision])
    }

    func registerDevice(token: String, sandbox: Bool, deviceId: String, serverName: String,
                        notificationMode: String? = nil, permissionContent: Bool? = nil) async throws {
        let body = RegisterDeviceRequest(token: token, sandbox: sandbox, deviceId: deviceId, serverName: serverName,
                                         notificationMode: notificationMode, permissionContent: permissionContent)
        let data = try await request(path: "/devices", method: "POST", body: body)
        let response = try? JSONSerialization.jsonObject(with: data) as? [String: String]
        if let notificationMode, response?["notification_mode"] != notificationMode {
            throw APIError.serverError(String(localized: "Update reattachd to apply notification settings."))
        }
        // Servers without this setting never include request details in notifications.
        if let permissionContent, let applied = response?["permission_content"],
           applied != (permissionContent ? "on" : "off") {
            throw APIError.serverError(String(localized: "Update reattachd to apply notification settings."))
        }
    }

    func registerAPNsDevice(token: String) async throws {
        guard let server else { return }
        try await registerDevice(token: token, sandbox: PushNotificationEnvironment.currentSandbox,
                                 deviceId: server.deviceId, serverName: server.serverName, notificationMode: PushNotificationPreference.current.rawValue,
                                 permissionContent: PushNotificationPreference.includesPermissionContent)
    }

    private func relayStream(_ server: ServerConfig, path: String) -> any PaneStreamSocket {
        RelayStreamSocket { try await RelayConnections.shared.openStream(server, path: path) }
    }

    private func relayRequest(_ server: ServerConfig, path: String, method: String, body: Data?) async throws -> Data {
        let response: NoiseResponse
        do {
            let object = try body.map { try JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
            response = try await RelayConnections.shared.request(server, method: method, path: path, body: object)
        } catch {
            throw APIError.networkError(error)
        }
        switch response.status {
        case 200...299:
            isAuthenticated = true
            authErrorType = nil
            return response.bodyData
        case 401, 403:
            isAuthenticated = false
            authErrorType = .deviceTokenInvalid
            throw APIError.unauthorized(.deviceTokenInvalid)
        default:
            if let message = response.body as? String, !message.isEmpty {
                throw APIError.serverError(message)
            }
            if let errorResponse = try? JSONDecoder().decode(ErrorResponse.self, from: response.bodyData) {
                throw APIError.serverError(errorResponse.error)
            }
            throw APIError.serverError("HTTP \(response.status)")
        }
    }

    private func request<T: Encodable>(path: String, method: String, body: T? = nil) async throws -> Data {
        if let server, server.isRelay {
            return try await relayRequest(server, path: path, method: method, body: body.map { try JSONEncoder().encode($0) })
        }
        guard let url = URL(string: baseURL + path) else {
            throw APIError.invalidURL
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        applyAuthenticationHeaders(to: &request)

        if let body = body {
            request.httpBody = try JSONEncoder().encode(body)
        }

        do {
            let (data, response) = try await session.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw APIError.networkError(NSError(domain: "ReattachAPI", code: 0, userInfo: [NSLocalizedDescriptionKey: String(localized: "Invalid response")]))
            }

            switch httpResponse.statusCode {
            case 200...299:
                if data.isEmpty {
                    isAuthenticated = true
                    authErrorType = nil
                    return data
                }
                if let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type"),
                   contentType.contains("application/json") {
                    isAuthenticated = true
                    authErrorType = nil
                    return data
                } else if let contentType = httpResponse.value(forHTTPHeaderField: "Content-Type"),
                          contentType.contains("text/html") {
                    isAuthenticated = false
                    authErrorType = .cloudflareExpired
                    throw APIError.unauthorized(.cloudflareExpired)
                } else {
                    isAuthenticated = true
                    authErrorType = nil
                    return data
                }
            case 302, 303, 307, 308:
                isAuthenticated = false
                authErrorType = .cloudflareExpired
                throw APIError.unauthorized(.cloudflareExpired)
            case 401, 403:
                isAuthenticated = false
                let responseText = String(data: data, encoding: .utf8) ?? ""
                if responseText.contains("access denied") || responseText.contains("Cloudflare") ||
                   responseText.contains("CF-Access") || httpResponse.value(forHTTPHeaderField: "CF-RAY") != nil {
                    if cfAccessClientId != nil && cfAccessClientSecret != nil {
                        authErrorType = .cloudflareServiceTokenInvalid
                        throw APIError.unauthorized(.cloudflareServiceTokenInvalid)
                    } else {
                        authErrorType = .cloudflareExpired
                        throw APIError.unauthorized(.cloudflareExpired)
                    }
                }
                authErrorType = .deviceTokenInvalid
                throw APIError.unauthorized(.deviceTokenInvalid)
            default:
                if let errorResponse = try? JSONDecoder().decode(ErrorResponse.self, from: data) {
                    throw APIError.serverError(errorResponse.error)
                }
                throw APIError.serverError("HTTP \(httpResponse.statusCode)")
            }
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.networkError(error)
        }
    }

    private func request(path: String, method: String) async throws -> Data {
        let empty: String? = nil
        return try await request(path: path, method: method, body: empty)
    }

    private func applyAuthenticationHeaders(to request: inout URLRequest) {
        if let token = deviceToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        if let clientId = cfAccessClientId, let clientSecret = cfAccessClientSecret,
           !clientId.isEmpty, !clientSecret.isEmpty {
            request.setValue(clientId, forHTTPHeaderField: "CF-Access-Client-Id")
            request.setValue(clientSecret, forHTTPHeaderField: "CF-Access-Client-Secret")
        }
    }
}

/// App Store screenshots run the demo with a realistic server name and more sessions. Debug builds only.
enum StoreScreenshot {
    static var isActive: Bool {
        #if DEBUG
        ProcessInfo.processInfo.arguments.contains("-store-screenshot")
        #else
        false
        #endif
    }

    /// `-store-screenshot-pane <target>` opens that pane on launch.
    static var paneTarget: String? {
        guard isActive else { return nil }
        return UserDefaults.standard.string(forKey: "store-screenshot-pane")
    }
}

// MARK: - Demo Mode Data
extension ReattachAPI {
    static var storeSessions: [Session] {
        demoSessions + [
            Session(name: "api", attached: false, windows: [
                Window(index: 0, name: "codex", active: true, panes: [
                    Pane(index: 0, active: true, target: "api:0.0", currentPath: "/Users/demo/projects/api")
                ])
            ]),
            Session(name: "dotfiles", attached: false, windows: [
                Window(index: 0, name: "nvim", active: true, panes: [
                    Pane(index: 0, active: true, target: "dotfiles:0.0", currentPath: "/Users/demo/dotfiles")
                ])
            ])
        ]
    }

    static let demoSessions: [Session] = [
        Session(
            name: "myproject",
            attached: true,
            windows: [
                Window(
                    index: 0,
                    name: "main",
                    active: true,
                    panes: [
                        Pane(index: 0, active: true, target: "myproject:0.0", currentPath: "/Users/demo/projects/myproject",
                             geometry: PaneGeometry(left: 0, top: 0, width: 80, height: 40)),
                        Pane(index: 1, active: false, target: "myproject:0.1", currentPath: "/Users/demo/projects/myproject",
                             geometry: PaneGeometry(left: 81, top: 0, width: 60, height: 19)),
                        Pane(index: 2, active: false, target: "myproject:0.2", currentPath: "/Users/demo/projects/myproject",
                             geometry: PaneGeometry(left: 81, top: 20, width: 60, height: 20))
                    ],
                    width: 141, height: 40, zoomed: false
                )
            ]
        ),
        Session(
            name: "claude-demo",
            attached: false,
            windows: [
                Window(
                    index: 0,
                    name: "claude",
                    active: true,
                    panes: [
                        Pane(index: 0, active: true, target: "claude-demo:0.0", currentPath: "/Users/demo/projects/webapp")
                    ]
                )
            ]
        )
    ]

    static func demoOutput(for target: String) -> String {
        if target == "myproject:0.1" {
            return """
            $ cargo test
            \u{1B}[32m   Compiling\u{1B}[0m myproject v2.0.0
            \u{1B}[32m    Finished\u{1B}[0m test profile in 1.42s

            running 5 tests
            test session::create ... \u{1B}[32mok\u{1B}[0m
            test pane::split ... \u{1B}[32mok\u{1B}[0m
            test pane::resize ... \u{1B}[32mok\u{1B}[0m
            test stream::reconnect ... \u{1B}[32mok\u{1B}[0m
            test clipboard::copy ... \u{1B}[32mok\u{1B}[0m

            \u{1B}[32mtest result: ok. 5 passed; 0 failed\u{1B}[0m
            $ _
            """
        }
        if target == "myproject:0.2" {
            return """
            $ tail -f server.log
            \u{1B}[36m13:42:01 INFO\u{1B}[0m Listening on :8787
            \u{1B}[36m13:42:03 INFO\u{1B}[0m Device connected
            \u{1B}[36m13:42:03 INFO\u{1B}[0m WebSocket ready
            \u{1B}[36m13:42:04 INFO\u{1B}[0m Session: myproject
            \u{1B}[36m13:42:05 INFO\u{1B}[0m 3 panes synchronized

            \u{1B}[32m● All systems operational\u{1B}[0m
            """
        }
        if target.contains("claude") {
            return """
╭────────────────────────────────────────────────────────────────────╮
│ ● Claude Code                                                      │
╰────────────────────────────────────────────────────────────────────╯

> Help me refactor the authentication module

I'll help you refactor the authentication module. Let me first examine the
current implementation.

⏺ Read src/auth/mod.rs
⏺ Read src/auth/jwt.rs
⏺ Read src/auth/session.rs

I've analyzed the authentication module. Here's my refactoring plan:

1. Extract common validation logic into a shared trait
2. Implement proper error handling with custom error types
3. Add refresh token support

Would you like me to proceed with these changes?

"""
        } else {
            return """
$ ls -la
total 24
drwxr-xr-x   8 demo  staff   256 Dec 30 10:00 .
drwxr-xr-x  12 demo  staff   384 Dec 30 09:00 ..
-rw-r--r--   1 demo  staff   220 Dec 30 10:00 Cargo.toml
drwxr-xr-x   4 demo  staff   128 Dec 30 10:00 src
-rw-r--r--   1 demo  staff  1024 Dec 30 10:00 README.md

$ _
"""
        }
    }

    static func demoResponse(for inputs: [String]) -> String {
        var response = "\n"
        for input in inputs {
            response += "> \(input)\n\n"
            response += demoReply(for: input)
            response += "\n"
        }
        return response
    }

    private static func demoReply(for input: String) -> String {
        let lowercased = input.lowercased()

        if lowercased.contains("hello") || lowercased.contains("hi") {
            return "Hello! How can I help you today?\n"
        }
        if lowercased.contains("help") {
            return """
Available commands:
  - help: Show this message
  - status: Check system status
  - list: List files in current directory

"""
        }
        if lowercased.contains("status") {
            return """
System Status: OK
  CPU: 12%
  Memory: 4.2GB / 16GB
  Uptime: 3 days, 14 hours

"""
        }
        if lowercased.contains("list") || lowercased.contains("ls") {
            return """
Cargo.toml  README.md  src/  tests/

"""
        }
        if lowercased.contains("yes") || lowercased.contains("y") {
            return "Great! Proceeding with the changes...\n"
        }
        if lowercased.contains("no") || lowercased.contains("n") {
            return "Okay, let me know if you need anything else.\n"
        }

        return "I received your input: \"\(input)\"\n"
    }
}
