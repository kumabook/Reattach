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
            String(localized: "The server isn't connected to Reattach Relay. Make sure reattachd is running on it.")
        default:
            nil
        }
    }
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
        for _ in 0..<2 {
            let task = channels[server.id] ?? connect(server.id, relay)
            do {
                let channel = try await task.value
                if await !channel.isClosed { return channel }
            } catch {
                if channels[server.id] == task { channels[server.id] = nil }
                throw error
            }
            if channels[server.id] == task { channels[server.id] = nil }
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

    /// Pairs a new device key over a one-off channel; an unpaired key may only call `POST /register`.
    func pair(_ pairing: RelayPairing, setupToken: String, deviceName: String, serverName: String) async throws -> ServerConfig {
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
