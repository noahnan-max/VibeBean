import XCTest
import OpenBeanKit
@testable import FrankBeanCore

func packet(_ type: UInt8, _ id: UInt8, _ payload: [UInt8], status: UInt8 = 1) -> [UInt8] {
    var bytes: [UInt8] = [9, 255, 0, 0, status, type, id]
    bytes += u16le(10 + payload.count)
    bytes += payload
    return bytes + [Frame.checksum(bytes[...])]
}

final class ProtocolTests: XCTestCase {
    func testRestoredRecordingWaitsForRealStopAndIgnoresStaleLookup() throws {
        var machine = CommandStateMachine()
        machine.handle(.started(fileId: 100))
        let first = try XCTUnwrap(machine.recording)
        try machine.connect(.disconnected)
        machine.restore()
        for state in [true, nil] as [Bool?] {
            machine.recoverRecording(first.id, isRecording: state, finalizedFileID: first.fileId)
            XCTAssertEqual(machine.recording, first)
        }
        let stop = try XCTUnwrap(ProtocolFilter.parse(packet(0x18, 0x82, [0])))
        XCTAssertEqual(machine.handle(stop), first.id)
        machine.handle(.started(fileId: 200))
        machine.recoverRecording(first.id, isRecording: false, finalizedFileID: nil)
        XCTAssertEqual(machine.recording?.fileId, 200)
        XCTAssertEqual(machine[first.id]?.state, .waitingFileFinalized)
    }

    func testRecoveryNeverSubstitutesNewerOrUnfinalizedRecording() throws {
        let files = [RecordingFile(id: 400, endTime: 405, durationMs: 5000),
                     RecordingFile(id: 300, endTime: 0, durationMs: 1000),
                     RecordingFile(id: 200, endTime: 201, durationMs: 0),
                     RecordingFile(id: 100, endTime: nil, durationMs: 2000)]
        XCTAssertNil(ProtocolFilter.finalizedFile(500, in: files))
        XCTAssertNil(ProtocolFilter.finalizedFile(300, in: files))
        XCTAssertNil(ProtocolFilter.finalizedFile(200, in: files))
        XCTAssertEqual(ProtocolFilter.finalizedFile(100, in: files)?.id, 100)
        var machine = CommandStateMachine()
        machine.handle(.started(fileId: 300))
        let active = try XCTUnwrap(machine.recording)
        machine.recoverRecording(active.id, isRecording: false, finalizedFileID: 400)
        XCTAssertEqual(machine[active.id]?.issue, .interruptedRecording)
        XCTAssertEqual(machine.commands.count, 1)
    }

    func testRecorderRequiresVerifiableIdentityAndLabelsMissingAdvertisement() throws {
        let id = UUID()
        let found = RecorderCandidate(id: id, name: "", mac: nil, rssi: -63)
        XCTAssertEqual(found.name, "录音豆")
        XCTAssertTrue(found.addressLabel.hasSuffix(String(id.uuidString.suffix(4))))
        XCTAssertEqual(found.rssi, -63)
        XCTAssertThrowsError(try RecorderIdentity(id: id, serial: "", caseMAC: "", advertisedMAC: "00:01"))
        let known = try RecorderIdentity(id: id, serial: "", caseMAC: "AA:BB:CC:DD:01:02", advertisedMAC: nil)
        let other = try RecorderIdentity(id: id, serial: "", caseMAC: "AA:BB:CC:DD:01:03", advertisedMAC: nil)
        XCTAssertTrue(known.matches(known))
        XCTAssertFalse(known.matches(other))
    }

    func testLegacyPeripheralIdAloneStillNeedsOneConfirmation() throws {
        let id = UUID()
        let json = Data("""
        {"connection":"disconnected","mode":"command","commands":[],"peripheralID":"\(id)"}
        """.utf8)
        var machine = try JSONDecoder().decode(CommandStateMachine.self, from: json)
        XCTAssertNil(machine.connectionTarget())
        XCTAssertNil(machine.connectionTarget(confirmedID: UUID()))
        XCTAssertEqual(machine.connectionTarget(confirmedID: id), id)
        let identity = try RecorderIdentity(id: id, serial: "original", caseMAC: "", advertisedMAC: nil)
        try machine.verifyRecorder(identity, confirmedID: id)
        XCTAssertEqual(machine.connectionTarget(), id)
    }

    func testCompletionBelongsToThisDownload() {
        let payload = [UInt8](repeating: 0, count: 5) + u32le(456)
        let done = Packet(raw: packet(0x1a, 0x0a, payload))
        XCTAssertTrue(ProtocolFilter.isFileDone(done, for: 456))
        XCTAssertFalse(ProtocolFilter.isFileDone(done, for: 457))
        XCTAssertFalse(ProtocolFilter.isFileDone(Packet(raw: packet(0x1b, 0x0a, payload)), for: 456))
        XCTAssertFalse(ProtocolFilter.isFileDone(Packet(raw: packet(0x1a, 0x0a, [0])), for: 456))
        XCTAssertFalse(ProtocolFilter.isFileDone(Packet(raw: packet(0x1a, 0x0a, payload, status: 2)), for: 456))
    }

    func testRawEventsAndShortFrames() {
        XCTAssertEqual(ProtocolFilter.parse(packet(0x1A, 6, [4, 3, 2, 1])), .started(fileId: 0x01020304))
        XCTAssertEqual(ProtocolFilter.parse(packet(0x18, 0x82, [0, 0x9b])), .stopped)
        XCTAssertEqual(ProtocolFilter.parse(packet(0x18, 0x82, [2])), .paused)
        XCTAssertEqual(ProtocolFilter.parse(packet(1, 4, [1, 0])), .charging(recorder: true, chargingCase: false))
        XCTAssertEqual(ProtocolFilter.parse(packet(1, 3, [9, 4])), .battery(recorder: 100, chargingCase: 50))
        for raw in [packet(0x1a, 6, [0, 0, 0, 0]), packet(0x1a, 6, [1, 2, 3]),
                    packet(0x18, 0x82, []), packet(0x18, 0x82, [1]), packet(0x18, 0x82, [0], status: 2),
                    packet(1, 4, [1]), packet(0x1b, 6, u32le(123)), Cmd.stopRecord(), []] {
            XCTAssertNil(ProtocolFilter.parse(raw))
        }
        let valid = packet(0x18, 0x82, [0])
        for n in 0..<valid.count { XCTAssertNil(ProtocolFilter.parse(Array(valid.prefix(n)))) }
        for i in valid.indices {
            var corrupt = valid
            corrupt[i] ^= 1
            XCTAssertNil(ProtocolFilter.parse(corrupt))
        }
    }

    func testAssemblerAndFilterDoNotConflatePauseAndStop() {
        var assembler = FrameAssembler()
        let inputs = packet(0x1a, 6, u32le(97)) + packet(0x18, 0x82, [2]) + packet(0x18, 0x82, [0])
        XCTAssertTrue(assembler.feed(Array(inputs.prefix(7))).isEmpty)
        let events = assembler.feed(Array(inputs.dropFirst(7))).compactMap { ProtocolFilter.parse($0.raw) }
        XCTAssertEqual(events, [.started(fileId: 97), .paused, .stopped])
        var state = CommandStateMachine()
        XCTAssertNil(state.handle(.stopped))
        XCTAssertNil(state.handle(events[0]))
        XCTAssertNil(state.handle(events[1]))
        XCTAssertNil(state.handle(.charging(recorder: true, chargingCase: true)))
        XCTAssertTrue(state.recording?.paused == true)
        XCTAssertNotNil(state.handle(events[2]))
        XCTAssertNil(state.handle(.stopped))
        XCTAssertEqual(state.commands.map(\.state), [.waitingFileFinalized])
    }

    func testModeIsCapturedAndDurationBoundaries() throws {
        for (ms, expected) in [(1_499, nil), (1_500, BeanMode.command), (180_000, .command), (180_001, .note)] {
            var state = CommandStateMachine()
            state.handle(.started(fileId: 3))
            state.mode = .note
            let id = try XCTUnwrap(state.handle(.stopped))
            XCTAssertEqual(try state.finalize(id, fileId: 3, durationMs: ms), expected != nil)
            XCTAssertEqual(state[id]?.mode, expected)
        }
        var state = CommandStateMachine()
        state.mode = .note
        state.handle(.started(fileId: 4))
        state.mode = .command
        let id = try XCTUnwrap(state.handle(.stopped))
        try state.finalize(id, fileId: 4, durationMs: 2_000)
        XCTAssertEqual(state[id]?.mode, .note)
    }

    func testDuplicateEventsStaleStartAndMismatchedList() throws {
        var state = CommandStateMachine()
        XCTAssertThrowsError(try state.connect(.ready))
        try state.connect(.connecting)
        state.handle(.started(fileId: 3))
        let first = try XCTUnwrap(state.recording)
        state.handle(.started(fileId: 3))
        state.handle(.started(fileId: 4), id: first.id)
        XCTAssertEqual(state.recording, first)
        try state.connect(.ready)
        state.handle(.started(fileId: 5))
        XCTAssertEqual(state[first.id]?.issue, .interruptedRecording)
        let id = try XCTUnwrap(state.handle(.stopped))
        XCTAssertThrowsError(try state.finalize(id, fileId: 3, durationMs: 10_000))
        XCTAssertThrowsError(try state.finalize(id, fileId: 5, durationMs: 0))
        XCTAssertThrowsError(try state.beginUpload(id, gatewayKey: "https://bridge.example|phone"))
        try state.downloadFailed(id)
        XCTAssertEqual(state[id]?.state, .needsReview)
        try state.retry(id)
        XCTAssertEqual(state[id]?.state, .waitingFileFinalized)
        state.handle(.started(fileId: 6))
        try state.connect(.disconnected)
        XCTAssertEqual(state.recording?.fileId, 6)
        let pending = try XCTUnwrap(state.recording)
        state.recoverRecording(pending.id, isRecording: false, finalizedFileID: nil)
        XCTAssertNil(state.handle(.stopped))
        XCTAssertNil(state.recording)
    }
}
