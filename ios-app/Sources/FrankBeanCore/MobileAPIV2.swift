import CryptoKit
import Foundation

extension HMACSigner {
    public static func v2Signature(method: String, pathWithSortedQuery: String, timestamp: String,
                                   nonce: String, deviceId: String, bodySha256: String,
                                   deviceSecret: String) -> String {
        let canonical = ["v2", method.uppercased(), pathWithSortedQuery, timestamp, nonce, deviceId, bodySha256]
            .joined(separator: "\n")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8),
                                                  using: SymmetricKey(data: Data(deviceSecret.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    public static func v2SortedQuery(_ query: [URLQueryItem]) -> String {
        // Sort the original strings like JS (ordinal UTF-16), then encode UTF-8 bytes.
        func encode(_ text: String) -> String {
            text.utf8.map { byte in
                switch byte {
                case 65...90, 97...122, 48...57, 45, 46, 95, 126: String(UnicodeScalar(byte))
                default: String(format: "%%%02X", byte)
                }
            }.joined()
        }
        return query.sorted { a, b in
            if a.name.utf16.elementsEqual(b.name.utf16) {
                return (a.value ?? "").utf16.lexicographicallyPrecedes((b.value ?? "").utf16)
            }
            return a.name.utf16.lexicographicallyPrecedes(b.name.utf16)
        }.map { encode($0.name) + "=" + encode($0.value ?? "") }.joined(separator: "&")
    }
}

public enum MobileAPIError: Error, Sendable, Equatable {
    case http(status: Int, code: String?)
    case conflict(code: String, item: UnifiedItem?)
    case invalidReference
    case privateContent
}

// Reject a misconfigured bridge's private fields before exposing or persisting the response.
// Check decoded text so JSON escaping cannot mask paths, identifiers or reserved keys.
enum V2Privacy {
    static func check(_ data: Data, deviceSecret: String? = nil, pairingExchange: Bool = false) throws {
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw BeanIssue.invalidReceipt
        }
        if pairingExchange { json.removeValue(forKey: "deviceSecret") }
        let normalized = try JSONSerialization.data(withJSONObject: json, options: .withoutEscapingSlashes)
        let text = String(decoding: normalized, as: UTF8.self)
        let forbidden = #/(?i)(?:ou_|oc_|om_|cli_)[a-z0-9_-]+|\bBearer\s+|\bsk-[a-z0-9_-]+|ghp_[a-z0-9_-]+|deviceSecret|transportSecret|voiceBridgeSecret|/Users/|/private/|file://|Drucker|Buffett|Linus|Clara|Orson|负责搭档|approval_?tokens?|approval_?form|form_?detail/#
        if text.contains(forbidden) || deviceSecret.map({ text.contains($0) }) == true {
            throw MobileAPIError.privateContent
        }
    }
}

public struct MobileAPIV2: Sendable {
    public enum Endpoint: Sendable {
        case capabilities, home
        case sync(SyncRequest)
        case searchItems(ItemSearchRequest)
        case item(String)
        case searchCommands(CommandSearchRequest)
        case command(String)
        case itemAction(itemRef: String, ItemActionRequest)
        case dispatch(QuickDispatchRequest)
        case promoteCommand(commandId: String, PromoteCommandRequest)
        case receipt(idempotencyKey: String)

        fileprivate func route() throws -> (path: String, body: Data?) {
            func segment(_ ref: String, encoded: Bool = false) throws -> String {
                guard ref != ".", ref != "..", ref.wholeMatch(of: /[A-Za-z0-9._~:-]+/) != nil
                else { throw MobileAPIError.invalidReference }
                // The colon is the only reserved character in the segment allowlist.
                return encoded ? ref.replacingOccurrences(of: ":", with: "%3A") : ref
            }
            switch self {
            case .capabilities: return ("/v2/capabilities", nil)
            case .home: return ("/v2/home", nil)
            case .sync(let params): return ("/v2/sync", try MobileAPIV2.encodeBody(params))
            case .searchItems(let params): return ("/v2/items/search", try MobileAPIV2.encodeBody(params))
            case .item(let ref): return ("/v2/items/" + (try segment(ref)), nil)
            case .searchCommands(let params): return ("/v2/commands/search", try MobileAPIV2.encodeBody(params))
            case .command(let id): return ("/v2/commands/" + (try segment(id)), nil)
            case .itemAction(let ref, let params):
                let target = try segment(ref, encoded: true)
                try params.validate(for: ref)
                return ("/v2/items/" + target + "/actions", try MobileAPIV2.encodeBody(params))
            case .dispatch(let params):
                try V2WriteValidation.key(params.idempotencyKey)
                try V2WriteValidation.text(params.text)
                return ("/v2/dispatch", try MobileAPIV2.encodeBody(params))
            case .promoteCommand(let id, let params):
                let target = try segment(id, encoded: true)
                try V2WriteValidation.key(params.idempotencyKey)
                return ("/v2/commands/" + target + "/promote", try MobileAPIV2.encodeBody(params))
            case .receipt(let key):
                try V2WriteValidation.key(key)
                return ("/v2/receipts/" + key, nil)
            }
        }

        var timeout: TimeInterval {
            switch self {
            case .dispatch, .promoteCommand: 60
            case .itemAction: 20
            default: 10
            }
        }
    }

    typealias Exchange = @Sendable (URLRequest) async throws -> (Data, Int)
    private static let session = URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)
    private let pairing: Pairing
    private let exchange: Exchange
    public var gatewayKey: String { pairing.gatewayKey }

    public init(pairing: Pairing) {
        self.init(pairing: pairing, exchange: Self.send)
    }

    init(pairing: Pairing, exchange: @escaping Exchange) {
        self.pairing = pairing
        self.exchange = exchange
    }

    @Sendable private static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BeanIssue.network }
        return (data, http.statusCode)
    }

    private static func encodeBody(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard data.count <= 256 * 1024 else { throw BeanIssue.tooLarge }
        return data
    }

    private static func makeRequest(url: URL, body: Data?, timeout: TimeInterval = 10) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpShouldHandleCookies = false
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    public static func exchangeRequest(address: String, request: PairingExchangeRequest) throws -> URLRequest {
        // health builds a URL with Pairing's private validator, without making a request.
        guard let health = try Pairing.health(address: address).url else { throw BeanIssue.pairing }
        let url = health.deletingLastPathComponent().appending(path: "v2/pairing/exchange")
        return try makeRequest(url: url, body: encodeBody(request))
    }

    public static func exchangePairing(address: String, request: PairingExchangeRequest) async throws -> PairingExchangeResponse {
        try await exchangePairing(address: address, request: request, using: send)
    }

    static func exchangePairing(address: String, request: PairingExchangeRequest,
                                using exchange: Exchange) async throws -> PairingExchangeResponse {
        let response = try await exchange(exchangeRequest(address: address, request: request))
        let grant: PairingExchangeResponse = try parse(response, signed: nil)
        _ = try grant.pairing(address: address)
        return grant
    }

    public func request(_ endpoint: Endpoint, query: [URLQueryItem] = [], now: Date = Date(),
                        nonce: String = UUID().uuidString) throws -> URLRequest {
        let ms = now.timeIntervalSince1970 * 1000
        guard (1_000_000_000_000..<10_000_000_000_000).contains(ms),
              nonce.wholeMatch(of: /[a-zA-Z0-9-]{16,64}/) != nil else { throw BeanIssue.pairing }
        let timestamp = String(Int64(ms))
        let (path, body) = try endpoint.route()
        let sorted = HMACSigner.v2SortedQuery(query)
        let target = sorted.isEmpty ? path : path + "?" + sorted
        guard var parts = URLComponents(url: pairing.baseURL, resolvingAgainstBaseURL: false)
        else { throw BeanIssue.pairing }
        parts.percentEncodedPath = (parts.path == "/" ? "" : parts.percentEncodedPath) + path
        parts.percentEncodedQuery = sorted.isEmpty ? nil : sorted
        guard let url = parts.url else { throw BeanIssue.pairing }
        var req = Self.makeRequest(url: url, body: body, timeout: endpoint.timeout)
        let hash = HMACSigner.sha256(body ?? Data())
        let signature = HMACSigner.v2Signature(method: req.httpMethod ?? "GET", pathWithSortedQuery: target,
                                              timestamp: timestamp, nonce: nonce, deviceId: pairing.deviceId,
                                              bodySha256: hash, deviceSecret: pairing.deviceSecret)
        req.setValue("v2", forHTTPHeaderField: "X-Bean-Sig-Version")
        req.setValue(pairing.deviceId, forHTTPHeaderField: "X-Bean-Device-Id")
        req.setValue(timestamp, forHTTPHeaderField: "X-Bean-Timestamp")
        req.setValue(nonce, forHTTPHeaderField: "X-Bean-Nonce")
        req.setValue(hash, forHTTPHeaderField: "X-Bean-Body-Sha256")
        req.setValue(signature, forHTTPHeaderField: "X-Bean-Signature")
        return req
    }

    private static func parse<T: Decodable>(_ response: (Data, Int),
                                            signed: (endpoint: Endpoint, pairing: Pairing)?) throws -> T {
        let (data, status) = response
        let decoder = JSONDecoder()
        do {
            try V2Privacy.check(data, deviceSecret: signed?.pairing.deviceSecret,
                                pairingExchange: signed == nil && status == 200)
        } catch let error as MobileAPIError {
            throw error
        } catch {
            guard status == 200 else { throw MobileAPIError.http(status: status, code: nil) }
            throw BeanIssue.invalidReceipt
        }
        guard status == 200 else {
            guard let code = try? decoder.decode(Problem.self, from: data).error,
                  code.wholeMatch(of: /[A-Z0-9_]{1,96}/) != nil
            else { throw MobileAPIError.http(status: status, code: nil) }
            let http = MobileAPIError.http(status: status, code: code)
            guard status == 409, let signed else { throw http }
            switch signed.endpoint {
            case .itemAction, .dispatch, .promoteCommand, .receipt:
                guard let conflict = try? decoder.decode(ActionConflictPayload.self, from: data), !conflict.ok
                else { throw BeanIssue.invalidReceipt }
                var item = conflict.item
                if case .itemAction(let ref, _) = signed.endpoint, let item, item.itemRef != ref {
                    throw BeanIssue.invalidReceipt
                }
                item?.responseGatewayKey = signed.pairing.gatewayKey
                throw MobileAPIError.conflict(code: code, item: item)
            default: throw http
            }
        }
        guard (try? decoder.decode(Envelope.self, from: data).ok) == true else { throw BeanIssue.invalidReceipt }
        guard let result = try? decoder.decode(T.self, from: data) else { throw BeanIssue.invalidReceipt }
        return result
    }

    private struct Problem: Decodable { let error: String }
    private struct Envelope: Decodable { let ok: Bool }

    private func fetch<T: Decodable>(_ endpoint: Endpoint) async throws -> T {
        let response = try await exchange(request(endpoint))
        return try Self.parse(response, signed: (endpoint, pairing))
    }

    public func capabilities() async throws -> CapabilitiesResponse {
        let result: CapabilitiesResponse = try await fetch(.capabilities)
        guard result.deviceId == pairing.deviceId, result.apiVersion == "v2",
              result.service == "frank-bean-bridge" else { throw BeanIssue.invalidReceipt }
        return result
    }

    public func home() async throws -> HomeSnapshot {
        var home: HomeSnapshot = try await fetch(.home)
        home.respectCoverage()
        return home
    }

    public func sync(_ request: SyncRequest) async throws -> SyncResponse {
        try await fetch(.sync(request))
    }

    public func searchItems(_ request: ItemSearchRequest) async throws -> ItemSearchResponse {
        try await fetch(.searchItems(request))
    }

    public func itemDetail(_ itemRef: String) async throws -> ItemDetailResponse {
        let result: ItemDetailResponse = try await fetch(.item(itemRef))
        guard result.item.itemRef == itemRef else { throw BeanIssue.invalidReceipt }
        return result
    }

    public func searchCommands(_ request: CommandSearchRequest) async throws -> CommandSearchResponse {
        try await fetch(.searchCommands(request))
    }

    public func commandDetail(_ commandId: String) async throws -> CommandDetailResponse {
        let result: CommandDetailResponse = try await fetch(.command(commandId))
        guard result.command.commandId == commandId else { throw BeanIssue.invalidReceipt }
        return result
    }

    public func performAction(itemRef: String, request: ItemActionRequest) async throws -> ItemActionResponse {
        var result: ItemActionResponse = try await fetch(.itemAction(itemRef: itemRef, request))
        guard result.action == request.action, result.itemRef == itemRef,
              result.item.map({ $0.itemRef == itemRef }) ?? true else { throw BeanIssue.invalidReceipt }
        result.item?.responseGatewayKey = gatewayKey
        return result
    }

    public func quickDispatch(_ request: QuickDispatchRequest) async throws -> QuickDispatchResponse {
        try await fetch(.dispatch(request))
    }

    public func promoteCommand(_ commandId: String, request: PromoteCommandRequest) async throws -> QuickDispatchResponse {
        let result: QuickDispatchResponse = try await fetch(.promoteCommand(commandId: commandId, request))
        guard result.sourceCommandId == commandId else { throw BeanIssue.invalidReceipt }
        return result
    }

    public func dispatchReceipt(_ idempotencyKey: String) async throws -> QuickDispatchResponse {
        try await fetch(.receipt(idempotencyKey: idempotencyKey))
    }

    public func actionReceipt(_ idempotencyKey: String) async throws -> ItemActionResponse {
        var result: ItemActionResponse = try await fetch(.receipt(idempotencyKey: idempotencyKey))
        result.item?.responseGatewayKey = gatewayKey
        return result
    }
}
