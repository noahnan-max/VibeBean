import Foundation
import XCTest
@testable import FrankBeanCore

private actor MinutesTransport {
    var replies: [(String, String, Int, String)]
    var nonces = Set<String>()
    var timestamps: [String] = []

    init(_ replies: [(String, String, Int, String)]) { self.replies = replies }

    func run(_ req: URLRequest, file: URL?) throws -> (Data, Int) {
        let (method, path, code, payload) = try XCTUnwrap(replies.first)
        replies.removeFirst()
        XCTAssertEqual(req.httpMethod, method)
        XCTAssertEqual(req.url?.path, "/bean" + path)
        func header(_ name: String) throws -> String {
            try XCTUnwrap(req.value(forHTTPHeaderField: "X-Bean-" + name))
        }
        let nonce = try header("Nonce"), stamp = try header("Timestamp")
        XCTAssertTrue(nonces.insert(nonce).inserted)
        timestamps.append(stamp)
        XCTAssertEqual(try header("Sig-Version"), "v2")
        XCTAssertEqual(try header("Device-Id"), V2Fixtures.device)
        let body = try file.map { try Data(contentsOf: $0) } ?? req.httpBody ?? Data()
        let digest = HMACSigner.sha256(body)
        XCTAssertEqual(try header("Body-Sha256"), digest)
        XCTAssertEqual(try header("Signature"), HMACSigner.v2Signature(method: method, pathWithSortedQuery: path,
            timestamp: stamp, nonce: nonce, deviceId: V2Fixtures.device, bodySha256: digest, deviceSecret: V2Fixtures.secret))
        if method == "PUT" {
            XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/octet-stream")
            XCTAssertNotNil(file)
            XCTAssertNil(req.httpBody)
            XCTAssertFalse(body.isEmpty)
        }
        if path == "/v2/minutes/uploads" {
            let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertEqual(meta["destination"] as? String, "feishu_minutes")
            XCTAssertEqual(meta["sourceFileId"] as? Int, 123)
            XCTAssertEqual(meta["recordedAt"] as? Int, 1_797_220_000_000)
            XCTAssertEqual(meta["marksMs"] as? [Int], [80])
            XCTAssertEqual(meta["recorderRef"] as? String, String(repeating: "2", count: 64))
            XCTAssertNil(meta["caseMAC"])
            XCTAssertNil(meta["serial"])
            XCTAssertNil(meta["deviceSecret"])
        }
        return (Data(payload.utf8), code)
    }
}

@MainActor
final class MinutesAPITests: XCTestCase {
    private let base = "/v2/minutes/uploads"
    private let id = UUID(uuidString: V2Fixtures.id)!
    private var remote: String { base + "/" + V2Fixtures.id }
    private var cancel: String { "/v2/minutes/recordings/" + V2Fixtures.id + "/cancel" }
    private var prefix: String { "{\"ok\":true,\"recordingId\":\"\(V2Fixtures.id)\"," }
    private var progress: String { "\"chunkSize\":4,\"chunkCount\":3," }
    private var created: String {
        prefix + progress + "\"status\":\"uploading\",\"uploadedChunks\":0,\"missingRanges\":[[0,2]]}"
    }
    private var completed: String { prefix + "\"status\":\"verifying\"}" }
    private var resumed: String {
        prefix + progress + "\"status\":\"uploading\",\"uploadedChunks\":1,\"missingRanges\":[[0,0],[2,2]]}"
    }
    private var expired: String {
        String(resumed.dropLast()).replacingOccurrences(of: "uploading", with: "cancelled")
            + ",\"errorCode\":\"UPLOAD_EXPIRED\",\"segmentCount\":0,\"segments\":[]}"
    }

    private func client(_ transport: MinutesTransport) throws -> MinutesAPIClient {
        let pairing = try Pairing(address: V2Fixtures.address, deviceId: V2Fixtures.device, deviceSecret: V2Fixtures.secret)
        return MinutesAPIClient(pairing: pairing) { try await transport.run($0, file: $1) }
    }

    private func queued() throws -> MinutesStore {
        let store = try MinutesStore(directory: cacheTestDirectory())
        let data = Data(0..<11)
        let ref = String(repeating: "2", count: 64)
        try store.update {
            $0.handleStarted(fileId: 123, recorderRef: ref, at: V2Fixtures.now, id: id)
            $0.handle(.stopped)
            try $0.finalize(id, fileId: 123, durationMs: 4_000)
            try $0.verifying(id)
        }
        try data.write(to: store.audioURL(id))
        try store.enqueue(id, audio: VerifiedMinutesAudio(fileId: 123, durationMs: 4_000, totalBytes: 11, chunkSize: 4,
                                                         chunkCount: 3, sha256: HMACSigner.sha256(data), marksMs: [80]))
        try store.update { try $0.beginUpload(id, gatewayKey: V2Fixtures.key) }
        return store
    }

    private func ready(_ url: String) -> String {
        prefix + progress + """
        "status":"ready","uploadedChunks":3,"missingRanges":[],"segmentCount":1,"segments":[{"partNo":1,
        "startSec":0,"endSec":4.0,"durationMs":4000,"state":"minutes_ready","errorCode":null,
        "minuteUrl":"\(url)","minuteToken":"obcnExample"}]}
        """
    }

    func testCreateResumeOutOfOrderCompleteAndPoll() async throws {
        let url = "https://demo.feishu.cn/minutes/obcnExample"
        let transport = MinutesTransport([
            ("POST", base, 201, created), ("POST", base, 200, resumed),
            ("GET", remote, 200, String(resumed.dropLast()) + ",\"segmentCount\":0,\"segments\":[]}"),
            ("PUT", remote + "/chunks/2", 200, prefix + "\"chunkIndex\":2,\"duplicate\":false}"),
            ("PUT", remote + "/chunks/0", 200, prefix + "\"chunkIndex\":0,\"duplicate\":true}"),
            ("POST", remote + "/complete", 202, completed), ("GET", remote, 200, ready(url))
        ])
        let api = try client(transport)
        var store = try queued()
        func row() throws -> MinutesRecording { try XCTUnwrap(store.machine[id]) }
        func accept(_ receipt: MinutesReceipt) throws { try store.accept(receipt, for: id, gatewayKey: V2Fixtures.key) }
        let metadata = try row()
        XCTAssertEqual(metadata.transferStep(reconciled: false), .create)
        try await accept(api.create(metadata))
        XCTAssertEqual(try row().nextChunk, 0)
        try await accept(api.create(metadata))
        store = try MinutesStore(directory: store.directory)
        XCTAssertEqual(try row().state, .uploading)
        XCTAssertEqual(try row().transferStep(reconciled: false), .status)
        try await accept(api.status(row()))
        XCTAssertEqual(try row().missingRanges, [[0, 0], [2, 2]])
        XCTAssertEqual(try row().transferStep(reconciled: true), .chunk(0))
        for index in [2, 0] {
            let file = store.chunkTempURL(id, index: index)
            let chunk = try VerifiedMinutesAudio.extractChunk(from: store.audioURL(id), index: index, chunkSize: 4,
                                                             totalBytes: 11, to: file)
            try await accept(api.putChunk(row(), index: index, file: file, sha256: chunk.sha256))
            store.removeChunk(id, index: index)
        }
        XCTAssertEqual(try row().uploadFraction, 1)
        XCTAssertEqual(try row().transferStep(reconciled: true), .complete)
        XCTAssertEqual(try row().transferStep(reconciled: false), .status)
        XCTAssertNil(try row().nextChunk)
        try await accept(api.complete(row()))
        XCTAssertEqual(try row().state, .serverProcessing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
        try await accept(api.status(row()))
        XCTAssertEqual(try row().state, .completed)
        XCTAssertNil(try row().transferStep(reconciled: true))
        XCTAssertEqual(try row().segments.first?.minuteToken, "obcnExample")
        XCTAssertEqual(try row().readySegmentURLs.first?.absoluteString, url)
        let remaining = await transport.replies.count
        XCTAssertEqual(remaining, 0)
    }

    func testExpiredUploadRetainsAudioAcrossRestartAndRebuildsEveryChunk() async throws {
        let oldID = UUID().uuidString.lowercased()
        let transport = MinutesTransport([
            ("POST", base, 200, resumed.replacingOccurrences(of: V2Fixtures.id, with: oldID)),
            ("GET", base + "/" + oldID, 200, expired.replacingOccurrences(of: V2Fixtures.id, with: oldID)),
            ("POST", base, 201, created),
            ("PUT", remote + "/chunks/0", 200, prefix + "\"chunkIndex\":0,\"duplicate\":false}"),
            ("PUT", remote + "/chunks/1", 200, prefix + "\"chunkIndex\":1,\"duplicate\":false}"),
            ("PUT", remote + "/chunks/2", 200, prefix + "\"chunkIndex\":2,\"duplicate\":false}"),
            ("POST", remote + "/complete", 202, completed)
        ])
        let api = try client(transport)
        var store = try queued()
        func row() throws -> MinutesRecording { try XCTUnwrap(store.machine[id]) }
        func accept(_ receipt: MinutesReceipt) throws { try store.accept(receipt, for: id, gatewayKey: V2Fixtures.key) }
        let audio = store.audioURL(id)
        let original = try Data(contentsOf: audio)
        try await accept(api.create(row()))
        XCTAssertEqual(try row().uploadedChunks, 1)
        try store.update { try $0.fail(id, issue: .network) }
        try await accept(api.status(row()))
        store = try MinutesStore(directory: store.directory)
        let review = try row()
        XCTAssertEqual(review.state, .needsReview)
        XCTAssertEqual(review.issue, .incomplete)
        XCTAssertEqual(review.errorCode, "UPLOAD_EXPIRED")
        XCTAssertTrue(review.needsLocalAudio)
        XCTAssertTrue(review.canRetry)
        XCTAssertFalse(review.hasServerSession)
        XCTAssertFalse(review.creationPending)
        XCTAssertNil(review.serverRecordingID)
        XCTAssertNil(review.serverStatus)
        XCTAssertEqual(review.uploadedChunks, 0)
        XCTAssertEqual(review.missingRanges, [])
        XCTAssertNil(review.retryAt)
        XCTAssertNil(review.transferStep(reconciled: true))
        XCTAssertEqual(try Data(contentsOf: audio), original)
        try store.update { try $0.retry(id) }
        XCTAssertEqual(try row().state, .queued)
        XCTAssertNil(try row().errorCode)
        XCTAssertEqual(try row().transferStep(reconciled: true), .create)
        try store.update { try $0.beginUpload(id, gatewayKey: V2Fixtures.key) }
        try await accept(api.create(row()))
        var uploaded = Data()
        for index in 0..<3 {
            XCTAssertEqual(try row().transferStep(reconciled: true), .chunk(index))
            let file = store.chunkTempURL(id, index: index)
            let chunk = try VerifiedMinutesAudio.extractChunk(from: audio, index: index, chunkSize: 4,
                                                             totalBytes: original.count, to: file)
            try await accept(api.putChunk(row(), index: index, file: file, sha256: chunk.sha256))
            uploaded.append(try Data(contentsOf: file))
        }
        XCTAssertEqual(uploaded, original)
        XCTAssertEqual(try row().transferStep(reconciled: true), .complete)
        try await accept(api.complete(row()))
        XCTAssertEqual(try row().state, .serverProcessing)
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
    }

    func testExpiryRequiresNoSegmentsAndNoUserCancellation() async throws {
        let sparse = prefix + progress + """
        "status":"cancelled","errorCode":"UPLOAD_EXPIRED","uploadedChunks":0,"missingRanges":[[0,2]]}
        """
        let withSegment = ready("https://example.feishu.cn/minutes/part")
            .replacingOccurrences(of: "\"status\":\"ready\"", with: "\"status\":\"cancelled\",\"errorCode\":\"UPLOAD_EXPIRED\"")
        for (body, userCancelled, recoverable) in [(sparse, false, true), (expired, true, false), (withSegment, false, false)] {
            let store = try queued()
            if userCancelled { try store.update { try $0.requestCancel(id) } }
            let receipt = try JSONDecoder().decode(MinutesReceipt.self, from: Data(body.utf8))
            try store.accept(receipt, for: id, gatewayKey: V2Fixtures.key)
            let row = try XCTUnwrap(store.machine[id])
            XCTAssertEqual(row.state, recoverable ? .needsReview : .cancelled)
            XCTAssertFalse(row.cancelPending)
            XCTAssertEqual(row.canRetry, recoverable)
            XCTAssertEqual(row.needsLocalAudio, recoverable)
            XCTAssertEqual(FileManager.default.fileExists(atPath: store.audioURL(id).path), recoverable)
        }
    }

    func testConflictReconcileCancelAndIsolation() async throws {
        let transport = MinutesTransport([
            ("POST", base, 201, created),
            ("POST", remote + "/complete", 409, "{\"error\":\"INCOMPLETE_UPLOAD\",\"missingRanges\":[[0,0],[2,2]]}"),
            ("GET", remote, 200, String(resumed.dropLast()) + ",\"segmentCount\":0,\"segments\":[]}"),
            ("POST", cancel, 200, prefix + "\"status\":\"cancelled\"}")
        ])
        let api = try client(transport)
        let store = try queued()
        try await store.accept(api.create(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
        let pending = try XCTUnwrap(store.machine[id])
        var isolated = store.machine
        isolated.checkGateway("another")
        XCTAssertEqual(isolated[id]?.issue, .pairingChanged)
        XCTAssertFalse(isolated[id]!.canRetry)
        do { _ = try await api.status(isolated[id]!); XCTFail() }
        catch { XCTAssertEqual(error as? MinutesIssue, .pairingChanged) }
        try await store.accept(api.complete(pending), for: id, gatewayKey: V2Fixtures.key)
        XCTAssertEqual(store.machine[id]?.missingRanges, [[0, 0], [2, 2]])
        try store.cancel(id)
        XCTAssertTrue(store.machine[id]!.cancelPending)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
        try await store.accept(api.cancel(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
        XCTAssertEqual(store.machine[id]?.state, .cancelled)
        XCTAssertFalse(store.machine[id]!.cancelPending)
    }

    func testDeduplicatedServerIDAndTerminalSnapshots() async throws {
        for (status, expected) in [("partial", MinutesLocalState.partial), ("failed", .failed), ("unknown", .needsReview)] {
            let store = try queued()
            let remoteID = UUID().uuidString.lowercased()
            let snapshot = ready("https://example.feishu.cn/minutes/obcnPart1")
                .replacingOccurrences(of: "\"ready\"", with: "\"\(status)\"")
                .replacingOccurrences(of: V2Fixtures.id, with: remoteID)
            let resumed = created.replacingOccurrences(of: "uploading", with: status)
                .replacingOccurrences(of: V2Fixtures.id, with: remoteID)
            let transport = MinutesTransport([("POST", base, 200, resumed), ("GET", base + "/" + remoteID, 200, snapshot)])
            let api = try client(transport)
            try await store.accept(api.create(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
            XCTAssertEqual(store.machine[id]?.remoteID, remoteID)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
            XCTAssertEqual(store.machine[id]?.state, .serverProcessing)
            try await store.accept(api.status(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
            try store.update { $0.checkGateway("other") }
            XCTAssertEqual(store.machine[id]?.state, expected)
            XCTAssertFalse(store.machine[id]!.canRetry)
            XCTAssertFalse(store.machine[id]!.canCancel)
        }
    }

    func testUploadNotActiveAndRestoredCleanup() async throws {
        let store = try queued()
        let transport = MinutesTransport([
            ("POST", base, 201, created),
            ("PUT", remote + "/chunks/0", 409, "{\"error\":\"UPLOAD_NOT_ACTIVE\"}"),
            ("GET", remote, 200, ready("https://team.feishu.cn/minutes/obcnDone"))
        ])
        let api = try client(transport)
        try await store.accept(api.create(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
        let file = store.chunkTempURL(id, index: 0)
        let part = try VerifiedMinutesAudio.extractChunk(from: store.audioURL(id), index: 0,
                                                        chunkSize: 4, totalBytes: 11, to: file)
        let restored = try MinutesStore(directory: store.directory, deferChunkCleanup: true)
        restored.cleanChunks(keeping: [file.lastPathComponent])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        let result = try await api.putChunk(restored.machine[id]!, index: 0, file: file, sha256: part.sha256)
        try restored.accept(result, for: id, gatewayKey: V2Fixtures.key)
        XCTAssertEqual(restored.machine[id]?.state, .completed)
        let files = [restored.partURL(id), restored.partURL(id).appendingPathExtension("marks"), restored.audioURL(id), file]
        for path in files { try Data([1]).write(to: path) }
        _ = try MinutesStore(directory: store.directory)
        for path in files { XCTAssertFalse(FileManager.default.fileExists(atPath: path.path)) }
    }

    func testCancellationPersistsUntilConfirmedAndOfflineCreateCanBeCancelled() async throws {
        let store = try queued()
        let transport = MinutesTransport([("POST", base, 201, created), ("POST", remote + "/complete", 200, completed),
                                          ("POST", cancel, 200, prefix + "\"status\":\"processing\"}"),
                                          ("POST", cancel, 200, prefix + "\"status\":\"cancelled\"}")])
        let api = try client(transport)
        func accept(_ receipt: MinutesReceipt) throws { try store.accept(receipt, for: id, gatewayKey: V2Fixtures.key) }
        try await accept(api.create(store.machine[id]!))
        try await accept(api.complete(store.machine[id]!))
        try store.cancel(id)
        try await accept(api.cancel(store.machine[id]!))
        XCTAssertTrue(store.machine[id]!.cancelPending)
        try store.update { try $0.fail(id, issue: .network, now: V2Fixtures.now) }
        let restored = try MinutesStore(directory: store.directory)
        XCTAssertTrue(restored.machine[id]!.cancelPending)
        XCTAssertEqual(restored.machine[id]?.transferStep(reconciled: false), .cancel)
        XCTAssertEqual(restored.machine[id]?.retryAt, V2Fixtures.now.addingTimeInterval(5))
        try await restored.accept(api.cancel(restored.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
        XCTAssertEqual(restored.machine[id]?.state, .cancelled)

        let offline = try queued()
        try offline.update { try $0.fail(id, issue: .network) }
        try offline.cancel(id)
        let missing = try client(MinutesTransport([("POST", cancel, 404, "{\"error\":\"RECORDING_NOT_FOUND\"}")]))
        do { _ = try await missing.cancel(offline.machine[id]!); XCTFail() }
        catch let issue as MinutesIssue {
            XCTAssertEqual(issue, .cancelled)
            try offline.update { try $0.fail(id, issue: issue) }
        }
        XCTAssertEqual(offline.machine[id]?.state, .cancelled)
        XCTAssertFalse(offline.machine[id]!.creationPending)
        XCTAssertFalse(offline.machine[id]!.cancelPending)
        XCTAssertNil(offline.machine[id]?.retryAt)
        XCTAssertNil(offline.machine[id]?.transferStep(reconciled: false))
    }

    func testCancelMissingSessionAndPermanentErrorsStopBackgroundWork() async throws {
        for (code, problem, expected) in [(404, "RECORDING_NOT_FOUND", MinutesIssue.cancelled),
            (404, "NOT_FOUND", .serverFailure), (401, "UNVERIFIED_DEVICE", .unauthorized),
            (403, "SCOPE_REQUIRED", .unauthorized), (409, "RECORDING_CONFLICT", .conflict),
            (409, "UPLOAD_CANCELLED", .conflict), (200, "BAD_RECEIPT", .invalidReceipt)] {
            let store = try queued()
            let transport = MinutesTransport([("POST", base, 201, created),
                                              ("POST", cancel, code, "{\"error\":\"\(problem)\"}")])
            let api = try client(transport)
            try await store.accept(api.create(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
            try store.cancel(id)
            try store.update { try $0.fail(id, issue: .network, now: V2Fixtures.now) }
            do { _ = try await api.cancel(store.machine[id]!); XCTFail("Expected \(expected)") }
            catch let issue as MinutesIssue {
                XCTAssertEqual(issue, expected)
                try store.update { try $0.fail(id, issue: issue) }
            }
            let row = try XCTUnwrap(MinutesStore(directory: store.directory).machine[id])
            XCTAssertEqual(row.state, expected == .cancelled ? .cancelled : .needsReview)
            XCTAssertEqual(row.issue, expected)
            XCTAssertEqual(row.cancellationFailed, expected != .cancelled)
            XCTAssertFalse(row.cancelPending)
            XCTAssertFalse(row.creationPending)
            XCTAssertNil(row.retryAt)
            XCTAssertNil(row.transferStep(reconciled: false))
            XCTAssertFalse(row.needsLocalAudio)
            XCTAssertFalse(row.canRetry)
        }
    }

    func testRepeatedNonceConflictDuringCancelDoesNotScheduleAnotherUpload() async throws {
        let store = try queued()
        let replay = ("POST", cancel, 409, "{\"error\":\"NONCE_REPLAY\"}")
        let transport = MinutesTransport([("POST", base, 201, created), replay, replay])
        let api = try client(transport)
        try await store.accept(api.create(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
        try store.cancel(id)
        do { _ = try await api.cancel(store.machine[id]!); XCTFail() }
        catch let issue as MinutesIssue {
            XCTAssertEqual(issue, .conflict)
            try store.update { try $0.fail(id, issue: issue) }
        }
        let row = try XCTUnwrap(store.machine[id])
        XCTAssertFalse(row.cancelPending)
        XCTAssertNil(row.retryAt)
        XCTAssertNil(row.transferStep(reconciled: true))
        XCTAssertThrowsError(try store.update { try $0.retry(id) })
    }

    func testCancelBacksOffOnlyForTransientErrors() async throws {
        let store = try queued()
        let transport = MinutesTransport([("POST", base, 201, created),
                                          ("POST", cancel, 503, "{\"error\":\"MINUTES_UNAVAILABLE\"}")])
        let api = try client(transport)
        try await store.accept(api.create(store.machine[id]!), for: id, gatewayKey: V2Fixtures.key)
        try store.cancel(id)
        let pairing = try Pairing(address: V2Fixtures.address, deviceId: V2Fixtures.device, deviceSecret: V2Fixtures.secret)
        let offline = MinutesAPIClient(pairing: pairing) { _, _ in throw URLError(.notConnectedToInternet) }
        for (client, expected, delay) in [(offline, MinutesIssue.network, 5.0), (api, .serverUnavailable, 10.0)] {
            do { _ = try await client.cancel(store.machine[id]!); XCTFail() }
            catch let issue as MinutesIssue {
                XCTAssertEqual(issue, expected)
                try store.update { try $0.fail(id, issue: issue, now: V2Fixtures.now) }
            }
            let row = try XCTUnwrap(store.machine[id])
            XCTAssertTrue(row.cancelPending)
            XCTAssertEqual(row.retryAt, V2Fixtures.now.addingTimeInterval(delay))
            XCTAssertEqual(row.transferStep(reconciled: true), .cancel)
        }
    }

    func testErrorsReplayAndPrivateFields() async throws {
        let row = try XCTUnwrap(queued().machine[id])
        for (status, code, issue) in [(409, "RECORDING_CONFLICT", MinutesIssue.conflict),
            (404, "RECORDING_NOT_FOUND", .serverFailure),
            (409, "CHUNK_CONFLICT", .conflict), (507, "STORAGE_QUOTA_EXCEEDED", .serverQuotaExceeded),
            (503, "MINUTES_UNAVAILABLE", .serverUnavailable), (503, "MINUTES_DISABLED", .serverUnavailable),
            (501, "NOT_IMPLEMENTED", .serverFailure),
            (401, "UNVERIFIED_DEVICE", .unauthorized), (403, "SCOPE_REQUIRED", .unauthorized)] {
            let api = try client(MinutesTransport([("POST", base, status, "{\"error\":\"\(code)\"}")]))
            do { _ = try await api.create(row); XCTFail() }
            catch { XCTAssertEqual(error as? MinutesIssue, issue) }
        }
        for code in [401, 403, 409] {
            let transport = MinutesTransport([("POST", base, code, "{\"error\":\"NONCE_REPLAY\"}"),
                                              ("POST", base, 201, created)])
            _ = try await client(transport).create(row)
            let stamps = await transport.timestamps
            XCTAssertEqual(Set(stamps).count, 2)
        }
        for payload in [String(created.dropLast()) + ",\"deviceSecret\":\"redacted\"}",
                        created.replacingOccurrences(of: "[0,2]", with: "[0,3]")] {
            do { _ = try await client(MinutesTransport([("POST", base, 201, payload)])).create(row); XCTFail() }
            catch { XCTAssertEqual(error as? MinutesIssue, .invalidReceipt) }
        }
        for url in ["http://example.com/a", "https:///empty", "javascript:alert(1)", "https://user@host/x"] {
            let result = try await client(MinutesTransport([("GET", remote, 200, ready(url))])).status(row)
            XCTAssertNil(result.segments?.first?.minuteUrl)
        }
    }
}
