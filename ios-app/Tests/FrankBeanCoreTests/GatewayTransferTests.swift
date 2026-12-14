import Foundation
import OpenBeanKit
import XCTest
@testable import FrankBeanCore

/// Sign real requests and drive the same foreground transfer code as the app, without a socket.
@MainActor
final class GatewayTransferTests: XCTestCase {
    private let id = UUID()
    private let secret = String(repeating: "ab", count: 32)

    private func queued(_ store: OutboxStore, id: UUID, fileID: UInt32) throws {
        try store.update {
            $0.handle(.started(fileId: fileID), id: id)
            $0.handle(.stopped)
            try $0.finalize(id, fileId: fileID, durationMs: 2000)
            try $0.verifying(id)
        }
        let audio = try VerifiedAudio(file: RecordingFile(id: fileID, endTime: nil, durationMs: 2000),
                                      data: Data(OggOpus.mux(frames: Array(repeating: [0x78, 1], count: 100))))
        try store.enqueue(id, audio: audio)
    }

    private func withUpload(_ body: (OutboxStore, Pairing, BeanCommand) async throws -> Void) async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try OutboxStore(directory: dir)
        try queued(store, id: id, fileID: 123)
        let pairing = try Pairing(address: "https://bridge.example", deviceId: "phone-a", deviceSecret: secret)
        try store.update { try $0.beginUpload(id, gatewayKey: pairing.gatewayKey) }
        try await body(store, pairing, XCTUnwrap(store.machine[id]))
    }

    private func response(_ status: String, hash: String? = nil, error: String? = nil) throws -> Data {
        var body: [String: Any] = ["ok": true, "commandId": id.uuidString, "status": status]
        body["audioSha256"] = hash
        body["errorCode"] = error
        return try JSONSerialization.data(withJSONObject: body)
    }

    private func problem(_ code: String) -> Data { Data("{\"error\":\"\(code)\"}".utf8) }

    func testAttemptedCancellationRejects404NetworkErrorsAndNonterminalReplies() async throws {
        try await withUpload { store, pairing, row in
            try store.update { try $0.requestCancel(id) }
            let pending = try XCTUnwrap(store.machine[id])
            XCTAssertFalse(pending.canCancelLocally)
            XCTAssertThrowsError(try store.cancelLocal(id))
            for code in [404, 0, 202, 200, 500] {
                let gateway = GatewayTransfer(store: store) { request, file in
                    XCTAssertEqual(request.httpMethod, "POST")
                    XCTAssertEqual(request.url?.path, "/v1/commands/\(row.id.uuidString.lowercased())/cancel")
                    XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bean-Device-Id"), pairing.deviceId)
                    XCTAssertNil(file)
                    if code == 0 { throw URLError(.timedOut) }
                    return (try self.response(code == 200 ? "queued" : "cancelled"), code)
                }
                do {
                    try store.accept(await gateway.cancel(pending, pairing: pairing))
                    XCTFail("Unexpected cancellation for HTTP \(code)")
                } catch {
                    let restored = try OutboxStore(directory: store.directory)
                    XCTAssertEqual(restored.machine[self.id], pending)
                    XCTAssertTrue(pending.cancelPending)
                    XCTAssertNoThrow(try restored.checkedFile(self.id))
                }
            }
        }
    }

    func testBackgroundCancellationKeepsFileUntilTerminal200() async throws {
        for status in ["completed", "cancelled"] {
            try await withUpload { store, pairing, row in
                try store.update {
                    try $0.background(id, taskId: 8)
                    try $0.requestCancel(id)
                }
                let restored = try OutboxStore(directory: store.directory)
                XCTAssertEqual(restored.machine.availableUploads(reserved: []), 1)
                XCTAssertThrowsError(try restored.update { try $0.stopBackgroundUpload(id, taskId: 9) })
                try restored.update { try $0.stopBackgroundUpload(id, taskId: 8) }
                XCTAssertEqual(restored.machine.availableUploads(reserved: []), 2)
                let pending = try XCTUnwrap(restored.machine[id])
                XCTAssertThrowsError(try restored.cancelLocal(id))
                let late = try GatewayReceipt.parse(response("queued", hash: row.audioSha256),
                                                    code: 202, for: row, operation: .audio)
                XCTAssertThrowsError(try restored.accept(late))
                let gateway = GatewayTransfer(store: restored) { request, _ in
                    XCTAssertEqual(request.httpMethod, "POST")
                    XCTAssertNoThrow(try restored.checkedFile(row.id))
                    return (try self.response(status), 200)
                }
                try restored.accept(await gateway.cancel(pending, pairing: pairing))
                XCTAssertEqual(restored.machine[id]?.serverStatus?.rawValue, status)
                XCTAssertEqual(restored.machine[id]?.cancelPending, false)
                XCTAssertFalse(FileManager.default.fileExists(atPath: restored.audioURL(id).path))
            }
        }
    }

    func testDeliveryInProgressPollsWithoutLocalCancelOrDuplicatePut() async throws {
        try await withUpload { store, pairing, _ in
            try store.update {
                try $0.uploadFailed(id, issue: .network)
                try $0.requestCancel(id)
            }
            let pending = try XCTUnwrap(store.machine[id])
            var methods: [String] = []
            let gateway = GatewayTransfer(store: store) { request, _ in
                methods.append(request.httpMethod!)
                if request.httpMethod == "POST" { return (self.problem("DELIVERY_IN_PROGRESS"), 409) }
                return (try self.response(methods.count == 2 ? "dispatching" : "completed"), 200)
            }
            do {
                _ = try await gateway.cancel(pending, pairing: pairing)
                XCTFail("Dispatching is not a cancellation receipt")
            } catch { XCTAssertEqual(error as? BeanIssue, .deliveryInProgress) }
            XCTAssertTrue(try XCTUnwrap(store.machine[id]).cancelPending)
            XCTAssertThrowsError(try store.cancelLocal(id))
            XCTAssertNoThrow(try store.checkedFile(id))
            try store.accept(await gateway.cancel(pending, pairing: pairing))
            XCTAssertEqual(methods, ["POST", "GET", "POST", "GET"])
            XCTAssertEqual(store.machine[id]?.serverStatus, .completed)
        }
    }

    func testGatewayAndDeviceIdAreFrozenBeforeFirstRequest() async throws {
        for (address, device) in [("https://new.example", "phone-a"), ("https://bridge.example", "phone-b")] {
            try await withUpload { store, pairing, row in
                let other = try Pairing(address: address, deviceId: device, deviceSecret: secret)
                let recovered = try OutboxStore(directory: store.directory)
                XCTAssertEqual(recovered.machine[id]?.boundGatewayKey, "https://bridge.example|phone-a")
                XCTAssertEqual(recovered.machine[id]?.attempts, 1)
                XCTAssertEqual(recovered.machine[id]?.state, .uploading)
                for op in [Pairing.Operation.audio, .status, .cancel] {
                    XCTAssertThrowsError(try other.request(op, for: row)) {
                        XCTAssertEqual($0 as? BeanIssue, .pairingChanged)
                    }
                }
                try recovered.update {
                    try $0.uploadFailed(id, issue: .network)
                    try $0.retry(id)
                }
                XCTAssertThrowsError(try recovered.update { try $0.beginUpload(id, gatewayKey: other.gatewayKey) })
                try recovered.update { $0.checkGateway(other.gatewayKey) }
                let reviewed = try XCTUnwrap(OutboxStore(directory: store.directory).machine[id])
                XCTAssertEqual(reviewed.state, .needsReview)
                XCTAssertEqual(reviewed.issue, .pairingChanged)
                XCTAssertEqual(reviewed.boundGatewayKey, pairing.gatewayKey)
                XCTAssertFalse(reviewed.canCancel || reviewed.canRetry || reviewed.canRefresh)
                XCTAssertNoThrow(try recovered.checkedFile(id))
            }
        }
    }

    func testRePairDuringProbeRejectsLateResponseAndStopsRetry() async throws {
        try await withUpload { store, pairing, row in
            var methods: [String] = []
            let gateway = GatewayTransfer(store: store) { request, _ in
                methods.append(request.httpMethod!)
                if request.httpMethod == "PUT" { return (self.problem("NONCE_REPLAY"), 409) }
                try store.update { $0.checkGateway("https://other.example|phone-a") }
                return (Data(), 404)
            }
            do {
                _ = try await gateway.upload(row, pairing: pairing)
                XCTFail("A stale lookup must not trigger another upload")
            } catch { XCTAssertEqual(error as? BeanIssue, .invalidTransition) }
            XCTAssertEqual(methods, ["PUT", "GET"])
            XCTAssertEqual(store.machine[id]?.issue, .pairingChanged)
            XCTAssertNoThrow(try store.checkedFile(id))
        }
    }

    func testOldPairingBlocksBackgroundCancelAndAcceptedStatusLookup() async throws {
        for cancelling in [true, false] {
            try await withUpload { store, pairing, row in
                if cancelling {
                    try store.update {
                        try $0.background(id, taskId: 12)
                        try $0.requestCancel(id)
                    }
                } else {
                    try store.accept(GatewayReceipt.parse(response("queued", hash: row.audioSha256),
                                                          code: 202, for: row, operation: .audio))
                }
                let other = try Pairing(address: "https://other.example", deviceId: pairing.deviceId,
                                        deviceSecret: secret)
                try store.update { $0.checkGateway(other.gatewayKey) }
                let reviewed = try XCTUnwrap(store.machine[id])
                XCTAssertNil(reviewed.backgroundTaskId)
                XCTAssertEqual(reviewed.state, .needsReview)
                XCTAssertEqual(reviewed.issue, .pairingChanged)
                XCTAssertFalse(reviewed.canRefresh)
                let gateway = GatewayTransfer(store: store) { _, _ in
                    XCTFail("Must not contact a new gateway")
                    return (Data(), 404)
                }
                do {
                    if cancelling { _ = try await gateway.cancel(reviewed, pairing: other) }
                    else { _ = try await gateway.status(reviewed, pairing: other) }
                    XCTFail("Wrong gateway")
                } catch { XCTAssertEqual(error as? BeanIssue, .pairingChanged) }
            }
        }
    }

    func testLegacyAttemptWithoutBindingCannotBeAdoptedOrLocallyCancelled() async throws {
        try await withUpload { store, pairing, _ in
            let index = store.directory.appending(path: "outbox.json")
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [String: Any])
            var rows = try XCTUnwrap(json["commands"] as? [[String: Any]])
            rows[0].removeValue(forKey: "boundGatewayKey")
            json["commands"] = rows
            try JSONSerialization.data(withJSONObject: json).write(to: index)
            let legacy = try OutboxStore(directory: store.directory)
            try legacy.update { try $0.requestCancel(id) }
            XCTAssertThrowsError(try legacy.cancelLocal(id))
            try legacy.update { $0.checkGateway(pairing.gatewayKey) }
            XCTAssertEqual(legacy.machine[id]?.issue, .pairingChanged)
            XCTAssertNoThrow(try legacy.checkedFile(id))
        }
    }

    func test409ErrorMappingIncludesUnknownAndMalformedBodies() async throws {
        try await withUpload { _, _, row in
            for (body, expected) in [(problem("NONCE_REPLAY"), BeanIssue.nonceReplay),
                                     (problem("DELIVERY_IN_PROGRESS"), .deliveryInProgress),
                                     (problem("COMMAND_AUDIO_CONFLICT"), .conflict),
                                     (problem("OTHER"), .conflict), (Data(), .conflict)] {
                for op in [Pairing.Operation.audio, .cancel, .status] {
                    XCTAssertThrowsError(try GatewayReceipt.parse(body, code: 409, for: row, operation: op)) {
                        XCTAssertEqual($0 as? BeanIssue, expected)
                    }
                }
            }
        }
    }

    func testNonceReplayUsesFreshGetAndOnlyRetriesPutAfter404() async throws {
        for exists in [true, false] {
            try await withUpload { store, pairing, row in
                var requests: [URLRequest] = []
                let gateway = GatewayTransfer(store: store) { request, file in
                    requests.append(request)
                    XCTAssertEqual(file, request.httpMethod == "PUT" ? store.audioURL(row.id) : nil)
                    switch requests.count {
                    case 1: return (self.problem("NONCE_REPLAY"), 409)
                    case 2: return exists ? (try self.response("queued", hash: row.audioSha256), 200) : (Data(), 404)
                    default: return (try self.response("queued", hash: row.audioSha256), 202)
                    }
                }
                try store.accept(await gateway.upload(row, pairing: pairing))
                XCTAssertEqual(requests.map(\.httpMethod), exists ? ["PUT", "GET"] : ["PUT", "GET", "PUT"])
                XCTAssertEqual(requests[1].url?.path, "/v1/commands/\(id.uuidString.lowercased())")
                for name in ["Timestamp", "Nonce", "Signature"] {
                    let values = requests.compactMap { $0.value(forHTTPHeaderField: "X-Bean-" + name) }
                    XCTAssertEqual(Set(values).count, requests.count)
                }
                XCTAssertEqual(store.machine[id]?.state, .serverAccepted)
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
            }
        }
    }

    func testRetryable409KeepsAudioWhenStatusUnavailable() async throws {
        for (code, issue) in [("NONCE_REPLAY", BeanIssue.nonceReplay), ("DELIVERY_IN_PROGRESS", .deliveryInProgress)] {
            try await withUpload { store, pairing, row in
                var methods: [String] = []
                let gateway = GatewayTransfer(store: store) { request, _ in
                    methods.append(request.httpMethod!)
                    if request.httpMethod == "GET" {
                        let restored = try OutboxStore(directory: store.directory)
                        XCTAssertEqual(restored.machine[row.id]?.issue, issue)
                        XCTAssertThrowsError(try restored.update { try $0.background(row.id, taskId: 99) })
                        return (Data(), issue == .nonceReplay ? 503 : 404)
                    }
                    return (self.problem(code), 409)
                }
                do {
                    _ = try await gateway.upload(row, pairing: pairing)
                    XCTFail("Missing status must not be treated as success")
                } catch {
                    XCTAssertEqual(error as? BeanIssue, issue)
                    try store.update { try $0.uploadFailed(id, issue: issue) }
                }
                XCTAssertEqual(methods, ["PUT", "GET"])
                XCTAssertEqual(store.machine[id]?.state, .queued)
                XCTAssertNotNil(store.machine[id]?.retryAt)
                XCTAssertNoThrow(try store.checkedFile(id))
            }
        }
    }

    func testBackgroundReplaySurvivesRelaunchAndOnly404UnlocksNewPut() async throws {
        try await withUpload { store, pairing, row in
            try store.update {
                try $0.background(id, taskId: 19)
                try $0.reconcile(id, taskId: 19, after: .nonceReplay)
            }
            let recovered = try OutboxStore(directory: store.directory)
            let pending = try XCTUnwrap(recovered.machine[id])
            XCTAssertNil(pending.backgroundTaskId)
            XCTAssertEqual(pending.issue, .nonceReplay)
            XCTAssertThrowsError(try pairing.request(.audio, for: pending))
            XCTAssertThrowsError(try recovered.update { try $0.background(id, taskId: 20) })
            var requests: [URLRequest] = []
            let gateway = GatewayTransfer(store: recovered) { request, _ in
                requests.append(request)
                if request.httpMethod == "GET" { return (Data(), 404) }
                return (try self.response("queued", hash: row.audioSha256), 202)
            }
            let lookup = try await gateway.status(pending, pairing: pairing)
            XCTAssertNil(lookup)
            let ready = try XCTUnwrap(recovered.machine[id])
            XCTAssertNil(ready.issue)
            try recovered.accept(await gateway.upload(ready, pairing: pairing))
            XCTAssertEqual(requests.map(\.httpMethod), ["GET", "PUT"])
            XCTAssertEqual(recovered.machine[id]?.state, .serverAccepted)
        }
    }

    func testCancelDuringPutIgnoresLateSuccessUntilCancelAcknowledged() async throws {
        try await withUpload { store, pairing, row in
            var methods: [String] = []
            let gateway = GatewayTransfer(store: store) { request, _ in
                methods.append(request.httpMethod!)
                if request.httpMethod == "PUT" {
                    try store.update { try $0.requestCancel(row.id) }
                    return (try self.response("queued", hash: row.audioSha256), 202)
                }
                return (try self.response("cancelled"), 200)
            }
            do {
                try store.accept(await gateway.upload(row, pairing: pairing))
                XCTFail("A late PUT took precedence over cancellation")
            } catch { XCTAssertEqual(error as? BeanIssue, .invalidTransition) }
            XCTAssertNoThrow(try store.checkedFile(id))
            let pending = try XCTUnwrap(store.machine[id])
            try store.accept(await gateway.cancel(pending, pairing: pairing))
            XCTAssertEqual(methods, ["PUT", "POST"])
            XCTAssertEqual(store.machine[id]?.serverStatus, .cancelled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
        }
    }

    func testRepeatedNonceReplayBacksOffAndChecksAgainEvenAtRetryLimit() async throws {
        try await withUpload { store, pairing, row in
            var methods: [String] = []
            let gateway = GatewayTransfer(store: store) { request, _ in
                methods.append(request.httpMethod!)
                if request.httpMethod == "GET" { return (Data(), 404) }
                return (self.problem("NONCE_REPLAY"), 409)
            }
            do {
                _ = try await gateway.upload(row, pairing: pairing)
                XCTFail("Replay must not be mistaken for a receipt")
            } catch { XCTAssertEqual(error as? BeanIssue, .nonceReplay) }
            XCTAssertEqual(methods, ["PUT", "GET", "PUT"])
            var clock = Date()
            for _ in 1...10 {
                try store.update { try $0.uploadFailed(id, issue: .nonceReplay, now: clock) }
                let queued = try XCTUnwrap(store.machine[id])
                XCTAssertEqual(queued.state, .queued)
                clock = try XCTUnwrap(queued.retryAt)
                try store.update { try $0.beginUpload(id, gatewayKey: pairing.gatewayKey, now: clock) }
                XCTAssertThrowsError(try pairing.request(.audio, for: XCTUnwrap(store.machine[id])))
            }
            XCTAssertNoThrow(try store.checkedFile(id))
        }
    }

    func testStatusHashMismatchRejectsReceiptAndKeepsAudio() async throws {
        try await withUpload { store, pairing, row in
            let gateway = GatewayTransfer(store: store) { request, _ in
                XCTAssertEqual(request.httpMethod, "GET")
                return (try self.response("completed", hash: "different"), 200)
            }
            do {
                let receipt = try await gateway.status(row, pairing: pairing)
                try store.accept(XCTUnwrap(receipt))
                XCTFail("Different audio")
            } catch {
                XCTAssertEqual(error as? BeanIssue, .conflict)
                try store.update { try $0.uploadFailed(id, issue: .conflict) }
            }
            XCTAssertEqual(store.machine[id]?.state, .needsReview)
            XCTAssertEqual(store.machine[id]?.issue, .conflict)
            XCTAssertNoThrow(try store.checkedFile(id))
        }
    }

    func testConfirmationDeliveryFailurePersistsWarningInsteadOfAction() async throws {
        for status in ["failed", "needs_confirmation"] {
            try await withUpload { store, _, row in
                let reply = try response(status, error: "DELIVERY_UNKNOWN")
                let receipt = try GatewayReceipt.parse(reply, code: 200, for: row, operation: .status)
                XCTAssertEqual(receipt.errorCode, "DELIVERY_UNKNOWN")
                try store.accept(receipt)
                let restored = try XCTUnwrap(OutboxStore(directory: store.directory).machine[id])
                XCTAssertEqual(restored.errorCode, "DELIVERY_UNKNOWN")
                XCTAssertEqual(restored.deliveryWarning, "投递失败/状态未知")
                try store.accept(GatewayReceipt.parse(response("needs_confirmation"), code: 200,
                                                      for: restored, operation: .status))
                XCTAssertNil(store.machine[id]?.deliveryWarning)
            }
        }
    }

    func testTwoUploadSlotsCountReservationsAndSurvivingBackgroundTask() async throws {
        try await withUpload { store, pairing, row in
            let second = UUID(), third = UUID()
            try queued(store, id: second, fileID: 124)
            try queued(store, id: third, fileID: 125)
            try store.update { try $0.background(row.id, taskId: 17) }
            let restored = try OutboxStore(directory: store.directory)
            XCTAssertEqual(restored.machine.availableUploads(reserved: [row.id]), 1)
            XCTAssertEqual(restored.machine.availableUploads(reserved: [second]), 0)
            try restored.update { try $0.beginUpload(second, gatewayKey: pairing.gatewayKey) }
            XCTAssertThrowsError(try restored.update { try $0.beginUpload(third, gatewayKey: pairing.gatewayKey) })
            XCTAssertNil(restored.machine[third]?.boundGatewayKey)
            XCTAssertEqual(restored.machine[third]?.attempts, 0)
            try restored.accept(GatewayReceipt.parse(response("queued", hash: row.audioSha256),
                                                      code: 202, for: row, operation: .audio))
            XCTAssertEqual(restored.machine.availableUploads(reserved: []), 1)
            try restored.update { try $0.beginUpload(third, gatewayKey: pairing.gatewayKey) }
            XCTAssertEqual(restored.machine.commands.filter { $0.state == .uploading }.count, 2)
        }
    }

    func testOrdinarySessionRefusesRedirectWithoutResumingTask() async throws {
        let delegate = RefuseRedirects()
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: .main)
        defer { session.invalidateAndCancel() }
        let url = try XCTUnwrap(URL(string: "https://bridge.example/original"))
        let other = try XCTUnwrap(URL(string: "https://other.example/redirect"))
        let task = session.dataTask(with: url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil, headerFields: nil))
        let result: URLRequest? = await withCheckedContinuation { continuation in
            delegate.urlSession(session, task: task, willPerformHTTPRedirection: response,
                                newRequest: URLRequest(url: other)) { continuation.resume(returning: $0) }
        }
        XCTAssertNil(result)
        XCTAssertEqual(task.state, .suspended)
    }

    func testCancelConvergesOnNeedsConfirmationAndDeliveryUnknownWithoutLooping() async throws {
        // Case 1: POST /cancel returns 200 needs_confirmation (already delivered before cancel)
        try await withUpload { store, pairing, row in
            try store.update { try $0.requestCancel(row.id) }
            let pending = try XCTUnwrap(store.machine[row.id])
            let gateway = GatewayTransfer(store: store) { _, _ in
                (try self.response("needs_confirmation", hash: row.audioSha256), 200)
            }
            try store.accept(await gateway.cancel(pending, pairing: pairing))
            XCTAssertEqual(store.machine[row.id]?.state, .needsReview)
            XCTAssertEqual(store.machine[row.id]?.serverStatus, .confirmation)
            XCTAssertEqual(store.machine[row.id]?.cancelPending, false)
        }
        // Case 2: POST /cancel hits 409 DELIVERY_IN_PROGRESS, then GET settles to failed/DELIVERY_UNKNOWN
        try await withUpload { store, pairing, row in
            try store.update { try $0.requestCancel(row.id) }
            let pending = try XCTUnwrap(store.machine[row.id])
            var methods: [String] = []
            let gateway = GatewayTransfer(store: store) { request, _ in
                methods.append(request.httpMethod ?? "")
                if request.httpMethod == "POST" { return (self.problem("DELIVERY_IN_PROGRESS"), 409) }
                return (try self.response("failed", hash: row.audioSha256, error: "DELIVERY_UNKNOWN"), 200)
            }
            try store.accept(await gateway.cancel(pending, pairing: pairing))
            XCTAssertEqual(methods, ["POST", "GET"])
            XCTAssertEqual(store.machine[row.id]?.state, .failed)
            XCTAssertEqual(store.machine[row.id]?.serverStatus, .failed)
            XCTAssertEqual(store.machine[row.id]?.errorCode, "DELIVERY_UNKNOWN")
            XCTAssertEqual(store.machine[row.id]?.cancelPending, false)
        }
    }
}
