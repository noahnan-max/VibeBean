import Foundation
import CryptoKit
import XCTest
@preconcurrency import OpenBeanKit
@testable import FrankBeanCore

// No BLE or network. The library receives real encrypted wire-format frames on an in-memory channel.
private final class TestChannel: TransferChannel {
    var onPacket: ((Packet) -> Void)?
    var isConnected = true
    func sync<T>(_ body: () throws -> T) rethrows -> T { try body() }
    func send(_ id: UInt8, _ payload: [UInt8]) {
        onPacket?(Packet(raw: packet(0x1A, id, payload)))
    }
}

final class AudioTests: XCTestCase {
    private func transfer(headId: UInt32 = 42, omit: Int? = nil, done: Bool = true) async throws -> VerifiedAudio {
        let channel = TestChannel()
        let file = RecordingFile(id: 42, endTime: 44, durationMs: 2_000)
        let crypto = SessionCrypto()
        let peer = P256.KeyAgreement.PrivateKey()
        let pub = try P256.KeyAgreement.PublicKey(x963Representation: crypto.publicKey)
        let shared = try peer.sharedSecretFromKeyAgreement(with: pub)
        try crypto.complete(devicePublicKey: Array(peer.publicKey.x963Representation),
                            deviceShared: shared.withUnsafeBytes { Array($0) })
        let fileKey = [UInt8](repeating: 7, count: 32)
        let nonce = [UInt8](repeating: 0, count: 16)
        let wrapped = try AESCTR.apply(key: XCTUnwrap(crypto.sessionKey), iv: nonce,
                                       data: Array("soundcored3200".utf8) + fileKey)
        let plain = [UInt8](repeating: 0x78, count: file.audioBytes)
        let encrypted = try AESCTR.apply(key: fileKey, iv: nonce, data: plain)
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".part")
        let spool = try FrameSpool(url: url, keepExisting: false)
        defer { spool.remove() }
        let result = try await Downloader.run(channel: channel, crypto: crypto, file: file, spool: spool,
                                              idle: 0.01, tick: 0.001, doneGrace: 0.002, behavior: .backgroundSafe,
                                              request: {
            var head = u32le(headId) + u32le(UInt32(file.wireBytes))
            head += nonce + wrapped + nonce + [0]
            channel.send(7, head)
            for i in 0..<100 where i != omit {
                var payload = u32le(UInt32(i)) + [0]
                payload += encrypted[(i * 160)..<((i + 1) * 160)]
                channel.send(8, payload + [0])
            }
            if done { channel.send(10, [0, 0, 0, 0, 0] + u32le(42)) }
        }, progress: { _ in })
        return try VerifiedAudio.wrap(file: file, result: result, spool: spool)
    }

    func testDecryptAndMuxWithoutPadding() async throws {
        let audio = try await transfer()
        let raw = [UInt8](repeating: 0x78, count: 16_000)
        XCTAssertEqual(audio.data, Data(OggOpus.mux(frames: OggOpus.frames(from: raw))))
        XCTAssertEqual(audio.sha256, HMACSigner.sha256(audio.data))
    }

    func testNoGapsWrongFileOrMissingEnd() async throws {
        for (head, missing, done) in [(43, nil, true), (42, 0, true), (42, 58, true),
                                       (42, 99, true), (42, nil, false)] as [(UInt32, Int?, Bool)] {
            do {
                _ = try await transfer(headId: head, omit: missing, done: done)
                XCTFail("Accepted an incomplete transfer")
            } catch let error as BeanIssue { XCTAssertEqual(error, .incomplete) }
        }
    }

    func testRejectMismatchedFrameCountsDecryptionAndInvalidContainer() {
        let file = RecordingFile(id: 1, endTime: nil, durationMs: 2_000)
        func check(_ size: Int, _ gaps: Int, _ decrypted: Bool) throws {
            try VerifiedAudio.check(file: file, headId: 1, wireBytes: size, firstSeq: 0, frames: 100,
                                    missingSeqs: gaps, gotDone: true, decrypted: decrypted)
        }
        XCTAssertThrowsError(try check(16601, 0, true))
        XCTAssertThrowsError(try check(16600, 1, true))
        XCTAssertThrowsError(try check(16600, 0, false))
        XCTAssertThrowsError(try VerifiedAudio.checkContainer(Data("OggS".utf8)))
        XCTAssertThrowsError(try VerifiedAudio.checkContainer(Data(repeating: 0, count: VerifiedAudio.byteLimit + 1)))
    }
}
