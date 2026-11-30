import Foundation
import XCTest
@testable import ReattachNoise

/// Talks to a running reattachd started with `REATTACHD_NOISE=1` and a fresh data directory.
/// Reads tmux state only; it never sends keys to a pane. Point reattachd at a throwaway
/// tmux server (`TMUX_TMPDIR`) with a pane holding more than 64KB of output to cover framing.
///
///     REATTACH_NOISE_URL=ws://127.0.0.1:18787/noise \
///     REATTACH_NOISE_MACHINE_KEY=<base64 key from the log> \
///     REATTACH_SETUP_TOKEN=<reusable token from reattachd setup --reusable> \
///     swift test --filter NoiseLiveTests
final class NoiseLiveTests: XCTestCase {
    private var url: URL!
    private var machineKey: Data!
    private var setupToken: String!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["REATTACH_NOISE_URL"].flatMap(URL.init(string:)),
              let key = env["REATTACH_NOISE_MACHINE_KEY"].flatMap({ Data(base64Encoded: $0) }),
              let setupToken = env["REATTACH_SETUP_TOKEN"]
        else { throw XCTSkip("REATTACH_NOISE_URL, REATTACH_NOISE_MACHINE_KEY and REATTACH_SETUP_TOKEN are not set") }
        self.url = url
        machineKey = key
        self.setupToken = setupToken
    }

    private func pairedDevice() async throws -> NoiseKeyPair {
        let device = NoiseKeyPair()
        let channel = try await NoiseChannel.connect(url: url, machineKey: machineKey, device: device)
        let registered = try await channel.request(method: "POST", path: "/register",
                                                   body: ["setup_token": setupToken!, "device_name": "Noise spike"])
        XCTAssertEqual(registered.status, 200, "\(registered.body)")
        await channel.close()
        return device
    }

    func testDeviceKeyIsBoundOnRegistration() async throws {
        let device = NoiseKeyPair()
        let channel = try await NoiseChannel.connect(url: url, machineKey: machineKey, device: device)
        let unpaired = try await channel.request(method: "GET", path: "/sessions")
        XCTAssertEqual(unpaired.status, 401)
        let registered = try await channel.request(method: "POST", path: "/register",
                                                   body: ["setup_token": setupToken!, "device_name": "Noise spike"])
        XCTAssertEqual(registered.status, 200, "\(registered.body)")
        let paired = try await channel.request(method: "GET", path: "/sessions")
        XCTAssertEqual(paired.status, 200, "\(paired.body)")
        await channel.close()

        let reconnected = try await NoiseChannel.connect(url: url, machineKey: machineKey, device: device)
        let sessions = try await reconnected.request(method: "GET", path: "/sessions")
        XCTAssertEqual(sessions.status, 200)
        await reconnected.close()

        let stranger = try await NoiseChannel.connect(url: url, machineKey: machineKey, device: NoiseKeyPair())
        let rejected = try await stranger.request(method: "GET", path: "/sessions")
        XCTAssertEqual(rejected.status, 401)
        do {
            _ = try await stranger.openStream(path: "/sessions/stream")
            XCTFail("an unpaired device opened a stream")
        } catch NoiseChannelError.streamClosed(let reason) {
            XCTAssertEqual(reason, "not paired")
        }
        await stranger.close()
    }

    func testExchangeAnswersOneRequestPerRoundTrip() async throws {
        let device = try await pairedDevice()
        let sessions = try await NoiseExchange.send(channelURL: url, machineKey: machineKey, device: device,
                                                    method: "GET", path: "/sessions")
        XCTAssertEqual(sessions.status, 200, "\(sessions.body)")
        XCTAssertNotNil(sessions.body as? [Any])

        do {
            _ = try await NoiseExchange.send(channelURL: url, machineKey: machineKey, device: NoiseKeyPair(),
                                             method: "GET", path: "/sessions")
            XCTFail("an unpaired device got an answer")
        } catch NoiseChannelError.closed {}

        do {
            _ = try await NoiseExchange.send(channelURL: url, machineKey: machineKey, device: device,
                                             method: "GET", path: "/sessions", now: Date().addingTimeInterval(-600))
            XCTFail("a stale exchange got an answer")
        } catch NoiseChannelError.closed {}
    }

    func testStreamsAndRequestsShareOneChannel() async throws {
        let channel = try await NoiseChannel.connect(url: url, machineKey: machineKey, device: try await pairedDevice())

        let events = try await channel.openStream(path: "/sessions/stream")
        var eventIterator = events.messages.makeAsyncIterator()
        let first = try await eventIterator.next()
        XCTAssertEqual(first, #"{"type":"sessions_changed"}"#)

        let sessions = try await channel.request(method: "GET", path: "/sessions")
        XCTAssertEqual(sessions.status, 200)
        let target = try XCTUnwrap(((sessions.body as? [[String: Any]])?.first?["windows"] as? [[String: Any]])?
            .first?["panes"] as? [[String: Any]])?.first?["target"] as? String
        let encoded = try XCTUnwrap(target?.addingPercentEncoding(withAllowedCharacters: .alphanumerics), "no tmux pane to stream")

        let pane = try await channel.openStream(path: "/panes/\(encoded)/stream?lines=1000")
        var paneIterator = pane.messages.makeAsyncIterator()
        let nextReady = try await paneIterator.next()
        let ready = try XCTUnwrap(nextReady)
        XCTAssertTrue(ready.contains(#""type":"ready""#), ready)
        let nextOutput = try await paneIterator.next()
        let output = try XCTUnwrap(nextOutput)
        XCTAssertTrue(output.contains(#""type":"output""#), String(output.prefix(200)))

        let output2 = try await channel.request(method: "GET", path: "/panes/\(encoded)/output?lines=1000")
        XCTAssertEqual(output2.status, 200)

        await pane.close()
        await events.close()
        let afterClose = try await channel.request(method: "GET", path: "/sessions")
        XCTAssertEqual(afterClose.status, 200)
        await channel.close()
    }

    /// Needs a pane whose last 1000 lines exceed one Noise message (64KB), so both directions are split into frames.
    func testLargeEnvelopesCrossTheChannel() async throws {
        let channel = try await NoiseChannel.connect(url: url, machineKey: machineKey, device: try await pairedDevice())
        let sessions = try await channel.request(method: "GET", path: "/sessions", body: ["padding": String(repeating: "x", count: 200_000)])
        XCTAssertEqual(sessions.status, 200)
        let targets = ((sessions.body as? [[String: Any]]) ?? [])
            .flatMap { ($0["windows"] as? [[String: Any]]) ?? [] }
            .flatMap { ($0["panes"] as? [[String: Any]]) ?? [] }
            .compactMap { $0["target"] as? String }
        var largest = 0
        for target in targets {
            let encoded = try XCTUnwrap(target.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            let output = try await channel.request(method: "GET", path: "/panes/\(encoded)/output?lines=1000")
            XCTAssertEqual(output.status, 200)
            let data = try JSONSerialization.data(withJSONObject: output.body, options: .fragmentsAllowed)
            largest = max(largest, data.count)
        }
        if largest <= Noise.maxMessageLength {
            throw XCTSkip("no pane output larger than one Noise message (largest \(largest) bytes)")
        }
        await channel.close()
    }

    func testMissingStreamRouteIsReported() async throws {
        let channel = try await NoiseChannel.connect(url: url, machineKey: machineKey, device: try await pairedDevice())
        do {
            _ = try await channel.openStream(path: "/missing/stream")
            XCTFail("opened a missing route")
        } catch NoiseChannelError.streamClosed(let reason) {
            XCTAssertEqual(reason, "HTTP 404")
        }
        await channel.close()
    }

    func testServerDropsTheSessionOnReplay() async throws {
        var raw = try await RawConnection.open(url: url, machineKey: machineKey)
        let message = try raw.seal(#"{"type":"request","id":1,"method":"GET","path":"/sessions"}"#)
        try await raw.task.send(.data(message))
        _ = try await raw.task.receive()
        try await raw.task.send(.data(message))
        await assertClosed(raw.task)
    }

    func testServerDropsTheSessionOnTampering() async throws {
        var raw = try await RawConnection.open(url: url, machineKey: machineKey)
        var message = try raw.seal(#"{"type":"request","id":1,"method":"GET","path":"/sessions"}"#)
        message[message.startIndex + 3] ^= 0x01
        try await raw.task.send(.data(message))
        await assertClosed(raw.task)
    }

    func testWrongMachineKeyFailsTheHandshake() async throws {
        do {
            _ = try await NoiseChannel.connect(url: url, machineKey: NoiseKeyPair().publicKey, device: NoiseKeyPair())
            XCTFail("handshake succeeded against the wrong machine key")
        } catch {}
    }

    private func assertClosed(_ task: URLSessionWebSocketTask, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            let message = try await task.receive()
            XCTFail("expected the server to close the connection, got \(message)", file: file, line: line)
        } catch {}
    }
}

private struct RawConnection {
    let task: URLSessionWebSocketTask
    var session: NoiseSession

    static func open(url: URL, machineKey: Data) async throws -> RawConnection {
        let task = URLSession.shared.webSocketTask(with: url)
        task.resume()
        let initiator = try NoiseInitiator(localStatic: NoiseKeyPair(), remoteStatic: machineKey)
        try await task.send(.data(initiator.writeMessage()))
        guard case .data(let reply) = try await task.receive() else { throw NoiseError.messageTooShort }
        return RawConnection(task: task, session: try initiator.readMessage(reply).session)
    }

    mutating func seal(_ envelope: String) throws -> Data {
        try session.encrypt(Data([1]) + Data(envelope.utf8))
    }
}
