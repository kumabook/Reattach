import Foundation

/// One request in one HTTP round trip, for clients that cannot keep a WebSocket
/// open: watchOS allows only plain HTTP requests, and widgets run too briefly.
///
/// The request rides encrypted in the IK handshake's first message, with a
/// timestamp so reattachd can reject replays. The reply is length-prefixed
/// (`UInt32` big-endian) records: the handshake's second message, then the
/// response envelope sealed into transport frames.
public enum NoiseExchange {
    /// Where to POST the exchange for a server reached at `channelURL`: a relay's
    /// `/machines/<id>/devices` becomes `/exchange`, reattachd's `/noise` becomes `/noise/exchange`.
    public static func url(for channelURL: URL) -> URL? {
        guard var components = URLComponents(url: channelURL, resolvingAgainstBaseURL: false) else { return nil }
        switch components.scheme?.lowercased() {
        case "wss": components.scheme = "https"
        case "ws": components.scheme = "http"
        default: return nil
        }
        components.query = nil
        if components.path.hasSuffix("/devices") {
            components.path = String(components.path.dropLast("/devices".count)) + "/exchange"
        } else if components.path.hasSuffix("/noise") {
            components.path += "/exchange"
        } else {
            return nil
        }
        return components.url
    }

    public static func send(channelURL: URL, machineKey: Data, device: NoiseKeyPair,
                            method: String, path: String, body: Data? = nil,
                            urlSession: URLSession = .shared, timeout: TimeInterval = 15,
                            now: Date = Date()) async throws -> NoiseResponse {
        guard let url = url(for: channelURL) else { throw URLError(.badURL) }
        let initiator = try NoiseInitiator(localStatic: device, remoteStatic: machineKey)
        var request: [String: Any] = [
            "timestamp": Int(now.timeIntervalSince1970), "method": method, "path": path,
        ]
        if let body { request["body"] = try JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed) }
        let message = try initiator.writeMessage(payload: JSONSerialization.data(withJSONObject: request))

        var post = URLRequest(url: url, timeoutInterval: timeout)
        post.httpMethod = "POST"
        post.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        post.httpBody = message
        let (data, response) = try await urlSession.data(for: post)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: break
        case 402: throw NoiseChannelError.subscriptionRequired
        case 503: throw NoiseChannelError.machineOffline
        default: throw NoiseChannelError.closed
        }
        return try open(data, initiator: initiator)
    }

    static func open(_ reply: Data, initiator: NoiseInitiator) throws -> NoiseResponse {
        var records: [Data] = []
        var rest = reply[...]
        while !rest.isEmpty {
            guard rest.count >= 4 else { throw NoiseChannelError.malformedMessage }
            let length = rest.prefix(4).reduce(0) { $0 << 8 | Int($1) }
            rest = rest.dropFirst(4)
            guard rest.count >= length else { throw NoiseChannelError.malformedMessage }
            records.append(Data(rest.prefix(length)))
            rest = rest.dropFirst(length)
        }
        guard let handshake = records.first else { throw NoiseChannelError.malformedMessage }
        var (_, session) = try initiator.readMessage(handshake)
        var envelope = Data()
        var complete = false
        for record in records.dropFirst() {
            guard !complete else { throw NoiseChannelError.malformedMessage }
            let frame = try session.decrypt(record)
            guard let flag = frame.first, flag <= 1 else { throw NoiseChannelError.malformedMessage }
            envelope.append(frame.dropFirst())
            guard envelope.count <= NoiseChannel.maxEnvelopeLength else { throw NoiseChannelError.malformedMessage }
            complete = flag == 1
        }
        guard complete, let object = try JSONSerialization.jsonObject(with: envelope) as? [String: Any]
        else { throw NoiseChannelError.malformedMessage }
        return NoiseResponse(status: object["status"] as? Int ?? 0, body: object["body"] ?? NSNull())
    }
}
