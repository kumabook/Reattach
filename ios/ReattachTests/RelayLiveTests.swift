import CryptoKit
import Foundation
import ReattachNoise
import Testing
@testable import Reattach

/// Runs the app's API client against a live reattachd over Noise. Set `REATTACH_RELAY_PAIRING_URL`
/// (passed to the test runner as `TEST_RUNNER_REATTACH_RELAY_PAIRING_URL`) to a relay pairing URL
/// with a reusable setup token. Only reads tmux; never sends keys.
private let relayPairingURL = ProcessInfo.processInfo.environment["REATTACH_RELAY_PAIRING_URL"]

@MainActor
@Suite(.serialized, .enabled(if: relayPairingURL != nil))
struct RelayLiveTests {
    private func pair() async throws -> ServerConfig {
        let url = try #require(relayPairingURL)
        let components = try #require(URLComponents(string: url))
        let pairing = try #require(RelayPairing(components: components))
        let token = try #require(components.queryItems?.first { $0.name == "setup_token" }?.value)
        return try await RelayConnections.shared.pair(pairing, setupToken: token, deviceName: "relay-live-test", serverName: "Relay test")
    }

    @Test func requestsAndPaneStreamsGoOverTheChannel() async throws {
        let server = try await pair()
        defer { RelayConnections.shared.disconnect(server.id) }
        #expect(server.isRelay)
        let api = ReattachAPI(server: server)

        let sessions = try await api.listSessions()
        let pane = try #require(sessions.first?.windows.first?.panes.first)
        _ = try await api.getOutput(target: pane.target, lines: 20)
        _ = try await api.paneActivity()

        let socket = try api.makePaneWebSocket(target: pane.target, lines: 20, independent: true)
        socket.resume()
        var types: [String] = []
        while !types.contains("output") {
            guard case .string(let text) = try await socket.receive(),
                  let object = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { continue }
            types.append(object["type"] as? String ?? "")
        }
        #expect(types.first == "ready")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            socket.sendPing { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        socket.cancel(with: .goingAway, reason: nil)
        await #expect(throws: (any Error).self) { _ = try await socket.receive() }

        let list = try api.makeSessionListWebSocket()
        list.resume()
        list.cancel(with: .goingAway, reason: nil)
        #expect(try await api.listSessions().count == sessions.count)
    }

    @Test func reconnectsAfterTheChannelDrops() async throws {
        let server = try await pair()
        defer { RelayConnections.shared.disconnect(server.id) }
        let api = ReattachAPI(server: server)
        _ = try await api.listSessions()
        try await RelayConnections.shared.channel(for: server).close()
        _ = try await api.listSessions()
    }

    @Test func anUnpairedKeyIsRejected() async throws {
        var server = try await pair()
        RelayConnections.shared.disconnect(server.id)
        server.deviceId = UUID().uuidString
        server.noisePrivateKey = Curve25519.KeyAgreement.PrivateKey().rawRepresentation.base64EncodedString()
        defer { RelayConnections.shared.disconnect(server.id) }
        let api = ReattachAPI(server: server)
        do {
            _ = try await api.listSessions()
            Issue.record("an unpaired key must not list sessions")
        } catch APIError.unauthorized(.deviceTokenInvalid) {
        }
        #expect(api.authErrorType == .deviceTokenInvalid)
    }
}
