import Foundation
import OpenBeanKit
import XCTest
@testable import FrankBeanCore

@MainActor
final class LocalCacheTests: XCTestCase {
    private typealias F = V2Fixtures
    private let day: TimeInterval = 24 * 60 * 60

    private func read(_ store: LocalCacheStore, now: Date = F.now) async throws -> LocalCacheSnapshot {
        let snapshot = try await store.snapshot(now: now)
        return try XCTUnwrap(snapshot)
    }

    func testAtomicReplacementConsistentRestartAndRejectedWritePreservesOldFile() async throws {
        let root = cacheTestDirectory()
        let store = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        var first = try await read(store)
        first.items = [F.item()]
        first.cursor = "11"
        first.home = F.home(items: first.items)
        first = try await store.commit(first, now: F.now)
        let previous = try FileHandle(forReadingFrom: store.fileURL)
        defer { try? previous.close() }
        var second = first
        second.items = [F.item(title: "新进展")]
        second.cursor = "12"
        second = try await store.commit(second, now: F.now.addingTimeInterval(1))
        let oldData = try XCTUnwrap(previous.readToEnd())
        XCTAssertEqual(try JSONDecoder().decode(LocalCacheSnapshot.self, from: oldData), first)
        let reopened = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        let restored = try await read(reopened)
        XCTAssertEqual(restored, second)
        XCTAssertEqual(restored.cachedAt, F.now.addingTimeInterval(1))
        let bytes = try Data(contentsOf: store.fileURL)
        var unsafe = restored
        unsafe.items = [F.item(title: "ou_private")]
        do {
            try await store.commit(unsafe, now: F.now)
            XCTFail("Private rows should never be stored")
        } catch { XCTAssertEqual(error as? MobileAPIError, .privateContent) }
        do {
            try await store.commit(first, now: F.now)
            XCTFail("Stale cursor overwrote a newer page")
        } catch { XCTAssertEqual(error as? BeanIssue, .invalidTransition) }
        XCTAssertEqual(try Data(contentsOf: store.fileURL), bytes)
    }

    func testThirtyDayBoundaryNestedHomeExpirationAndSummaryOnly() async throws {
        let root = cacheTestDirectory()
        let store = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        let boundary = F.now.addingTimeInterval(-30 * day)
        let old = boundary.addingTimeInterval(-1)
        var snapshot = try await read(store)
        snapshot.items = [
            F.item("old", bucket: .completed, at: old),
            F.item("boundary", bucket: .completed, at: boundary),
            F.item("new", bucket: .completed),
        ]
        snapshot.commands = [F.command("expired", at: old), F.command("live", at: boundary, full: "私密全文")]
        var home = F.home(items: snapshot.items, commands: snapshot.commands)
        home.decisionItems = snapshot.items
        home.approvalSummary.items = snapshot.items.map {
            ApprovalSummaryItem(title: $0.title, itemRef: $0.itemRef, updatedAt: $0.updatedAt)
        }
        snapshot.home = home
        let saved = try await store.commit(snapshot, now: F.now)
        XCTAssertEqual(saved.items.map(\.itemRef), ["boundary", "new"])
        XCTAssertEqual(saved.commands.map(\.commandId), ["live"])
        XCTAssertEqual(saved.home?.activeItems, saved.items)
        XCTAssertEqual(saved.home?.decisionItems, saved.items)
        XCTAssertEqual(saved.home?.approvalSummary.items.map(\.itemRef), ["boundary", "new"])
        XCTAssertEqual(saved.home?.recentCommands, saved.commands)
        XCTAssertNil(saved.commands.first?.transcriptFull)
        let text = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(text.contains("私密全文"))
        XCTAssertFalse(text.contains("expired"))
        XCTAssertFalse(text.contains(F.secret))
        let later = F.now.addingTimeInterval(1)
        let next = try await read(store, now: later)
        XCTAssertEqual(next.items.map(\.itemRef), ["new"])
        XCTAssertTrue(next.commands.isEmpty)
        XCTAssertEqual(next.cachedAt, F.now)
        let disk = try JSONDecoder().decode(LocalCacheSnapshot.self, from: Data(contentsOf: store.fileURL))
        XCTAssertEqual(next, disk)
        let future = F.now.addingTimeInterval(31 * day)
        let reopened = try LocalCacheStore(directory: root, gatewayKey: F.key, now: future)
        let expired = try await read(reopened, now: future)
        XCTAssertNil(expired.home)
        XCTAssertNil(expired.cachedAt)
        XCTAssertTrue(expired.items.isEmpty)
        XCTAssertFalse(expired.isKnownEmpty)
    }

    func testUnsettledDecisionOlderThan30DaysSurvivesLiveCacheUntilWholeCacheExpires() async throws {
        let root = cacheTestDirectory()
        let store = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        let old = F.now.addingTimeInterval(-31 * day)
        var snapshot = try await read(store)
        let decision = F.item("cm:old-decision", bucket: .decision, title: "长期未拍板事项", at: old)
        let settled = F.item("cm:old-done", bucket: .completed, title: "历史已办结", at: old)
        snapshot.items = [decision, settled]
        snapshot.cursor = "10"
        snapshot.sourceStatus = F.fresh
        var home = F.home(items: [], commands: [])
        home.counts = HomeCounts(decision: 1, active: 0, waiting: 0, parked: 0, completed: 0, needsCheckCommands: 0)
        home.decisionItems = [decision]
        snapshot.home = home
        let saved = try await store.commit(snapshot, now: F.now)
        XCTAssertEqual(saved.items.map(\.itemRef), ["cm:old-decision"])
        XCTAssertEqual(saved.home?.decisionItems.map(\.itemRef), ["cm:old-decision"])
        XCTAssertFalse(saved.isKnownEmpty)
        // Even if items were empty, a non-zero server decision count prevents isKnownEmpty from being true.
        var emptyItems = saved
        emptyItems.items = []
        XCTAssertFalse(emptyItems.isKnownEmpty)
        // After 31 days of full inactivity (cachedAt expired), the entire offline cache wipes cleanly.
        let future = F.now.addingTimeInterval(31 * day)
        let expired = try await read(store, now: future)
        XCTAssertTrue(expired.items.isEmpty)
        XCTAssertNil(expired.home)
        XCTAssertNil(expired.cursor)
    }

    func testPairingOperationGateInvalidatesStaleAsyncExchangeAfterManualSave() {
        let gate = PairingOperationGate()
        let scanToken = gate.begin()
        XCTAssertTrue(gate.isCurrent(scanToken))
        let manualToken = gate.begin()
        XCTAssertFalse(gate.isCurrent(scanToken))
        XCTAssertTrue(gate.isCurrent(manualToken))
    }

    func testLegacyV1CacheClearsCursorOnUpgradeSoOldUnsettledItemsResync() async throws {
        let root = cacheTestDirectory()
        let store = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        var legacy = try await read(store)
        legacy.cursor = "42"
        legacy.sourceStatus = F.fresh
        legacy.schemaVersion = 1
        let data = try JSONEncoder().encode(legacy)
        try data.write(to: store.fileURL, options: .atomic)
        let upgraded = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        let restored = try await read(upgraded, now: F.now)
        XCTAssertNil(restored.cursor)
        XCTAssertEqual(restored.schemaVersion, LocalCacheSnapshot.currentSchemaVersion)
    }

    func testBindingChangeUnbindAndDelayedOldGatewayCannotRestoreContent() async throws {
        let root = cacheTestDirectory()
        let store = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        var original = try await read(store)
        original.items = [F.item(title: "私有事项")]
        original.commands = [F.command()]
        original.home = F.home(items: original.items)
        original.cursor = "123"
        original = try await store.commit(original, now: F.now)
        try await store.bind(gatewayKey: F.key)
        let unchanged = try await read(store)
        XCTAssertEqual(unchanged, original)
        try await store.bind(gatewayKey: "https://other.example|phone")
        let clean = try await read(store)
        XCTAssertTrue(clean.items.isEmpty && clean.commands.isEmpty)
        XCTAssertNil(clean.cachedAt)
        XCTAssertNil(clean.cursor)
        XCTAssertNil(clean.home)
        let bytes = try String(contentsOf: store.fileURL, encoding: .utf8)
        XCTAssertFalse(bytes.contains("私有事项"))
        XCTAssertFalse(bytes.contains(F.device))
        do {
            try await store.commit(original, now: F.now)
            XCTFail("Previous gateway must not write")
        } catch { XCTAssertEqual(error as? BeanIssue, .pairingChanged) }
        try await store.bind(gatewayKey: F.key)
        do {
            try await store.commit(original, now: F.now)
            XCTFail("The previous binding must not survive A → B → A")
        } catch { XCTAssertEqual(error as? BeanIssue, .invalidTransition) }
        try await store.bind(gatewayKey: nil)
        let unbound = try await store.snapshot()
        XCTAssertNil(unbound)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testColdRebindAndUnbindLeaveRealOutboxIndexAndAudioUntouched() async throws {
        let root = cacheTestDirectory()
        let queue = try OutboxStore(directory: root.appending(path: "Outbox", directoryHint: .isDirectory))
        let id = UUID()
        try queue.update {
            $0.handle(.started(fileId: 123), at: F.now, id: id)
            $0.handle(.stopped)
            try $0.finalize(id, fileId: 123, durationMs: 2000)
            try $0.verifying(id)
        }
        let audio = try VerifiedAudio(file: RecordingFile(id: 123, endTime: nil, durationMs: 2000),
                                      data: Data(OggOpus.mux(frames: Array(repeating: [0x78, 1], count: 100))))
        try queue.enqueue(id, audio: audio)
        let indexURL = queue.directory.appending(path: "outbox.json")
        let index = try Data(contentsOf: indexURL)
        let audioURL = try queue.checkedFile(id)
        let store = try LocalCacheStore(directory: root, gatewayKey: F.key)
        XCTAssertEqual(store.fileURL.lastPathComponent, "v2-cache.json")
        XCTAssertNotEqual(store.fileURL.deletingLastPathComponent().path, queue.directory.path)
        var snapshot = try await read(store)
        snapshot.items = [F.item()]
        try await store.commit(snapshot, now: F.now)
        let other = try LocalCacheStore(directory: root, gatewayKey: "other")
        let empty = try await read(other)
        XCTAssertTrue(empty.items.isEmpty)
        _ = try LocalCacheStore(directory: root, gatewayKey: nil)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.fileURL.path))
        XCTAssertEqual(try Data(contentsOf: indexURL), index)
        XCTAssertEqual(try Data(contentsOf: audioURL), audio.data)
        let restored = try OutboxStore(directory: queue.directory)
        XCTAssertEqual(restored.machine[id]?.state, .queued)
        XCTAssertEqual(try restored.checkedFile(id), audioURL)
    }
}
