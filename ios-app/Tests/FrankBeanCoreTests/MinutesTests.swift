import CoreBluetooth
import CryptoKit
import Foundation
@preconcurrency import OpenBeanKit
import XCTest
@testable import FrankBeanCore

@MainActor
final class MinutesTests: XCTestCase {
    private func stores() throws -> (MinutesStore, OutboxStore) {
        let base = cacheTestDirectory()
        let minutes = try MinutesStore(directory: base.appending(path: "BeanMinutes"))
        let outbox = try OutboxStore(directory: base.appending(path: "FrankBean"))
        let id = UUID()
        let identity = try RecorderIdentity(id: id, serial: " Test ", caseMAC: "", advertisedMAC: nil)
        try outbox.update { try $0.verifyRecorder(identity, confirmedID: id) }
        XCTAssertEqual(identity.recorderRef, HMACSigner.sha256(Data("test".utf8)))
        let fallback = try RecorderIdentity(id: id, serial: "", caseMAC: "AB:CD", advertisedMAC: nil)
        XCTAssertEqual(fallback.recorderRef, HMACSigner.sha256(Data("ab:cd".utf8)))
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(fallback), as: UTF8.self).contains("recorderRef"))
        return (minutes, outbox)
    }

    func test100SwitchesLockStartAndNeverPromoteHistoricalNotes() async throws {
        let (minutes, outbox) = try stores()
        let now = V2Fixtures.now
        let index = outbox.directory.appending(path: "outbox.json")
        XCTAssertThrowsError(try minutes.setDestination(.feishuMinutes))
        try minutes.route(.started(fileId: 100), at: now, outbox: outbox)
        for n in 0..<100 {
            try minutes.setDestination(n.isMultiple(of: 2) ? .feishuMinutes : .frankAI, acceptingConsent: n == 0)
        }
        try minutes.setDestination(.feishuMinutes)
        try minutes.route(.started(fileId: 100), at: now, outbox: outbox)
        try minutes.route(.paused, at: now, outbox: outbox)
        XCTAssertEqual(outbox.machine.recording?.paused, true)
        let frank = try XCTUnwrap(minutes.route(.stopped, at: now, outbox: outbox))
        try outbox.update { try $0.finalize(frank, fileId: 100, durationMs: 180_020) }
        XCTAssertEqual(outbox.machine[frank]?.mode, .note)
        XCTAssertTrue(minutes.machine.recordings.isEmpty)
        let original = try Data(contentsOf: index)
        XCTAssertEqual(try JSONDecoder().decode(CommandStateMachine.self, from: original), outbox.machine)
        let restored = try MinutesStore(directory: minutes.directory)
        XCTAssertTrue(restored.routing.minutesConsentAccepted)
        let id = try XCTUnwrap(restored.route(.started(fileId: 101), at: now, outbox: outbox))
        try restored.setDestination(.frankAI)
        try restored.route(.started(fileId: 101), at: now, outbox: outbox)
        try restored.route(.paused, at: now, outbox: outbox)
        XCTAssertEqual(restored.machine.recording?.paused, true)
        try restored.route(.stopped, at: now, outbox: outbox)
        try restored.update { try $0.finalize(id, fileId: 101, durationMs: 2 * 86_400_000) }
        XCTAssertEqual(restored.machine[id]?.state, .downloading)
        XCTAssertEqual(try Data(contentsOf: index), original)
        XCTAssertEqual(restored.machine.recordings.count, 1)
        XCTAssertNil(try restored.route(.started(fileId: 101), at: now, outbox: outbox))
        XCTAssertEqual(outbox.machine.commands.count, 1)
    }

    func testDelayedStartKeepsNoteAndRestoresCurrentPreferenceInSameWrite() async throws {
        let (minutes, outbox) = try stores()
        try outbox.update { $0.mode = .note }
        let destination = minutes.routing.destination
        let mode = outbox.machine.mode
        try outbox.update { $0.mode = .command }
        try minutes.setDestination(.feishuMinutes, acceptingConsent: true)
        try minutes.route(.started(fileId: 42), at: V2Fixtures.now, outbox: outbox,
                          destination: destination, frankMode: mode)
        let saved = try OutboxStore(directory: outbox.directory)
        XCTAssertEqual(saved.machine.mode, .command)
        XCTAssertEqual(saved.machine.recording?.mode, .note)
        XCTAssertTrue(minutes.machine.recordings.isEmpty)
        try minutes.route(.started(fileId: 42), at: .now, outbox: saved, destination: .frankAI, frankMode: .command)
        let id = try XCTUnwrap(minutes.route(.stopped, at: .now, outbox: saved, frankMode: .command))
        try saved.update { try $0.finalize(id, fileId: 42, durationMs: 2_000) }
        XCTAssertEqual(saved.machine[id]?.mode, .note)
        try minutes.setDestination(.frankAI)
        try minutes.route(.started(fileId: 43), at: .now, outbox: saved)
        XCTAssertEqual(saved.machine.recording?.mode, .command)
    }

    func testLegacyOutboxBytesAndCapabilityCompatibility() async throws {
        let folder = cacheTestDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let old = Data("""
        {"connection":"disconnected","mode":"command","commands":[{"recordedAt":14,"fileId":11,
        "id":"\(V2Fixtures.id)","mode":"note","state":"completed","attempts":1,"serverStatus":"completed",
        "paused":false,"cancelPending":false,"transcriptPreview":"本地记录"}]}
        """.utf8)
        let url = folder.appending(path: "outbox.json")
        try old.write(to: url)
        let store = try OutboxStore(directory: folder)
        XCTAssertEqual(store.machine.commands.first?.transcriptPreview, "本地记录")
        XCTAssertEqual(try Data(contentsOf: url), old)
        for flag in ["", ",\"feishuMinutes\":true", ",\"feishuMinutes\":false"] {
            let data = Data("""
            {"ok":true,"service":"frank-bean-bridge","apiVersion":"v2","adapter":"local","deviceId":"phone",
            "scopes":[],"features":{"unifiedRead":true,"taskActions":false,"quickDispatch":true,"desktopFeed":false\(flag)},
            "serverTime":"now"}
            """.utf8)
            XCTAssertEqual(try JSONDecoder().decode(CapabilitiesResponse.self, from: data).features.feishuMinutes,
                           flag.hasSuffix("true"))
        }
        XCTAssertFalse(CapabilitiesResponse.Features(unifiedRead: true, taskActions: true, quickDispatch: true,
                                                      desktopFeed: false).feishuMinutes)
    }

    func testHardwareRecordingOrPendingStartPreventsReleaseBeforeReplay() async throws {
        let (store, _) = try stores()
        func release(hardware: Bool, pending: [BeanEvent]) throws {
            let busy = BLEHandoverState.recordingOutsideMinutes(frankRecording: false,
                                                                hardwareRecording: hardware, pendingEvents: pending)
            try store.setHandover(.releasedToOfficialApp, frankRecording: busy).get()
        }
        XCTAssertNil(store.machine.recording)
        XCTAssertThrowsError(try release(hardware: true, pending: [])) {
            XCTAssertEqual($0 as? BLEHandoverError, .recordingInProgress)
        }
        XCTAssertThrowsError(try release(hardware: false, pending: [.paused, .started(fileId: 42), .stopped])) {
            XCTAssertEqual($0 as? BLEHandoverError, .recordingInProgress)
        }
        XCTAssertTrue(try MinutesStore(directory: store.directory).routing.allowsConnection)
        try release(hardware: false, pending: [.stopped])
        XCTAssertFalse(store.routing.allowsConnection)
    }

    func testRestoredPeripheralsDetachAndCancelSeriallyBeforeReclaim() async {
        let cleanup = RestoredPeripheralCleanup()
        let states: [CBPeripheralState] = [.connected, .disconnected, .connecting, .disconnecting, .connected]
        var cleared = [Int]()
        var cancelled = [Int]()
        var bound: Int?
        func detach(_ ids: [Int]) {
            cleanup.detach(ids, state: { states[$0] }, clearDelegate: { cleared.append($0) }, cancel: { id in
                XCTAssertNil(bound)
                bound = id
                await Task.yield()
                XCTAssertEqual(bound, id)
                cancelled.append(id)
                bound = nil
            })
        }
        detach([0, 1, 2, 3])
        detach([4])
        XCTAssertEqual(cleared, [0, 1, 2, 3, 4])
        XCTAssertTrue(cleanup.isPending)
        await cleanup.wait()
        XCTAssertNil(bound)
        XCTAssertFalse(cleanup.isPending)
        XCTAssertEqual(cancelled, [0, 2, 4])
        XCTAssertEqual(cleared, [0, 1, 2, 3, 4, 0, 2, 4])
    }

    func testHandoverSkipsCancelledAndIsolatedDownloads() async throws {
        let (store, _) = try stores()
        let ids = [UUID(), UUID(), UUID()]
        try store.update { machine in
            for (index, id) in ids.enumerated() {
                let file = UInt32(index + 1)
                machine.handleStarted(fileId: file, recorderRef: String(repeating: "a", count: 16), id: id)
                machine.handle(.stopped)
                try machine.finalize(id, fileId: file, durationMs: 2_000)
            }
            // Reproduce mixed in-flight rows without relaxing the normal transition guards.
            let data = try JSONEncoder().encode(machine)
            var archive = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [[String: Any]]])
            archive["recordings"]?[0]["issue"] = MinutesIssue.pairingChanged.rawValue
            archive["recordings"]?[1]["cancelPending"] = true
            machine = try JSONDecoder().decode(MinutesStateMachine.self, from: JSONSerialization.data(withJSONObject: archive))
        }
        let before = store.machine
        XCTAssertEqual(before[ids[2]]?.issue, .pairingChanged)
        XCTAssertEqual(before[ids[1]]?.cancelPending, true)
        try store.setHandover(.releasedToOfficialApp, frankRecording: false).get()
        XCTAssertFalse(store.routing.allowsConnection)
        XCTAssertEqual(store.machine[ids[0]]?.state, .waitingFileFinalized)
        XCTAssertEqual(store.machine[ids[1]], before[ids[1]])
        XCTAssertEqual(store.machine[ids[2]], before[ids[2]])
        let reopened = try MinutesStore(directory: store.directory)
        XCTAssertFalse(reopened.routing.allowsConnection)
        XCTAssertEqual(reopened.machine, store.machine)
    }

    func testReleaseGuardsAndAtomicRecovery() async throws {
        let (store, outbox) = try stores()
        XCTAssertThrowsError(try store.setHandover(.releasedToOfficialApp, frankRecording: true).get())
        try store.setDestination(.feishuMinutes, acceptingConsent: true)
        let id = try XCTUnwrap(store.route(.started(fileId: 8), at: .now, outbox: outbox))
        XCTAssertThrowsError(try store.setHandover(.releasedToOfficialApp, frankRecording: false).get()) {
            XCTAssertEqual($0 as? BLEHandoverError, .recordingInProgress)
        }
        try store.route(.stopped, at: .now, outbox: outbox)
        try store.update { try $0.finalize(id, fileId: 8, durationMs: 8_000) }
        let part = try store.prepareDownload(id, expectedFrames: 400)
        let marks = part.appendingPathExtension("marks")
        let chunk = store.chunkTempURL(id, index: 0)
        for file in [part, marks, chunk] { try Data([1, 2]).write(to: file) }
        try store.setHandover(.releasedToOfficialApp, frankRecording: false).get()
        let released = try MinutesStore(directory: store.directory)
        XCTAssertFalse(released.routing.allowsConnection)
        XCTAssertNil(try released.route(.started(fileId: 9), at: .now, outbox: outbox))
        XCTAssertEqual(released.machine[id]?.state, .waitingFileFinalized)
        XCTAssertFalse(FileManager.default.fileExists(atPath: chunk.path))
        _ = try OutboxStore(directory: outbox.directory)
        for file in [part, marks] { XCTAssertEqual(try Data(contentsOf: file), Data([1, 2])) }
        try released.setHandover(.vibeBeanActive, frankRecording: false).get()
        let active = try MinutesStore(directory: store.directory)
        XCTAssertTrue(active.routing.allowsConnection)
        try active.cancel(id)
        XCTAssertEqual(active.machine[id]?.state, .cancelled)
        for file in [part, marks] { XCTAssertFalse(FileManager.default.fileExists(atPath: file.path)) }
        try FileManager.default.moveItem(at: store.directory, to: store.directory.appendingPathExtension("moved"))
        XCTAssertThrowsError(try active.setHandover(.releasedToOfficialApp, frankRecording: false).get()) {
            XCTAssertEqual($0 as? BLEHandoverError, .persistenceFailed)
        }
        XCTAssertTrue(active.routing.allowsConnection)
    }

    func testInterruptedCaptureAndShortTap() async throws {
        let (store, outbox) = try stores()
        try store.setDestination(.feishuMinutes, acceptingConsent: true)
        let id = try XCTUnwrap(store.route(.started(fileId: 1), at: .now, outbox: outbox))
        let next = try XCTUnwrap(store.route(.started(fileId: 2), at: .now, outbox: outbox))
        XCTAssertEqual(store.machine[id]?.issue, .interruptedRecording)
        try store.update { $0.recoverRecording(next, isRecording: false, finalizedFileID: 2) }
        XCTAssertFalse(try store.update { try $0.finalize(next, fileId: 2, durationMs: 1_480) })
        XCTAssertNil(store.machine[next])
        try store.update { try $0.retry(id) }
        try store.update {
            try $0.finalize(id, fileId: 1, durationMs: 8_000)
            try $0.verifying(id)
        }
        XCTAssertEqual(try MinutesStore(directory: store.directory).machine[id]?.state, .waitingFileFinalized)
    }
}

private final class MinutesChannel: TransferChannel {
    var onPacket: ((Packet) -> Void)?
    var isConnected = true
    func sync<T>(_ body: () throws -> T) rethrows -> T { try body() }
    func send(_ code: UInt8, _ payload: [UInt8]) { onPacket?(Packet(raw: packet(0x1A, code, payload))) }
}

final class MinutesAudioTests: XCTestCase {
    func testResumedEncryptedTransferAndMarks() async throws {
        let folder = cacheTestDirectory()
        let file = RecordingFile(id: 42, endTime: nil, durationMs: 2_000)
        let crypto = SessionCrypto()
        let peer = P256.KeyAgreement.PrivateKey()
        let pub = try P256.KeyAgreement.PublicKey(x963Representation: crypto.publicKey)
        let shared = try peer.sharedSecretFromKeyAgreement(with: pub)
        try crypto.complete(devicePublicKey: Array(peer.publicKey.x963Representation),
                            deviceShared: shared.withUnsafeBytes { Array($0) })
        let key = [UInt8](repeating: 7, count: 32), iv = [UInt8](repeating: 0, count: 16)
        let wrapped = try AESCTR.apply(key: XCTUnwrap(crypto.sessionKey), iv: iv,
                                       data: Array("soundcored3200".utf8) + key)
        let bytes = [UInt8](repeating: 0x78, count: file.audioBytes)
        let encrypted = try AESCTR.apply(key: key, iv: iv, data: bytes)
        let part = folder.appending(path: "a.part")
        let output = folder.appending(path: "a.ogg")
        for pass in 0...1 {
            let channel = MinutesChannel()
            let spool = try FrameSpool(url: part, keepExisting: true)
            let result = try await Downloader.runResuming(channel: channel, crypto: crypto, file: file, spool: spool,
                idle: 0.01, tick: 0.001, behavior: .backgroundSafe, request: { offset in
                    XCTAssertEqual(offset, pass == 0 ? 0 : 40 * 166)
                    var head = u32le(file.id) + u32le(UInt32(file.wireBytes))
                    head += iv + wrapped + iv + [0]
                    channel.send(7, head)
                    for i in (pass == 0 ? 0..<40 : 40..<100) {
                        var payload = u32le(UInt32(i)) + [i == 3 || i == 70 ? SliceFlags.mark : 0]
                        payload += encrypted[(i * 160)..<((i + 1) * 160)]
                        channel.send(8, payload + [0])
                    }
                    if pass == 1 { channel.send(10, [0, 0, 0, 0, 0] + u32le(file.id)) }
                    else { channel.isConnected = false }
                }, progress: { _ in })
            spool.close()
            if pass == 0 {
                XCTAssertTrue(TransferRecovery.keepsPartial(stop: result.stop, verdict: result.check.verdict))
                XCTAssertThrowsError(try VerifiedMinutesAudio.wrapToDisk(file: file, result: result, spool: spool,
                                                                         destinationURL: output))
                continue
            }
            XCTAssertEqual(result.newFrames, 60)
            XCTAssertEqual(spool.count, 100)
            XCTAssertThrowsError(try VerifiedMinutesAudio.wrapToDisk(file: file, result: result, spool: spool,
                                                                      destinationURL: output, availableBytes: 200 * 1024 * 1024)) {
                XCTAssertEqual($0 as? MinutesIssue, .insufficientLocalStorage)
            }
            let audio = try VerifiedMinutesAudio.wrapToDisk(file: file, result: result, spool: spool,
                                                           destinationURL: output, chunkSize: 3_333)
            let expected = Data(OggOpus.mux(frames: OggOpus.frames(from: bytes)))
            XCTAssertEqual(audio.sha256, HMACSigner.sha256(expected))
            XCTAssertEqual(audio.totalBytes, expected.count)
            XCTAssertEqual(audio.marksMs, [60, 1_400])
            var joined = Data()
            let partURL = folder.appending(path: "chunk.bin")
            for i in 0..<audio.chunkCount {
                let chunk = try VerifiedMinutesAudio.extractChunk(from: output, index: i, chunkSize: audio.chunkSize,
                                                                 totalBytes: audio.totalBytes, to: partURL)
                let data = try Data(contentsOf: partURL)
                XCTAssertEqual(chunk.byteCount, data.count)
                XCTAssertEqual(chunk.sha256, HMACSigner.sha256(data))
                joined.append(data)
            }
            XCTAssertEqual(joined, expected)
            XCTAssertEqual(HMACSigner.sha256(joined), audio.sha256)
        }
    }

    func testMarksCappedAndTruncatedInputRejected() async throws {
        let folder = cacheTestDirectory()
        let file = RecordingFile(id: 31, endTime: nil, durationMs: 42_000)
        let spool = try FrameSpool(url: folder.appending(path: "marks.part"), keepExisting: true)
        let output = folder.appending(path: "marks.ogg")
        let frame = [UInt8](repeating: 0x78, count: 160)
        for seq in UInt32(0)..<2_100 { spool.put(seq: seq, frame: frame, flags: SliceFlags.mark) }
        spool.put(seq: 0, frame: frame, flags: SliceFlags.mark)
        let channel = MinutesChannel()
        let result = try await Downloader.run(channel: channel, crypto: SessionCrypto(), file: file, spool: spool,
            tick: 0.001, request: { channel.send(10, [0, 0, 0, 0, 0] + u32le(file.id)) }, progress: { _ in })
        let audio = try VerifiedMinutesAudio.wrapToDisk(file: file, result: result, spool: spool, destinationURL: output)
        XCTAssertEqual(audio.marksMs, (0..<2_000).map { $0 * 20 })
        XCTAssertThrowsError(try VerifiedMinutesAudio.extractChunk(from: output, index: 0, chunkSize: audio.chunkSize,
            totalBytes: audio.totalBytes + 1, to: folder.appending(path: "part.bin")))
    }

    func testLargeSpoolNoTimeOrByteCapAndNoGapFilling() async throws {
        let folder = cacheTestDirectory()
        let frames = 66_000
        let file = RecordingFile(id: 19, endTime: nil, durationMs: UInt32(frames * 20))
        let spool = try FrameSpool(url: folder.appending(path: "large.part"), keepExisting: false)
        let output = folder.appending(path: "large.ogg")
        let frame = [UInt8](repeating: 0x78, count: 160)
        for i in 0..<frames where i != frames - 2 { spool.put(seq: UInt32(i), frame: frame) }
        for complete in [false, true] {
            if complete { spool.put(seq: UInt32(frames - 2), frame: frame) }
            let channel = MinutesChannel()
            let result = try await Downloader.run(channel: channel, crypto: SessionCrypto(), file: file, spool: spool,
                tick: 0.001, request: { channel.send(10, [0, 0, 0, 0, 0] + u32le(file.id)) }, progress: { _ in })
            if complete {
                let audio = try VerifiedMinutesAudio.wrapToDisk(file: file, result: result, spool: spool, destinationURL: output)
                XCTAssertGreaterThan(audio.totalBytes, 10 * 1024 * 1024)
                XCTAssertGreaterThan(audio.durationMs, 180_000)
                XCTAssertEqual(audio.chunkCount, 6)
            } else {
                XCTAssertThrowsError(try VerifiedMinutesAudio.wrapToDisk(file: file, result: result, spool: spool,
                                                                         destinationURL: output))
            }
        }
    }
}
