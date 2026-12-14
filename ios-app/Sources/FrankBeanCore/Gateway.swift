import Foundation

public struct Pairing: Codable, Sendable {
    public let baseURL: URL
    public let deviceId: String
    public let deviceSecret: String
    public var gatewayKey: String { "\(baseURL.absoluteString)|\(deviceId)" }

    public init(address: String, deviceId: String, deviceSecret: String) throws {
        self.baseURL = try Self.validatedURL(address)
        guard deviceId.wholeMatch(of: /[a-zA-Z0-9._-]{3,64}/) != nil,
              deviceSecret.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw BeanIssue.pairing }
        self.deviceId = deviceId
        self.deviceSecret = deviceSecret
    }

    private static func validatedURL(_ address: String) throws -> URL {
        guard var parts = URLComponents(string: address),
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              (1...65535).contains(parts.port ?? 443),
              parts.scheme?.lowercased() == "https" || (parts.scheme?.lowercased() == "http" && isLocal(host))
        else { throw BeanIssue.pairing }
        let rawPath = parts.path
        if rawPath.isEmpty || rawPath == "/" {
            // Preserve root slash normalization as given.
        } else if rawPath.wholeMatch(of: /\/[a-zA-Z0-9][a-zA-Z0-9_-]{1,63}\/?/) != nil {
            parts.path = rawPath.hasSuffix("/") ? String(rawPath.dropLast()) : rawPath
        } else {
            throw BeanIssue.pairing
        }
        guard let url = parts.url else { throw BeanIssue.pairing }
        return url
    }

    private static func isLocal(_ host: String) -> Bool {
        if ["localhost", "[::1]", "::1"].contains(host) || host.hasSuffix(".local") { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        guard parts.count == 4, bytes.count == 4, bytes.map(String.init).joined(separator: ".") == host else { return false }
        return bytes[0] == 127 || bytes[0] == 10 ||
            (bytes[0] == 192 && bytes[1] == 168) || (bytes[0] == 172 && (16...31).contains(bytes[1]))
    }

    private enum CodingKeys: String, CodingKey { case baseURL, deviceId, deviceSecret }
    private enum Aliases: String, CodingKey { case baseUrl, serverURL, serverUrl }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let aliases = try decoder.container(keyedBy: Aliases.self)
        let address = try fields.decodeIfPresent(String.self, forKey: .baseURL)
            ?? aliases.decodeIfPresent(String.self, forKey: .baseUrl)
            ?? aliases.decodeIfPresent(String.self, forKey: .serverURL)
            ?? aliases.decode(String.self, forKey: .serverUrl)
        try self.init(address: address, deviceId: fields.decode(String.self, forKey: .deviceId),
                      deviceSecret: fields.decode(String.self, forKey: .deviceSecret))
    }

    public static func health(address: String) throws -> URLRequest {
        URLRequest(url: try validatedURL(address).appending(path: "health"),
                   cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
    }

    public enum Operation: Sendable { case audio, status, cancel }

    /// New transport timestamp and nonce on each invocation. Only the recording metadata is reused.
    public func request(_ operation: Operation, for command: BeanCommand, now: Date = Date(),
                        nonce: String = UUID().uuidString) throws -> URLRequest {
        try request(operation, for: command, timestampMs: Int64(now.timeIntervalSince1970 * 1000), nonce: nonce)
    }

    func request(_ operation: Operation, for command: BeanCommand, timestampMs: Int64,
                 nonce: String = UUID().uuidString) throws -> URLRequest {
        guard command.boundGatewayKey == gatewayKey, command.issue != .pairingChanged
        else { throw BeanIssue.pairingChanged }
        var path = "/v1/commands/" + command.id.uuidString.lowercased()
        let method: String
        var hash = HMACSigner.sha256(Data())
        switch operation {
        case .audio:
            guard command.state == .uploading, !command.cancelPending,
                  command.issue?.requiresStatusCheck != true else { throw BeanIssue.invalidTransition }
            guard let audioHash = command.audioSha256 else { throw BeanIssue.damagedAudio }
            method = "PUT"
            hash = audioHash
            path += "/audio"
        case .status: method = "GET"
        case .cancel:
            guard command.cancelPending else { throw BeanIssue.invalidTransition }
            method = "POST"
            path += "/cancel"
        }
        let timestamp = String(timestampMs)
        guard timestamp.wholeMatch(of: /[0-9]{13}/) != nil,
              nonce.wholeMatch(of: /[a-zA-Z0-9-]{16,64}/) != nil else { throw BeanIssue.pairing }
        var req = URLRequest(url: baseURL.appending(path: String(path.dropFirst())),
                             cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: operation == .audio ? 10 : 4)
        req.httpMethod = method
        let signature = HMACSigner.signature(method: method, path: path, timestamp: timestamp, nonce: nonce,
                                             deviceId: deviceId, bodySha256: hash, deviceSecret: deviceSecret)
        req.setValue(deviceId, forHTTPHeaderField: "X-Bean-Device-Id")
        req.setValue(timestamp, forHTTPHeaderField: "X-Bean-Timestamp")
        req.setValue(nonce, forHTTPHeaderField: "X-Bean-Nonce")
        req.setValue(hash, forHTTPHeaderField: "X-Bean-Body-Sha256")
        req.setValue(signature, forHTTPHeaderField: "X-Bean-Signature")
        if operation == .audio {
            guard let duration = command.durationMs else { throw BeanIssue.incomplete }
            req.setValue("audio/ogg", forHTTPHeaderField: "Content-Type")
            req.setValue(String(command.fileId), forHTTPHeaderField: "X-Bean-Recording-Id")
            req.setValue(String(duration), forHTTPHeaderField: "X-Bean-Duration-Ms")
            req.setValue(command.mode.rawValue, forHTTPHeaderField: "X-Bean-Mode")
            req.setValue(command.recordedAt.ISO8601Format(), forHTTPHeaderField: "X-Bean-Recorded-At")
        }
        return req
    }
}

public struct GatewayReceipt: Decodable, Sendable {
    public let ok: Bool
    public let commandId: UUID
    public let status: ServerStatus
    public let audioSha256: String?
    public let errorCode: String?
    public let transcriptPreview: String?
    public let replyPreview: String?

    public static func parse(_ data: Data, code: Int, for command: BeanCommand,
                             operation: Pairing.Operation, signedAtMs: String? = nil,
                             now: Date = Date()) throws -> GatewayReceipt {
        switch code {
        case 200: break
        case 202 where operation == .audio: break
        case 401, 403:
            // A task held offline by iOS can outlive its transport signature.
            if let ms = signedAtMs.flatMap(Double.init), now.timeIntervalSince1970 - ms / 1000 >= 300 {
                throw BeanIssue.network
            }
            throw BeanIssue.pairing
        case 409:
            struct Problem: Decodable { let error: String }
            switch try? JSONDecoder().decode(Problem.self, from: data).error {
            case "NONCE_REPLAY": throw BeanIssue.nonceReplay
            case "DELIVERY_IN_PROGRESS": throw BeanIssue.deliveryInProgress
            default: throw BeanIssue.conflict
            }
        case 413: throw BeanIssue.tooLarge
        case 408, 425, 429, 500...599: throw BeanIssue.network
        default: throw BeanIssue.rejected
        }
        guard let response = try? JSONDecoder().decode(Self.self, from: data), response.ok,
              response.commandId == command.id,
              operation != .audio || response.audioSha256 != nil,
              operation != .cancel || response.status.isTerminal
        else { throw BeanIssue.invalidReceipt }
        if let hash = response.audioSha256, hash != command.audioSha256 { throw BeanIssue.conflict }
        return response
    }
}
