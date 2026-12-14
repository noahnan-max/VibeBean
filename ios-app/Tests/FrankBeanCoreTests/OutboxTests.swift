import Foundation
import XCTest
import OpenBeanKit
@testable import FrankBeanCore

@MainActor
final class OutboxTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_214_000)
    private let id = UUID(uuidString: "11111111-2222-4333-8444-555555555555")!
    private let gatewayKey = "https://bridge.example|test-01"
    private let secret = String(repeating: "ab", count: 32)

    private func withStore(_ body: (OutboxStore) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(OutboxStore(directory: dir))
    }

    private func audio(_ byte: UInt8 = 0x78) throws -> VerifiedAudio {
        try VerifiedAudio(file: RecordingFile(id: 123, endTime: nil, durationMs: 2_000),
                          data: Data(OggOpus.mux(frames: Array(repeating: [byte, 1], count: 100))))
    }

    private func prepare(_ store: OutboxStore) throws {
        try store.update {
            $0.handle(.started(fileId: 123), at: now, id: id)
            $0.handle(.stopped)
            try $0.finalize(id, fileId: 123, durationMs: 2_000)
            try $0.verifying(id)
        }
        try store.enqueue(id, audio: audio())
    }

    private func response(_ status: String = "queued", hash: String? = nil) -> Data {
        let extra = hash.map { ",\"audioSha256\":\"\($0)\"" } ?? ""
        return Data("""
        {"ok":true,"commandId":"\(id)","status":"\(status)","transcriptPreview":"测试","replyPreview":"收到"\(extra)}
        """.utf8)
    }

    func testDedupRestoreAcceptanceAndPoll() async throws {
        try withStore { store in
            try prepare(store)
            try store.enqueue(id, audio: audio())
            XCTAssertThrowsError(try store.enqueue(id, audio: audio(0x77)))
            XCTAssertEqual(store.machine.commands.count, 1)
            let file = try store.checkedFile(id)
            try store.update {
                try $0.beginUpload(id, gatewayKey: gatewayKey)
                try $0.background(id, taskId: 42)
            }
            let recovered = try OutboxStore(directory: store.directory)
            let row = try XCTUnwrap(recovered.machine[id])
            XCTAssertEqual(row.backgroundTaskId, 42)
            XCTAssertEqual(row.state, .uploading)
            XCTAssertThrowsError(try GatewayReceipt.parse(response(hash: "wrong"), code: 200, for: row, operation: .audio))
            XCTAssertThrowsError(try GatewayReceipt.parse(response(), code: 202, for: row, operation: .audio))
            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
            try recovered.accept(GatewayReceipt.parse(response(hash: row.audioSha256), code: 202, for: row, operation: .audio))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertEqual(recovered.machine[id]?.state, .serverAccepted)
            try recovered.accept(GatewayReceipt.parse(response("completed"), code: 200, for: row, operation: .status))
            let done = try XCTUnwrap(OutboxStore(directory: store.directory).machine[id])
            XCTAssertEqual(done.state, .completed)
            XCTAssertEqual(done.transcriptPreview, "测试")
            XCTAssertEqual(done.replyPreview, "收到")
            XCTAssertFalse(done.canRetry)
            try recovered.accept(GatewayReceipt.parse(response("completed"), code: 200, for: done, operation: .status))
            XCTAssertThrowsError(try recovered.accept(GatewayReceipt.parse(response("queued"), code: 200,
                                                                           for: done, operation: .status)))
            XCTAssertEqual(recovered.machine[id]?.state, .completed)
        }
    }

    func testSceneLaunchPreservesPausedStartUntilRestoredStop() async throws {
        try withStore { store in
            try store.update {
                let device = UUID()
                let identity = try RecorderIdentity(id: device, serial: "REC123", caseMAC: "", advertisedMAC: nil)
                try $0.verifyRecorder(identity, confirmedID: device)
                $0.handle(.started(fileId: 77), at: now, id: id)
                $0.handle(.paused)
            }
            let restored = try OutboxStore(directory: store.directory)
            XCTAssertTrue(restored.machine.recording?.paused == true)
            XCTAssertEqual(try restored.update { $0.handle(.stopped) }, id)
            XCTAssertEqual(restored.machine[id]?.fileId, 77)
            XCTAssertEqual(restored.machine[id]?.recordedAt, now)
            XCTAssertEqual(restored.machine[id]?.state, .waitingFileFinalized)
        }
    }

    func testBackgroundTimeoutProbeSurvivesAnotherRestart() async throws {
        try withStore { store in
            try prepare(store)
            try store.update {
                try $0.beginUpload(id, gatewayKey: gatewayKey)
                try $0.background(id, taskId: 21)
            }
            XCTAssertThrowsError(try store.update { try $0.reconcile(id, taskId: 20) })
            try store.update { try $0.reconcile(id, taskId: 21) }
            let restored = try OutboxStore(directory: store.directory)
            let row = try XCTUnwrap(restored.machine[id])
            XCTAssertNil(row.backgroundTaskId)
            XCTAssertEqual(row.state, .uploading)
            XCTAssertThrowsError(try restored.update { try $0.beginUpload(id, gatewayKey: gatewayKey) })
            XCTAssertNoThrow(try restored.checkedFile(id))
            try restored.accept(GatewayReceipt.parse(response("transcribing"), code: 200, for: row, operation: .status))
            XCTAssertEqual(restored.machine[id]?.attempts, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: restored.audioURL(id).path))
        }
    }

    func testStaleBackgroundSignatureIsRetriedAndFreshDenialIsNot() async throws {
        try withStore { store in
            try prepare(store)
            let row = try XCTUnwrap(store.machine[id])
            for (seconds, issue) in [(30.0, BeanIssue.pairing), (301.0, .network)] {
                XCTAssertThrowsError(try GatewayReceipt.parse(Data(), code: 401, for: row, operation: .audio,
                                                              signedAtMs: "1797214000000",
                                                              now: now.addingTimeInterval(seconds))) {
                    XCTAssertEqual($0 as? BeanIssue, issue)
                }
            }
        }
    }

    func testDuplicatePUTAndRemoteCancelDoNotReopenUpload() async throws {
        try withStore { store in
            try prepare(store)
            try store.update { try $0.beginUpload(id, gatewayKey: gatewayKey) }
            let row = try XCTUnwrap(store.machine[id])
            let duplicate = try GatewayReceipt.parse(response(hash: row.audioSha256), code: 200, for: row, operation: .audio)
            try store.accept(duplicate)
            try store.update { try $0.requestCancel(id) }
            XCTAssertThrowsError(try store.accept(duplicate))
            try store.accept(GatewayReceipt.parse(response("cancelled"), code: 200, for: row, operation: .cancel))
            XCTAssertEqual(store.machine[id]?.serverStatus, .cancelled)
            XCTAssertThrowsError(try store.update { try $0.retry(id) })
        }
    }

    func testIntegrityReviewAndRetryKeepOnlyTheOriginalFile() async throws {
        try withStore { store in
            try store.update {
                $0.handle(.started(fileId: 123), at: now, id: id)
                $0.handle(.stopped)
                try $0.finalize(id, fileId: 123, durationMs: 2_000)
                try $0.resumeDownload(id)
                try $0.finalize(id, fileId: 123, durationMs: 2_000)
                try $0.verifying(id)
                try $0.downloadFailed(id)
            }
            XCTAssertThrowsError(try store.enqueue(id, audio: audio()))
            XCTAssertEqual(store.machine[id]?.state, .needsReview)
            try store.update { try $0.retry(id) }
            XCTAssertThrowsError(try store.update { try $0.finalize(id, fileId: 321, durationMs: 2_000) })
            try store.update {
                try $0.finalize(id, fileId: 123, durationMs: 2_000)
                try $0.verifying(id)
            }
            try store.enqueue(id, audio: audio())
            XCTAssertEqual(store.machine[id]?.state, .queued)
        }
    }

    func testRecoveryQuarantinesUnregisteredAudioAndWaitsForRecorder() async throws {
        try withStore { store in
            try store.update {
                $0.mode = .note
                $0.handle(.started(fileId: 123), at: now, id: id)
                $0.handle(.stopped)
                try $0.finalize(id, fileId: 123, durationMs: 2_000)
                $0.handle(.started(fileId: 124))
            }
            let path = store.audioURL(id)
            try Data("partial".utf8).write(to: path)
            let reopened = try OutboxStore(directory: store.directory)
            XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
            XCTAssertEqual(reopened.machine[id]?.state, .waitingFileFinalized)
            XCTAssertEqual(reopened.machine.mode, .note)
            XCTAssertEqual(reopened.machine.recording?.fileId, 124)
            let saved = store.directory.appending(path: "quarantine").appending(path: path.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: saved), Data("partial".utf8))
        }
    }

    func testCorruptedAudioAndIndexFailClosed() async throws {
        try withStore { store in
            try prepare(store)
            try Data("OggS-damaged".utf8).write(to: store.audioURL(id))
            XCTAssertThrowsError(try store.checkedFile(id))
            let index = store.directory.appending(path: "outbox.json")
            try Data("bad".utf8).write(to: index)
            XCTAssertThrowsError(try OutboxStore(directory: store.directory))
            XCTAssertEqual(try Data(contentsOf: index), Data("bad".utf8))
        }
    }

    func testExponentialRetryPersistsAndManualRetryKeepsIdentity() async throws {
        try withStore { store in
            try prepare(store)
            var clock = now
            for attempt in 1...10 {
                try store.update {
                    try $0.beginUpload(id, gatewayKey: gatewayKey, now: clock)
                    try $0.uploadFailed(id, issue: .network, now: clock)
                }
                let row = try XCTUnwrap(store.machine[id])
                if attempt < 10 {
                    let next = try XCTUnwrap(row.retryAt)
                    XCTAssertEqual(next.timeIntervalSince(clock), min(1800, 5 * pow(2.0, Double(attempt - 1))))
                    XCTAssertThrowsError(try store.update { try $0.beginUpload(id, gatewayKey: gatewayKey, now: clock) })
                    clock = next
                } else { XCTAssertEqual(row.state, .failed) }
            }
            XCTAssertEqual(CommandStateMachine.backoff(attempt: 100), 1800)
            let recovered = try OutboxStore(directory: store.directory)
            try recovered.update { try $0.retry(id) }
            XCTAssertEqual(recovered.machine[id]?.recordedAt, now)
            XCTAssertEqual(recovered.machine[id]?.state, .queued)
            XCTAssertNoThrow(try recovered.checkedFile(id))
        }
    }

    func testCancellationPersistsBeforeLocalCleanup() async throws {
        try withStore { store in
            try prepare(store)
            try store.update { try $0.requestCancel(id) }
            let restored = try OutboxStore(directory: store.directory)
            XCTAssertThrowsError(try restored.update { try $0.beginUpload(id, gatewayKey: gatewayKey) })
            try restored.cancelLocal(id)
            XCTAssertEqual(restored.machine[id]?.issue, .cancelled)
            XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
        }
    }

    func testSignedEndpointsAndFreshTransportMetadata() async throws {
        try withStore { store in
            try prepare(store)
            let pairing = try Pairing(address: "http://192.168.1.4:3196/", deviceId: "test-01", deviceSecret: secret)
            try store.update { try $0.beginUpload(id, gatewayKey: pairing.gatewayKey) }
            let row = try XCTUnwrap(store.machine[id])
            let first = try pairing.request(.audio, for: row, now: now)
            let next = try pairing.request(.audio, for: row, now: now.addingTimeInterval(400))
            XCTAssertEqual(first.url?.path, "/v1/commands/\(id.uuidString.lowercased())/audio")
            XCTAssertEqual(first.httpMethod, "PUT")
            XCTAssertEqual(first.value(forHTTPHeaderField: "Content-Type"), "audio/ogg")
            XCTAssertEqual(first.value(forHTTPHeaderField: "X-Bean-Recording-Id"), "123")
            XCTAssertEqual(first.value(forHTTPHeaderField: "X-Bean-Duration-Ms"), "2000")
            XCTAssertEqual(first.value(forHTTPHeaderField: "X-Bean-Mode"), "command")
            XCTAssertEqual(first.value(forHTTPHeaderField: "X-Bean-Body-Sha256"), row.audioSha256)
            XCTAssertEqual(next.value(forHTTPHeaderField: "X-Bean-Recorded-At"), now.ISO8601Format())
            for key in ["Timestamp", "Nonce", "Signature"] {
                XCTAssertNotEqual(first.value(forHTTPHeaderField: "X-Bean-" + key), next.value(forHTTPHeaderField: "X-Bean-" + key))
            }
            try store.update { try $0.requestCancel(id) }
            for op in [Pairing.Operation.status, .cancel] {
                let request = try pairing.request(op, for: XCTUnwrap(store.machine[id]))
                XCTAssertEqual(request.httpMethod, op == .status ? "GET" : "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bean-Body-Sha256"),
                               "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
                XCTAssertNil(request.value(forHTTPHeaderField: "Origin"))
            }
            let health = try Pairing.health(address: "http://192.168.1.4:3196")
            XCTAssertTrue(health.allHTTPHeaderFields?.isEmpty ?? true)
            XCTAssertEqual(health.url?.path, "/health")
            let index = try String(contentsOf: store.directory.appending(path: "outbox.json"), encoding: .utf8)
            XCTAssertFalse(index.contains(secret))
            XCTAssertEqual(row.boundGatewayKey, "http://192.168.1.4:3196/|test-01")
        }
    }

    func testPairingImportAndInvalidValues() async throws {
        let input = Data("""
        {"baseUrl":"https://bridge.example","deviceId":"test-01","deviceSecret":"\(secret)"}
        """.utf8)
        let pairing = try JSONDecoder().decode(Pairing.self, from: input)
        let decoded = try JSONDecoder().decode(Pairing.self, from: JSONEncoder().encode(pairing))
        XCTAssertEqual(decoded.baseURL.host, "bridge.example")
        for address in ["http://example.com", "https://a/b", "https://a/foo/bar", "https://a/../x", "https://a/?key=x", "https://user@host", "file:///x"] {
            XCTAssertThrowsError(try Pairing(address: address, deviceId: "test-01", deviceSecret: secret))
        }
        let prefixed = try Pairing(address: "https://bridge.example.com/frank-bean/", deviceId: "test-01", deviceSecret: secret)
        XCTAssertEqual(prefixed.baseURL.absoluteString, "https://bridge.example.com/frank-bean")
        XCTAssertEqual(try Pairing.health(address: "https://bridge.example.com/frank-bean").url?.absoluteString,
                       "https://bridge.example.com/frank-bean/health")
        XCTAssertThrowsError(try Pairing(address: "https://a", deviceId: "oops\n", deviceSecret: secret))
        XCTAssertThrowsError(try Pairing(address: "https://a", deviceId: "test-01", deviceSecret: secret.uppercased()))
    }

    func testReceiptStatusMappingAndConflicts() async throws {
        try withStore { store in
            try prepare(store)
            let row = try XCTUnwrap(store.machine[id])
            for (code, issue) in [(409, BeanIssue.conflict), (403, .pairing), (413, .tooLarge), (504, .network), (400, .rejected)] {
                XCTAssertThrowsError(try GatewayReceipt.parse(Data(), code: code, for: row, operation: .audio)) {
                    XCTAssertEqual($0 as? BeanIssue, issue)
                }
            }
            for (status, state) in [("expired_manual_review", CommandState.needsReview), ("needs_confirmation", .needsReview),
                                    ("failed", .failed), ("ignored_silence", .completed), ("cancelled", .completed),
                                    ("dispatching", .serverAccepted), ("transcribing", .serverAccepted)] {
                let receipt = try GatewayReceipt.parse(response(status), code: 200, for: row, operation: .status)
                XCTAssertEqual(receipt.status.state, state)
            }
            XCTAssertThrowsError(try GatewayReceipt.parse(response(), code: 200, for: row, operation: .cancel))
            XCTAssertThrowsError(try GatewayReceipt.parse(Data("{}".utf8), code: 200, for: row, operation: .status))
        }
    }

    func testMissingIndexQuarantinesAllOggWithoutOverwritingEarlierCopy() async throws {
        try withStore { store in
            let dir = store.directory
            let file = store.audioURL(id)
            let extra = dir.appending(path: "unregistered.ogg")
            try Data("first".utf8).write(to: file)
            try Data("unknown".utf8).write(to: extra)
            let first = try OutboxStore(directory: dir)
            XCTAssertTrue(first.machine.commands.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: extra.path))
            try Data("second".utf8).write(to: file)
            _ = try OutboxStore(directory: dir)
            let folder = dir.appending(path: "quarantine")
            let copies = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            let contents = try copies.map { try String(contentsOf: $0, encoding: .utf8) }
            XCTAssertEqual(contents.sorted(), ["first", "second", "unknown"])
        }
    }

    func testCorruptIndexPreservesBytesAndQuarantinesBeforeFailingClosed() async throws {
        for name in ["outbox.json", "index.json"] {
            try withStore { store in
                let index = store.directory.appending(path: name)
                let ogg = try audio().data
                try ogg.write(to: store.audioURL(id))
                let corrupt = Data("{".utf8)
                try corrupt.write(to: index)
                XCTAssertThrowsError(try OutboxStore(directory: store.directory))
                XCTAssertEqual(try Data(contentsOf: index), corrupt)
                XCTAssertFalse(FileManager.default.fileExists(atPath: store.audioURL(id).path))
                let file = store.directory.appending(path: "quarantine").appending(path: id.uuidString + ".ogg")
                XCTAssertEqual(try Data(contentsOf: file), ogg)
                XCTAssertThrowsError(try OutboxStore(directory: store.directory))
                XCTAssertEqual(try Data(contentsOf: file), ogg)
            }
        }
    }

    func testMissedStopRecoversOnlyKnownFileAndRunsVerification() async throws {
        try withStore { store in
            let device = UUID()
            let identity = try RecorderIdentity(id: device, serial: "rec123", caseMAC: "", advertisedMAC: nil)
            try store.update {
                try $0.verifyRecorder(identity, confirmedID: device)
                $0.handle(.started(fileId: 123), at: now, id: id)
                try $0.connect(.disconnected)
            }
            let restored = try OutboxStore(directory: store.directory)
            XCTAssertEqual(restored.machine.recording?.id, id)
            let files = [RecordingFile(id: 789, endTime: 790, durationMs: 5000),
                         RecordingFile(id: 123, endTime: 125, durationMs: 2000)]
            let match = try XCTUnwrap(ProtocolFilter.finalizedFile(123, in: files))
            try restored.update {
                try $0.connect(.connecting)
                try $0.verifyRecorder(identity, confirmedID: nil)
                try $0.connect(.ready)
                $0.recoverRecording(id, isRecording: false, finalizedFileID: match.id)
            }
            XCTAssertEqual(restored.machine[id]?.state, .waitingFileFinalized)
            XCTAssertEqual(restored.machine[id]?.recordedAt, now)
            XCTAssertEqual(restored.machine.commands.count, 1)
            XCTAssertThrowsError(try restored.enqueue(id, audio: audio()))
            try restored.update {
                try $0.finalize(id, fileId: match.id, durationMs: Int(match.durationMs))
                try $0.verifying(id)
            }
            try restored.enqueue(id, audio: audio())
            XCTAssertNoThrow(try restored.checkedFile(id))
            try restored.update { try $0.beginUpload(id, gatewayKey: gatewayKey) }
            XCTAssertEqual(restored.machine[id]?.state, .uploading)
            XCTAssertEqual(restored.machine[id]?.fileId, 123)
        }
    }

    func testInterruptedRecordingCanRefetchOnlyItsOwnFile() async throws {
        try withStore { store in
            try store.update {
                $0.handle(.started(fileId: 123), id: id)
                $0.recoverRecording(id, isRecording: false, finalizedFileID: nil)
            }
            let restored = try OutboxStore(directory: store.directory)
            let row = try XCTUnwrap(restored.machine[id])
            XCTAssertEqual(row.issue, .interruptedRecording)
            XCTAssertTrue(row.canRetry)
            XCTAssertNil(row.audioSha256)
            try restored.update { try $0.retry(id) }
            XCTAssertEqual(restored.machine[id]?.state, .waitingFileFinalized)
            XCTAssertThrowsError(try restored.update { try $0.finalize(id, fileId: 456, durationMs: 2000) })
            try restored.update {
                try $0.finalize(id, fileId: 123, durationMs: 2000)
                try $0.verifying(id)
            }
            try restored.enqueue(id, audio: audio())
            XCTAssertEqual(restored.machine[id]?.state, .queued)
            XCTAssertNoThrow(try restored.checkedFile(id))
        }
    }

    func testLocalReviewCancellationNeedsNoBinding() async throws {
        try withStore { store in
            try store.update {
                $0.handle(.started(fileId: 123), id: id)
                $0.recoverRecording(id, isRecording: false, finalizedFileID: nil)
                try $0.requestCancel(id)
            }
            XCTAssertTrue(try XCTUnwrap(store.machine[id]).canCancelLocally)
            try store.cancelLocal(id)
            XCTAssertEqual(store.machine[id]?.issue, .cancelled)
            XCTAssertEqual(store.machine[id]?.state, .completed)
        }
    }

    func testManualRecorderConfirmationPersistsAndAutoReconnectVerifiesIdentity() async throws {
        try withStore { store in
            let nearby = [RecorderCandidate(id: UUID(), name: "A", mac: "AA:BB:CC:DD:00:01", rssi: -30),
                          RecorderCandidate(id: UUID(), name: "B", mac: "AA:BB:CC:DD:00:02", rssi: -70)]
            let selected = nearby[1]
            let identity = try RecorderIdentity(id: selected.id, serial: "Serial-B", caseMAC: "",
                                                advertisedMAC: selected.mac)
            XCTAssertNil(store.machine.connectionTarget())
            XCTAssertThrowsError(try store.update { try $0.verifyRecorder(identity, confirmedID: nil) })
            XCTAssertThrowsError(try store.update { try $0.verifyRecorder(identity, confirmedID: nearby[0].id) })
            XCTAssertNil(store.machine.peripheralID)
            XCTAssertEqual(store.machine.connectionTarget(confirmedID: selected.id), selected.id)
            try store.update { try $0.verifyRecorder(identity, confirmedID: selected.id) }
            let restored = try OutboxStore(directory: store.directory)
            XCTAssertEqual(restored.machine.connectionTarget(), selected.id)
            XCTAssertEqual(restored.machine.recorderIdentity, identity)
            let direct = try RecorderIdentity(id: selected.id, serial: "serial-b", caseMAC: "", advertisedMAC: nil)
            XCTAssertNoThrow(try restored.update { try $0.verifyRecorder(direct, confirmedID: nil) })
            for wrong in [
                try RecorderIdentity(id: nearby[0].id, serial: "serial-b", caseMAC: "", advertisedMAC: selected.mac),
                try RecorderIdentity(id: selected.id, serial: "other", caseMAC: "", advertisedMAC: selected.mac),
                try RecorderIdentity(id: selected.id, serial: "serial-b", caseMAC: "", advertisedMAC: nearby[0].mac)
            ] {
                XCTAssertThrowsError(try restored.update { try $0.verifyRecorder(wrong, confirmedID: nil) }) {
                    XCTAssertEqual($0 as? BeanIssue, .recorderMismatch)
                }
                XCTAssertEqual(restored.machine.recorderIdentity, identity)
            }
        }
    }
}
