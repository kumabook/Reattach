import Foundation
import XCTest
@testable import ReattachNoise

final class NoiseVectorTests: XCTestCase {
    private struct Vectors: Decodable {
        let vectors: [Vector]
    }

    private struct Vector: Decodable {
        let protocol_name: String
        let init_prologue: String
        let init_static: String
        let init_ephemeral: String
        let init_remote_static: String
        let handshake_hash: String
        let messages: [Message]
    }

    private struct Message: Decodable {
        let payload: String
        let ciphertext: String
    }

    func testCacophonyVectors() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cacophony-ik", withExtension: "json", subdirectory: "Resources"))
        let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)).vectors
        XCTAssertFalse(vectors.isEmpty)

        for vector in vectors {
            XCTAssertEqual(vector.protocol_name, Noise.protocolName)
            let initiator = try NoiseInitiator(
                localStatic: NoiseKeyPair(privateKey: hex(vector.init_static)),
                remoteStatic: hex(vector.init_remote_static),
                prologue: hex(vector.init_prologue),
                ephemeral: NoiseKeyPair(privateKey: hex(vector.init_ephemeral))
            )
            let first = vector.messages[0]
            XCTAssertEqual(try initiator.writeMessage(payload: hex(first.payload)), hex(first.ciphertext))

            let second = vector.messages[1]
            var (payload, session) = try initiator.readMessage(hex(second.ciphertext))
            XCTAssertEqual(payload, hex(second.payload))
            XCTAssertEqual(session.handshakeHash, hex(vector.handshake_hash))

            for (index, message) in vector.messages.enumerated().dropFirst(2) {
                if index.isMultiple(of: 2) {
                    XCTAssertEqual(try session.encrypt(hex(message.payload)), hex(message.ciphertext), "message \(index)")
                } else {
                    XCTAssertEqual(try session.decrypt(hex(message.ciphertext)), hex(message.payload), "message \(index)")
                }
            }
        }
    }

    func testHandshakeStepsMustRunInOrder() throws {
        let initiator = try NoiseInitiator(localStatic: NoiseKeyPair(), remoteStatic: NoiseKeyPair().publicKey)
        XCTAssertThrowsError(try initiator.readMessage(Data(count: 48))) { XCTAssertEqual($0 as? NoiseError, .handshakeOutOfOrder) }
        _ = try initiator.writeMessage()
        XCTAssertThrowsError(try initiator.writeMessage()) { XCTAssertEqual($0 as? NoiseError, .handshakeOutOfOrder) }
    }

    func testWrongServerKeyFailsTheHandshake() throws {
        let vector = try XCTUnwrap(loadFirstVector())
        let initiator = try NoiseInitiator(
            localStatic: NoiseKeyPair(privateKey: hex(vector.init_static)),
            remoteStatic: NoiseKeyPair().publicKey,
            prologue: hex(vector.init_prologue),
            ephemeral: NoiseKeyPair(privateKey: hex(vector.init_ephemeral))
        )
        _ = try initiator.writeMessage(payload: hex(vector.messages[0].payload))
        XCTAssertThrowsError(try initiator.readMessage(hex(vector.messages[1].ciphertext))) {
            XCTAssertEqual($0 as? NoiseError, .decryptionFailed)
        }
    }

    func testReplayedOrAlteredMessagesFail() throws {
        let vector = try XCTUnwrap(loadFirstVector())
        let initiator = try NoiseInitiator(
            localStatic: NoiseKeyPair(privateKey: hex(vector.init_static)),
            remoteStatic: hex(vector.init_remote_static),
            prologue: hex(vector.init_prologue),
            ephemeral: NoiseKeyPair(privateKey: hex(vector.init_ephemeral))
        )
        _ = try initiator.writeMessage(payload: hex(vector.messages[0].payload))
        var (_, session) = try initiator.readMessage(hex(vector.messages[1].ciphertext))
        let fromResponder = hex(vector.messages[3].ciphertext)

        var altered = fromResponder
        altered[altered.startIndex] ^= 0x01
        XCTAssertThrowsError(try session.decrypt(altered)) { XCTAssertEqual($0 as? NoiseError, .decryptionFailed) }

        XCTAssertEqual(try session.decrypt(fromResponder), hex(vector.messages[3].payload))
        XCTAssertThrowsError(try session.decrypt(fromResponder)) { XCTAssertEqual($0 as? NoiseError, .decryptionFailed) }
    }

    private func loadFirstVector() throws -> Vector? {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cacophony-ik", withExtension: "json", subdirectory: "Resources"))
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)).vectors.first
    }
}

func hex(_ string: String) -> Data {
    var data = Data(capacity: string.count / 2)
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        data.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return data
}

final class NoiseExchangeURLTests: XCTestCase {
    func testExchangeURLsFollowTheChannelURL() {
        XCTAssertEqual(NoiseExchange.url(for: URL(string: "wss://relay.example/machines/abc_DEF-123456789/devices")!),
                       URL(string: "https://relay.example/machines/abc_DEF-123456789/exchange"))
        XCTAssertEqual(NoiseExchange.url(for: URL(string: "ws://mac.local:8788/noise")!),
                       URL(string: "http://mac.local:8788/noise/exchange"))
        XCTAssertNil(NoiseExchange.url(for: URL(string: "https://host.example")!))
    }
}
