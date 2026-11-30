import Foundation

public enum NoiseChannelError: Error, Equatable {
    case closed
    case malformedMessage
    case streamClosed(String?)
    /// The relay has no live connection from the machine.
    case machineOffline
    case subscriptionRequired
}

private let machineOfflineReason = Data("machine offline".utf8)

public struct NoiseResponse {
    public let status: Int
    /// The route's JSON body, or a string when the body is not JSON.
    public let body: Any

    public var bodyData: Data {
        switch body {
        case is NSNull: return Data()
        case let text as String: return Data(text.utf8)
        default: return (try? JSONSerialization.data(withJSONObject: body, options: .fragmentsAllowed)) ?? Data()
        }
    }
}

/// One WebSocket to reattachd carrying a Noise session, with requests and
/// streams multiplexed over it.
///
/// Envelopes are JSON with a `type` tag. Each envelope is split into Noise
/// messages whose plaintext starts with a flag byte: 0 when more frames
/// follow, 1 on the last.
public actor NoiseChannel {
    private let task: URLSessionWebSocketTask
    private var session: NoiseSession
    private var buffer = Data()
    private var nextID: UInt64 = 1
    private var pending: [UInt64: CheckedContinuation<NoiseResponse, Error>] = [:]
    private var opening: [UInt64: CheckedContinuation<Void, Error>] = [:]
    private var streams: [UInt64: AsyncThrowingStream<String, Error>.Continuation] = [:]
    private var failure: Error?

    static let maxEnvelopeLength = 8 * 1024 * 1024

    public static func connect(url: URL, machineKey: Data, device: NoiseKeyPair,
                               urlSession: URLSession = .shared,
                               timeout: Duration = .seconds(10)) async throws -> NoiseChannel {
        let task = urlSession.webSocketTask(with: url)
        task.maximumMessageSize = 1 << 20
        task.resume()
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            task.cancel(with: .goingAway, reason: nil)
        }
        defer { watchdog.cancel() }
        do {
            let initiator = try NoiseInitiator(localStatic: device, remoteStatic: machineKey)
            try await task.send(.data(initiator.writeMessage()))
            guard case .data(let reply) = try await task.receive() else { throw NoiseChannelError.malformedMessage }
            let (_, session) = try initiator.readMessage(reply)
            let channel = NoiseChannel(task: task, session: session)
            await channel.startReceiving()
            return channel
        } catch {
            task.cancel(with: .protocolError, reason: nil)
            switch (task.response as? HTTPURLResponse)?.statusCode {
            case 503: throw NoiseChannelError.machineOffline
            case 402: throw NoiseChannelError.subscriptionRequired
            default: throw error
            }
        }
    }

    private init(task: URLSessionWebSocketTask, session: NoiseSession) {
        self.task = task
        self.session = session
    }

    private func startReceiving() {
        Task { [task] in
            do {
                while true {
                    guard case .data(let message) = try await task.receive() else {
                        throw NoiseChannelError.malformedMessage
                    }
                    try self.receive(message)
                }
            } catch {
                self.fail(task.closeReason == machineOfflineReason ? NoiseChannelError.machineOffline : error)
            }
        }
    }

    public func request(method: String, path: String, body: Any? = nil) async throws -> NoiseResponse {
        let id = takeID()
        var envelope: [String: Any] = ["type": "request", "id": id, "method": method, "path": path]
        envelope["body"] = body
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try send(envelope)
            } catch {
                pending.removeValue(forKey: id)?.resume(throwing: error)
            }
        }
    }

    /// Opens a stream on one of reattachd's WebSocket routes, such as `/panes/{target}/stream`.
    public func openStream(path: String) async throws -> NoiseStream {
        let id = takeID()
        let (messages, continuation) = AsyncThrowingStream<String, Error>.makeStream(bufferingPolicy: .unbounded)
        streams[id] = continuation
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                opening[id] = continuation
                do {
                    try send(["type": "open", "stream": id, "path": path])
                } catch {
                    opening.removeValue(forKey: id)?.resume(throwing: error)
                }
            }
        } catch {
            streams.removeValue(forKey: id)?.finish(throwing: error)
            throw error
        }
        return NoiseStream(id: id, channel: self, messages: messages)
    }

    func sendText(_ text: String, stream: UInt64) throws {
        try send(["type": "send", "stream": stream, "text": text])
    }

    func closeStream(_ stream: UInt64) {
        guard let continuation = streams.removeValue(forKey: stream) else { return }
        continuation.finish()
        try? send(["type": "close", "stream": stream])
    }

    public var isClosed: Bool { failure != nil }

    /// A WebSocket ping on the link to the relay or reattachd. The relay answers it without waking up.
    public func ping() async throws {
        if let failure { throw failure }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    public func close() {
        task.cancel(with: .normalClosure, reason: nil)
        fail(NoiseChannelError.closed)
    }

    private func takeID() -> UInt64 {
        defer { nextID += 1 }
        return nextID
    }

    /// Seals and queues every frame before returning, so frames of different envelopes never interleave.
    private func send(_ envelope: [String: Any]) throws {
        if let failure { throw failure }
        let data = try JSONSerialization.data(withJSONObject: envelope)
        let chunkLength = NoiseSession.maxPlaintextLength - 1
        var offset = 0
        repeat {
            let end = min(offset + chunkLength, data.count)
            var plaintext = Data([end == data.count ? 1 : 0])
            plaintext.append(data[offset..<end])
            let frame = try session.encrypt(plaintext)
            task.send(.data(frame)) { error in
                if let error { Task { await self.fail(error) } }
            }
            offset = end
        } while offset < data.count
    }

    private func receive(_ message: Data) throws {
        let frame = try session.decrypt(message)
        guard let flag = frame.first, flag <= 1 else { throw NoiseChannelError.malformedMessage }
        buffer.append(frame.dropFirst())
        guard buffer.count <= Self.maxEnvelopeLength else { throw NoiseChannelError.malformedMessage }
        guard flag == 1 else { return }
        let envelope = buffer
        buffer = Data()
        guard let object = try JSONSerialization.jsonObject(with: envelope) as? [String: Any],
              let type = object["type"] as? String
        else { throw NoiseChannelError.malformedMessage }
        try dispatch(type: type, object)
    }

    private func dispatch(type: String, _ object: [String: Any]) throws {
        func id(_ key: String) throws -> UInt64 {
            guard let number = object[key] as? NSNumber else { throw NoiseChannelError.malformedMessage }
            return number.uint64Value
        }
        switch type {
        case "response":
            let response = NoiseResponse(status: object["status"] as? Int ?? 0, body: object["body"] ?? NSNull())
            pending.removeValue(forKey: try id("id"))?.resume(returning: response)
        case "opened":
            opening.removeValue(forKey: try id("stream"))?.resume()
        case "message":
            guard let text = object["text"] as? String else { throw NoiseChannelError.malformedMessage }
            streams[try id("stream")]?.yield(text)
        case "closed":
            let stream = try id("stream")
            let error = object["error"] as? String
            if let opening = opening.removeValue(forKey: stream) {
                opening.resume(throwing: NoiseChannelError.streamClosed(error))
            }
            if let continuation = streams.removeValue(forKey: stream) {
                if let error {
                    continuation.finish(throwing: NoiseChannelError.streamClosed(error))
                } else {
                    continuation.finish()
                }
            }
        default:
            throw NoiseChannelError.malformedMessage
        }
    }

    private func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        task.cancel(with: .protocolError, reason: nil)
        pending.values.forEach { $0.resume(throwing: error) }
        opening.values.forEach { $0.resume(throwing: error) }
        streams.values.forEach { $0.finish(throwing: error) }
        pending = [:]
        opening = [:]
        streams = [:]
    }
}

public struct NoiseStream: Sendable {
    let id: UInt64
    let channel: NoiseChannel
    public let messages: AsyncThrowingStream<String, Error>

    public func send(_ text: String) async throws {
        try await channel.sendText(text, stream: id)
    }

    public func close() async {
        await channel.closeStream(id)
    }
}
