import Foundation
import XCTest
@testable import ReattachNoise

/// Talks to a running reattachd started with `REATTACHD_NOISE=1`.
///
///     REATTACH_NOISE_URL=ws://127.0.0.1:18787/noise \
///     REATTACH_NOISE_MACHINE_KEY=<base64 key from the log> \
///     REATTACH_SETUP_TOKEN=<token from reattachd setup> \
///     swift test --filter NoiseLiveTests
final class NoiseLiveTests: XCTestCase {
    private var url: URL!
    private var machineKey: Data!

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["REATTACH_NOISE_URL"].flatMap(URL.init(string:)),
              let key = env["REATTACH_NOISE_MACHINE_KEY"].flatMap({ Data(base64Encoded: $0) })
        else { throw XCTSkip("REATTACH_NOISE_URL and REATTACH_NOISE_MACHINE_KEY are not set") }
        self.url = url
        machineKey = key
    }

    func testDeviceKeyIsBoundOnRegistration() async throws {
        let setupToken = try XCTUnwrap(ProcessInfo.processInfo.environment["REATTACH_SETUP_TOKEN"])
        let device = NoiseKeyPair()

        var connection = try await Connection.open(url: url, machineKey: machineKey, device: device)
        let unpaired = try await connection.request(id: 1, method: "GET", path: "/sessions")
        XCTAssertEqual(unpaired["status"] as? Int, 401)
        let registered = try await connection.request(id: 2, method: "POST", path: "/register",
                                                      body: ["setup_token": setupToken, "device_name": "Noise spike"])
        XCTAssertEqual(registered["status"] as? Int, 200, "\(registered)")
        let paired = try await connection.request(id: 3, method: "GET", path: "/sessions")
        XCTAssertEqual(paired["status"] as? Int, 200, "\(paired)")
        XCTAssertNotNil(paired["body"] as? [Any])
        connection.close()

        var reconnected = try await Connection.open(url: url, machineKey: machineKey, device: device)
        let sessions = try await reconnected.request(id: 1, method: "GET", path: "/sessions")
        XCTAssertEqual(sessions["status"] as? Int, 200, "\(sessions)")
        reconnected.close()

        var stranger = try await Connection.open(url: url, machineKey: machineKey, device: NoiseKeyPair())
        let rejected = try await stranger.request(id: 1, method: "GET", path: "/sessions")
        XCTAssertEqual(rejected["status"] as? Int, 401)
        stranger.close()
    }

    func testServerDropsTheSessionOnReplay() async throws {
        var connection = try await Connection.open(url: url, machineKey: machineKey, device: NoiseKeyPair())
        let message = try connection.seal(id: 1, method: "GET", path: "/sessions")
        try await connection.task.send(.data(message))
        _ = try await connection.receive()
        try await connection.task.send(.data(message))
        await assertClosed(connection.task)
    }

    func testServerDropsTheSessionOnTampering() async throws {
        var connection = try await Connection.open(url: url, machineKey: machineKey, device: NoiseKeyPair())
        var message = try connection.seal(id: 1, method: "GET", path: "/sessions")
        message[message.startIndex + 3] ^= 0x01
        try await connection.task.send(.data(message))
        await assertClosed(connection.task)
    }

    func testWrongMachineKeyFailsTheHandshake() async throws {
        do {
            _ = try await Connection.open(url: url, machineKey: NoiseKeyPair().publicKey, device: NoiseKeyPair())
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

private struct Connection {
    let task: URLSessionWebSocketTask
    var session: NoiseSession

    static func open(url: URL, machineKey: Data, device: NoiseKeyPair) async throws -> Connection {
        let task = URLSession.shared.webSocketTask(with: url)
        task.resume()
        let initiator = try NoiseInitiator(localStatic: device, remoteStatic: machineKey)
        try await task.send(.data(initiator.writeMessage()))
        guard case .data(let reply) = try await task.receive() else { throw NoiseError.messageTooShort }
        let (_, session) = try initiator.readMessage(reply)
        return Connection(task: task, session: session)
    }

    mutating func seal(id: Int, method: String, path: String, body: [String: Any]? = nil) throws -> Data {
        var request: [String: Any] = ["id": id, "method": method, "path": path]
        request["body"] = body
        return try session.encrypt(JSONSerialization.data(withJSONObject: request))
    }

    mutating func receive() async throws -> [String: Any] {
        guard case .data(let message) = try await task.receive() else { throw NoiseError.messageTooShort }
        return try JSONSerialization.jsonObject(with: session.decrypt(message)) as! [String: Any]
    }

    mutating func request(id: Int, method: String, path: String, body: [String: Any]? = nil) async throws -> [String: Any] {
        try await task.send(.data(seal(id: id, method: method, path: path, body: body)))
        let response = try await receive()
        XCTAssertEqual(response["id"] as? Int, id)
        return response
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}
