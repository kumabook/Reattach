import Foundation
import ReattachNoise

struct RelayPairing: Equatable {
    let url: URL
    let machineKey: Data

    /// `wss://<relay>/machines/<id>/devices?key=<machine key>&setup_token=<token>`
    init?(components: URLComponents) {
        guard ["wss", "ws"].contains(components.scheme?.lowercased() ?? ""),
              let key = components.queryItems?.first(where: { $0.name == "key" })?.value,
              let machineKey = Data(base64URLEncoded: key), machineKey.count == 32
        else { return nil }
        var base = components
        base.queryItems = nil
        guard let url = base.url else { return nil }
        self.url = url
        self.machineKey = machineKey
    }
}

extension NoiseChannelError: @retroactive LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .machineOffline:
            String(localized: "The server isn't connected to Reattach Anywhere. Make sure reattachd is running on it.")
        case .subscriptionRequired:
            String(localized: "This server needs a Reattach Anywhere subscription.")
        default:
            nil
        }
    }
}

enum RelaySubscriptionError: LocalizedError {
    case limitReached(Int)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .limitReached(let limit):
            String(localized: "Your Reattach Anywhere subscription already covers \(limit) servers. Remove one of them in Reattach to use it here.")
        case .failed(let message):
            message
        }
    }
}

extension URL {
    /// Relay device URLs end in `/machines/<id>/devices`; on the local network the app talks to
    /// reattachd's `/noise` endpoint directly, with no relay or subscription.
    var isRelayDeviceURL: Bool { path.hasPrefix("/machines/") }

    /// The Reattach Anywhere relay, which takes the subscription. Any other relay is one the user
    /// runs, which Reattach Pro unlocks.
    var isAnywhereRelay: Bool { isRelayDeviceURL && host?.lowercased() == "anywhere.tmux.kumabook.tokyo" }
    var isOwnRelay: Bool { isRelayDeviceURL && !isAnywhereRelay }
}

extension Data {
    init?(base64URLEncoded string: String) {
        var base64 = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}

/// One Noise channel per relay server, shared by requests and streams and reopened after it fails.
@MainActor
final class RelayConnections {
    static let shared = RelayConnections()

    private var channels: [String: Task<NoiseChannel, Error>] = [:]
    private let urlSession = URLSession(configuration: .default)
    private let requestTimeout: Duration = .seconds(15)

    func channel(for server: ServerConfig) async throws -> NoiseChannel {
        guard let relay = server.relay else { throw APIError.invalidURL }
        do {
            return try await openChannel(server.id, relay)
        } catch NoiseChannelError.subscriptionRequired where PurchaseManager.shared.isRelaySubscribed {
            try await attachSubscription(to: relay.url)
            return try await openChannel(server.id, relay)
        }
    }

    private func openChannel(_ id: String, _ relay: ServerConfig.Relay) async throws -> NoiseChannel {
        for _ in 0..<2 {
            let task = channels[id] ?? connect(id, relay)
            do {
                let channel = try await task.value
                if await !channel.isClosed { return channel }
            } catch {
                if channels[id] == task { channels[id] = nil }
                throw error
            }
            if channels[id] == task { channels[id] = nil }
        }
        throw NoiseChannelError.closed
    }

    func request(_ server: ServerConfig, method: String, path: String, body: Any?) async throws -> NoiseResponse {
        let channel = try await channel(for: server)
        let timeout = Task { [requestTimeout] in
            try await Task.sleep(for: requestTimeout)
            await channel.close()
        }
        defer { timeout.cancel() }
        return try await channel.request(method: method, path: path, body: body)
    }

    func openStream(_ server: ServerConfig, path: String) async throws -> (NoiseChannel, NoiseStream) {
        let channel = try await channel(for: server)
        return (channel, try await channel.openStream(path: path))
    }

    func disconnect(_ serverID: String) {
        guard let task = channels.removeValue(forKey: serverID) else { return }
        Task { try? await task.value.close() }
    }

    /// Puts the machine behind `url` under this Apple ID's Reattach Anywhere subscription.
    /// Right after a purchase the App Store Server API can still report the subscription as
    /// expired, so `justSubscribed` gives it a few seconds before giving up.
    func attachSubscription(to url: URL, justSubscribed: Bool = false) async throws {
        guard let entitlement = PurchaseManager.shared.relayEntitlement else {
            throw NoiseChannelError.subscriptionRequired
        }
        var (status, body) = try await sendSubscription(entitlement, to: url, method: "POST")
        for delay in justSubscribed ? [1, 2, 4, 8] : [] where status == 402 {
            try await Task.sleep(for: .seconds(delay))
            (status, body) = try await sendSubscription(entitlement, to: url, method: "POST")
        }
        switch status {
        case 200: return
        case 402: throw NoiseChannelError.subscriptionRequired
        case 409: throw RelaySubscriptionError.limitReached(body["limit"] as? Int ?? 0)
        default:
            throw RelaySubscriptionError.failed(body["error"] as? String
                ?? String(localized: "Reattach Anywhere returned an error: \(status)"))
        }
    }

    /// Frees the machine's slot in the subscription when this server is removed.
    func detachSubscription(from url: URL) async {
        guard let entitlement = PurchaseManager.shared.relayEntitlement else { return }
        _ = try? await sendSubscription(entitlement, to: url, method: "DELETE")
    }

    private func sendSubscription(_ entitlement: PurchaseManager.RelayEntitlement, to url: URL,
                                  method: String) async throws -> (Int, [String: Any]) {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw APIError.invalidURL }
        components.scheme = components.scheme?.lowercased() == "ws" ? "http" : "https"
        components.path = components.path.replacingOccurrences(of: "/devices", with: "/subscription")
        guard let endpoint = components.url else { throw APIError.invalidURL }
        var request = URLRequest(url: endpoint)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "transaction_id": String(entitlement.originalTransactionID),
            "signed_transaction": entitlement.signedTransaction,
        ])
        let (data, response) = try await urlSession.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (status, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    /// Pairs a new device key over a one-off channel; an unpaired key may only call `POST /register`.
    func pair(_ pairing: RelayPairing, setupToken: String, deviceName: String, justSubscribed: Bool = false,
              serverName: String) async throws -> ServerConfig {
        if pairing.url.isAnywhereRelay, PurchaseManager.shared.isRelaySubscribed {
            try await attachSubscription(to: pairing.url, justSubscribed: justSubscribed)
        }
        let deviceKey = NoiseKeyPair()
        let channel = try await NoiseChannel.connect(url: pairing.url, machineKey: pairing.machineKey,
                                                     device: deviceKey, urlSession: urlSession)
        defer { Task { await channel.close() } }
        let response = try await channel.request(method: "POST", path: "/register",
                                                 body: ["setup_token": setupToken, "device_name": deviceName])
        let body = response.body as? [String: Any]
        guard response.status == 200,
              let deviceID = body?["device_id"] as? String,
              let deviceToken = body?["device_token"] as? String
        else {
            let message = body?["error"] as? String ?? response.body as? String
                ?? String(localized: "Registration failed: \(response.status)")
            throw NSError(domain: "Reattach", code: response.status, userInfo: [NSLocalizedDescriptionKey: message])
        }
        return ServerConfig(
            serverURL: pairing.url.absoluteString,
            deviceToken: deviceToken,
            deviceId: deviceID,
            deviceName: deviceName,
            serverName: serverName,
            registeredAt: Date(),
            machineKey: pairing.machineKey.base64EncodedString(),
            noisePrivateKey: deviceKey.privateKeyData.base64EncodedString()
        )
    }

    private func connect(_ id: String, _ relay: ServerConfig.Relay) -> Task<NoiseChannel, Error> {
        let task = Task { [urlSession] in
            try await NoiseChannel.connect(url: relay.url, machineKey: relay.machineKey, device: relay.deviceKey,
                                           urlSession: urlSession)
        }
        channels[id] = task
        return task
    }
}

/// A pane or session-list stream carried by the relay's Noise channel, shaped like a WebSocket task.
@MainActor
final class RelayStreamSocket: PaneStreamSocket {
    private let open: @MainActor () async throws -> (NoiseChannel, NoiseStream)
    private var opening: Task<(NoiseChannel, NoiseStream), Error>?
    private var iterator: AsyncThrowingStream<String, Error>.AsyncIterator?
    private var isCancelled = false

    init(open: @escaping @MainActor () async throws -> (NoiseChannel, NoiseStream)) {
        self.open = open
    }

    func resume() {
        guard opening == nil, !isCancelled else { return }
        let open = open
        opening = Task { try await open() }
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        guard !isCancelled else { return }
        isCancelled = true
        guard let opening else { return }
        Task { try? await opening.value.1.close() }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        var iterator: AsyncThrowingStream<String, Error>.AsyncIterator
        if let current = self.iterator {
            iterator = current
        } else {
            iterator = try await connected().1.messages.makeAsyncIterator()
        }
        let text = try await iterator.next()
        self.iterator = iterator
        guard let text, !isCancelled else { throw URLError(.networkConnectionLost) }
        return .string(text)
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard case .string(let text) = message else { throw URLError(.cannotParseResponse) }
        try await connected().1.send(text)
    }

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        Task {
            do {
                try await connected().0.ping()
                pongReceiveHandler(nil)
            } catch {
                pongReceiveHandler(error)
            }
        }
    }

    private func connected() async throws -> (NoiseChannel, NoiseStream) {
        guard let opening, !isCancelled else { throw URLError(.cancelled) }
        return try await opening.value
    }
}
