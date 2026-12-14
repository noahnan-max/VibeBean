import Foundation

public struct MinutesReceipt: Decodable, Equatable, Sendable {
    public let ok: Bool
    public let recordingId: String
    public let status: String?
    public let chunkIndex: Int?
    public let duplicate: Bool?
    public let chunkSize: Int?
    public let chunkCount: Int?
    public let uploadedChunks: Int?
    public let missingRanges: [[Int]]?
    public let errorCode: String?
    public let segmentCount: Int?
    public let segments: [MinutesSegmentInfo]?

    func validateProgress(totalBytes: Int?) throws {
        guard let size = chunkSize, (1...VerifiedMinutesAudio.defaultChunkSize).contains(size),
              let count = chunkCount, count > 0, let totalBytes, totalBytes > 0, count == (totalBytes - 1) / size + 1,
              let uploadedChunks, (0...count).contains(uploadedChunks), let missingRanges else {
            throw MinutesIssue.invalidReceipt
        }
        var next = 0, outstanding = count - uploadedChunks
        for range in missingRanges {
            guard range.count == 2, range[0] >= next, range[1] >= range[0], range[1] < count else {
                throw MinutesIssue.invalidReceipt
            }
            outstanding -= range[1] - range[0] + 1
            next = range[1] + 1
        }
        guard outstanding == 0 else { throw MinutesIssue.invalidReceipt }
    }
}

public struct MinutesAPIClient: Sendable {
    public typealias Exchange = @Sendable (URLRequest, URL?) async throws -> (Data, Int)
    private let pairing: Pairing
    private let exchange: Exchange
    private static let session = URLSession(configuration: .ephemeral, delegate: RefuseRedirects(), delegateQueue: nil)

    public init(pairing: Pairing, exchange: @escaping Exchange = MinutesAPIClient.send) {
        self.pairing = pairing
        self.exchange = exchange
    }

    public static func send(_ request: URLRequest, file: URL?) async throws -> (Data, Int) {
        let result: (Data, URLResponse)
        if let file { result = try await session.upload(for: request, fromFile: file) }
        else { result = try await session.data(for: request) }
        guard let response = result.1 as? HTTPURLResponse else { throw MinutesIssue.network }
        return (result.0, response.statusCode)
    }

    private struct Metadata: Encodable {
        let destination = CaptureDestination.feishuMinutes.rawValue
        let recordingId: String
        let sourceFileId: UInt32
        let recorderRef: String
        let recordedAt: Int64
        let durationMs: Int
        let totalBytes: Int
        let chunkSize: Int
        let chunkCount: Int
        let audioSha256: String
        let marksMs: [Int]
    }

    public func create(_ row: MinutesRecording) async throws -> MinutesReceipt {
        guard let duration = row.durationMs, let total = row.totalBytes, let count = row.chunkCount,
              let hash = row.audioSha256, hash.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              row.recorderRef.wholeMatch(of: /[a-f0-9]{16,64}/) != nil, row.fileId > 0, duration >= 1500,
              (1...VerifiedMinutesAudio.defaultChunkSize).contains(row.chunkSize), total > 0,
              count == (total - 1) / row.chunkSize + 1, row.marksMs.count <= 2000,
              row.marksMs.allSatisfy({ (0...duration).contains($0) }) else { throw MinutesIssue.incomplete }
        let metadata = Metadata(recordingId: row.id.uuidString.lowercased(), sourceFileId: row.fileId,
                                recorderRef: row.recorderRef, recordedAt: Int64(row.recordedAt.timeIntervalSince1970 * 1000),
                                durationMs: duration, totalBytes: total, chunkSize: row.chunkSize, chunkCount: count,
                                audioSha256: hash, marksMs: row.marksMs)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try await perform(.create, row: row, body: encoder.encode(metadata))
    }

    public func putChunk(_ row: MinutesRecording, index: Int, file: URL, sha256: String) async throws -> MinutesReceipt {
        guard let total = row.totalBytes, total > 0, row.chunkSize > 0, index >= 0, index <= (total - 1) / row.chunkSize,
              sha256.wholeMatch(of: /[a-f0-9]{64}/) != nil,
              try file.resourceValues(forKeys: [.fileSizeKey]).fileSize == min(row.chunkSize, total - index * row.chunkSize)
        else { throw MinutesIssue.damagedAudio }
        return try await perform(.chunk(index), row: row, file: file, digest: sha256)
    }

    public func status(_ row: MinutesRecording) async throws -> MinutesReceipt { try await perform(.get, row: row) }
    public func complete(_ row: MinutesRecording) async throws -> MinutesReceipt { try await perform(.complete, row: row) }
    public func cancel(_ row: MinutesRecording) async throws -> MinutesReceipt { try await perform(.cancel, row: row) }

    private enum Operation: Equatable {
        case create, chunk(Int), get, complete, cancel

        func route(_ id: String) -> (String, String, [Int]) {
            let base = "/v2/minutes/uploads"
            switch self {
            case .create: return ("POST", base, [201, 200])
            case .chunk(let i): return ("PUT", "\(base)/\(id)/chunks/\(i)", [200])
            case .get: return ("GET", "\(base)/\(id)", [200])
            case .complete: return ("POST", "\(base)/\(id)/complete", [202, 200])
            case .cancel: return ("POST", "/v2/minutes/recordings/\(id)/cancel", [200])
            }
        }
    }

    private struct Problem: Decodable { let error: String }

    private func perform(_ op: Operation, row: MinutesRecording, body: Data? = nil, file: URL? = nil,
                         digest: String? = nil) async throws -> MinutesReceipt {
        guard row.boundGatewayKey == pairing.gatewayKey, row.issue != .pairingChanged else {
            throw MinutesIssue.pairingChanged
        }
        guard row.remoteID.wholeMatch(of: /[0-9a-fA-F-]{16,64}/) != nil else { throw MinutesIssue.invalidReceipt }
        let (method, path, success) = op.route(row.remoteID)
        let hash = digest ?? HMACSigner.sha256(body ?? Data())
        var lastTimestamp: Int64 = 0
        for attempt in 0...1 {
            try Task.checkCancellation()
            lastTimestamp = max(lastTimestamp + 1, Int64(Date().timeIntervalSince1970 * 1000))
            let timestamp = String(lastTimestamp), nonce = UUID().uuidString
            var request = URLRequest(url: pairing.baseURL.appending(path: String(path.dropFirst())),
                                     cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: file == nil ? 20 : 60)
            request.httpShouldHandleCookies = false
            request.httpMethod = method
            request.httpBody = body
            if method != "GET" {
                request.setValue(file == nil ? "application/json" : "application/octet-stream",
                                 forHTTPHeaderField: "Content-Type")
            }
            let signature = HMACSigner.v2Signature(method: method, pathWithSortedQuery: path, timestamp: timestamp,
                                                   nonce: nonce, deviceId: pairing.deviceId, bodySha256: hash,
                                                   deviceSecret: pairing.deviceSecret)
            request.setValue("v2", forHTTPHeaderField: "X-Bean-Sig-Version")
            request.setValue(pairing.deviceId, forHTTPHeaderField: "X-Bean-Device-Id")
            request.setValue(timestamp, forHTTPHeaderField: "X-Bean-Timestamp")
            request.setValue(nonce, forHTTPHeaderField: "X-Bean-Nonce")
            request.setValue(hash, forHTTPHeaderField: "X-Bean-Body-Sha256")
            request.setValue(signature, forHTTPHeaderField: "X-Bean-Signature")
            let (data, code): (Data, Int)
            do { (data, code) = try await exchange(request, file) }
            catch is CancellationError { throw CancellationError() }
            catch let issue as MinutesIssue { throw issue }
            catch { throw MinutesIssue.network }
            do { try V2Privacy.check(data, deviceSecret: pairing.deviceSecret) }
            catch is MobileAPIError { throw MinutesIssue.invalidReceipt }
            catch { throw code >= 500 ? MinutesIssue.serverUnavailable : MinutesIssue.invalidReceipt }

            if success.contains(code) {
                guard let result = try? JSONDecoder().decode(MinutesReceipt.self, from: data), result.ok,
                      result.recordingId.wholeMatch(of: /[0-9a-fA-F-]{16,64}/) != nil,
                      result.recordingId == row.remoteID || (op == .create && code == 200)
                else { throw MinutesIssue.invalidReceipt }
                if case .chunk(let index) = op {
                    guard result.chunkIndex == index, result.duplicate != nil else { throw MinutesIssue.invalidReceipt }
                } else {
                    guard result.chunkIndex == nil, let state = result.status,
                          ["uploading","verifying","processing","ready","partial","failed","unknown","cancelled"].contains(state)
                    else { throw MinutesIssue.invalidReceipt }
                    if op == .create || op == .get { try result.validateProgress(totalBytes: row.totalBytes) }
                    if op == .get {
                        guard let parts = result.segments, parts.count == result.segmentCount,
                              Set(parts.map(\.partNo)).count == parts.count else { throw MinutesIssue.invalidReceipt }
                    }
                }
                return result
            }
            let problem = try? JSONDecoder().decode(Problem.self, from: data).error
            if [401, 403, 409].contains(code), problem == "NONCE_REPLAY" {
                if attempt == 0 { continue }
                if op != .cancel { throw MinutesIssue.network }
            }
            // A suspended background PUT can outlive its five-minute signature window.
            if case .chunk = op, code == 401, problem == "UNVERIFIED_DEVICE",
               Date().timeIntervalSince1970 - Double(lastTimestamp) / 1_000 >= 300 {
                return try await status(row)
            }
            switch code {
            case 401, 403: throw MinutesIssue.unauthorized
            case 404 where op == .cancel && problem == "RECORDING_NOT_FOUND": throw MinutesIssue.cancelled
            case 409 where op != .get && op != .cancel &&
                ["UPLOAD_NOT_ACTIVE","INCOMPLETE_UPLOAD","UPLOAD_CANCELLED"].contains(problem):
                return try await status(row)
            case 409: throw MinutesIssue.conflict
            case 507: throw MinutesIssue.serverQuotaExceeded
            case 503: throw MinutesIssue.serverUnavailable
            case 408, 425, 429, 500, 502, 504: throw MinutesIssue.network
            default: throw MinutesIssue.serverFailure
            }
        }
        throw MinutesIssue.network
    }
}
