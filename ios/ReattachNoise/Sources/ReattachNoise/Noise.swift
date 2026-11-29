import CryptoKit
import Foundation

public enum NoiseError: Error, Equatable {
    case invalidKey
    case messageTooShort
    case messageTooLong
    case decryptionFailed
    case nonceExhausted
    case handshakeOutOfOrder
}

public enum Noise {
    public static let protocolName = "Noise_IK_25519_ChaChaPoly_SHA256"
    public static let maxMessageLength = 65535
    static let keyLength = 32
    static let hashLength = 32
    static let tagLength = 16
}

public struct NoiseKeyPair {
    let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init() {
        privateKey = Curve25519.KeyAgreement.PrivateKey()
    }

    public init(privateKey raw: Data) throws {
        do {
            privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        } catch {
            throw NoiseError.invalidKey
        }
    }

    public var privateKeyData: Data { privateKey.rawRepresentation }
    public var publicKey: Data { privateKey.publicKey.rawRepresentation }

    func agree(with remote: Curve25519.KeyAgreement.PublicKey) throws -> Data {
        do {
            return try privateKey.sharedSecretFromKeyAgreement(with: remote).withUnsafeBytes { Data($0) }
        } catch {
            throw NoiseError.invalidKey
        }
    }
}

struct CipherState {
    private var key: SymmetricKey?
    private(set) var nonce: UInt64 = 0

    init(key: Data? = nil) {
        self.key = key.map { SymmetricKey(data: $0) }
    }

    mutating func encrypt(ad: Data, plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        guard nonce != .max else { throw NoiseError.nonceExhausted }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.nonce(nonce), authenticating: ad)
        nonce += 1
        return box.ciphertext + box.tag
    }

    mutating func decrypt(ad: Data, ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        guard nonce != .max else { throw NoiseError.nonceExhausted }
        guard ciphertext.count >= Noise.tagLength else { throw NoiseError.messageTooShort }
        let body = Data(ciphertext.prefix(ciphertext.count - Noise.tagLength))
        let tag = Data(ciphertext.suffix(Noise.tagLength))
        guard let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce(nonce), ciphertext: body, tag: tag),
              let plaintext = try? ChaChaPoly.open(box, using: key, authenticating: ad)
        else { throw NoiseError.decryptionFailed }
        nonce += 1
        return plaintext
    }

    private static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var bytes = Data(count: 4)
        withUnsafeBytes(of: counter.littleEndian) { bytes.append(contentsOf: $0) }
        return try! ChaChaPoly.Nonce(data: bytes)
    }
}

struct SymmetricState {
    private var cipher = CipherState()
    private var chainingKey: Data
    private(set) var hash: Data

    init(protocolName: String) {
        let name = Data(protocolName.utf8)
        hash = name.count <= Noise.hashLength
            ? name + Data(count: Noise.hashLength - name.count)
            : Data(SHA256.hash(data: name))
        chainingKey = hash
    }

    mutating func mixHash(_ data: Data) {
        hash = Data(SHA256.hash(data: hash + data))
    }

    mutating func mixKey(_ inputKeyMaterial: Data) {
        let (chainingKey, key) = Self.hkdf(chainingKey, inputKeyMaterial)
        self.chainingKey = chainingKey
        cipher = CipherState(key: key)
    }

    mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
        let ciphertext = try cipher.encrypt(ad: hash, plaintext: plaintext)
        mixHash(ciphertext)
        return ciphertext
    }

    mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
        let plaintext = try cipher.decrypt(ad: hash, ciphertext: ciphertext)
        mixHash(ciphertext)
        return plaintext
    }

    func split() -> (CipherState, CipherState) {
        let (first, second) = Self.hkdf(chainingKey, Data())
        return (CipherState(key: first), CipherState(key: second))
    }

    private static func hkdf(_ chainingKey: Data, _ inputKeyMaterial: Data) -> (Data, Data) {
        let tempKey = hmac(chainingKey, inputKeyMaterial)
        let first = hmac(tempKey, Data([0x01]))
        let second = hmac(tempKey, first + Data([0x02]))
        return (first, second)
    }

    private static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }
}

/// The initiator side of `Noise_IK_25519_ChaChaPoly_SHA256`, where the device already knows the machine's static key from the pairing QR.
public final class NoiseInitiator {
    private enum Step { case first, second, done }

    private var state: SymmetricState
    private let localStatic: NoiseKeyPair
    private let ephemeral: NoiseKeyPair
    private let remoteStatic: Curve25519.KeyAgreement.PublicKey
    private var step = Step.first

    public convenience init(localStatic: NoiseKeyPair, remoteStatic: Data, prologue: Data = Data()) throws {
        try self.init(localStatic: localStatic, remoteStatic: remoteStatic, prologue: prologue, ephemeral: NoiseKeyPair())
    }

    init(localStatic: NoiseKeyPair, remoteStatic: Data, prologue: Data, ephemeral: NoiseKeyPair) throws {
        do {
            self.remoteStatic = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteStatic)
        } catch {
            throw NoiseError.invalidKey
        }
        self.localStatic = localStatic
        self.ephemeral = ephemeral
        state = SymmetricState(protocolName: Noise.protocolName)
        state.mixHash(prologue)
        state.mixHash(remoteStatic)
    }

    /// `-> e, es, s, ss`
    public func writeMessage(payload: Data = Data()) throws -> Data {
        guard step == .first else { throw NoiseError.handshakeOutOfOrder }
        step = .done
        var message = ephemeral.publicKey
        state.mixHash(ephemeral.publicKey)
        state.mixKey(try ephemeral.agree(with: remoteStatic))
        message += try state.encryptAndHash(localStatic.publicKey)
        state.mixKey(try localStatic.agree(with: remoteStatic))
        message += try state.encryptAndHash(payload)
        guard message.count <= Noise.maxMessageLength else { throw NoiseError.messageTooLong }
        step = .second
        return message
    }

    /// `<- e, ee, se`
    public func readMessage(_ message: Data) throws -> (payload: Data, session: NoiseSession) {
        guard step == .second else { throw NoiseError.handshakeOutOfOrder }
        step = .done
        guard message.count >= Noise.keyLength + Noise.tagLength else { throw NoiseError.messageTooShort }
        guard message.count <= Noise.maxMessageLength else { throw NoiseError.messageTooLong }
        let remoteEphemeralData = Data(message.prefix(Noise.keyLength))
        let remoteEphemeral: Curve25519.KeyAgreement.PublicKey
        do {
            remoteEphemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: remoteEphemeralData)
        } catch {
            throw NoiseError.invalidKey
        }
        state.mixHash(remoteEphemeralData)
        state.mixKey(try ephemeral.agree(with: remoteEphemeral))
        state.mixKey(try localStatic.agree(with: remoteEphemeral))
        let payload = try state.decryptAndHash(Data(message.dropFirst(Noise.keyLength)))
        let (send, receive) = state.split()
        return (payload, NoiseSession(send: send, receive: receive, handshakeHash: state.hash))
    }
}

/// Transport messages after the handshake. Every message must arrive exactly once and in order; a replayed, reordered or altered message fails to decrypt and the session must be dropped.
public struct NoiseSession {
    private var send: CipherState
    private var receive: CipherState
    public let handshakeHash: Data

    init(send: CipherState, receive: CipherState, handshakeHash: Data) {
        self.send = send
        self.receive = receive
        self.handshakeHash = handshakeHash
    }

    public static let maxPlaintextLength = Noise.maxMessageLength - Noise.tagLength

    public mutating func encrypt(_ plaintext: Data) throws -> Data {
        guard plaintext.count <= Self.maxPlaintextLength else { throw NoiseError.messageTooLong }
        return try send.encrypt(ad: Data(), plaintext: plaintext)
    }

    public mutating func decrypt(_ ciphertext: Data) throws -> Data {
        guard ciphertext.count <= Noise.maxMessageLength else { throw NoiseError.messageTooLong }
        return try receive.decrypt(ad: Data(), ciphertext: ciphertext)
    }
}
