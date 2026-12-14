import Foundation
import XCTest
@testable import FrankBeanCore

private actor ScriptedTransport: MobileV2Transport {
    let gatewayKey: String
    private var pages: [SyncResponse]
    private var homes: [HomeSnapshot]
    private let duringRequest: (@Sendable () async throws -> Void)?
    private(set) var requests: [SyncRequest] = []

    init(_ pages: [SyncResponse], homes: [HomeSnapshot] = [], key: String = V2Fixtures.key,
         duringRequest: (@Sendable () async throws -> Void)? = nil) {
        gatewayKey = key
        self.pages = pages
        self.homes = homes
        self.duringRequest = duringRequest
    }

    func sync(_ request: SyncRequest) async throws -> SyncResponse {
        requests.append(request)
        try await duringRequest?()
        guard !pages.isEmpty else { throw BeanIssue.network }
        return pages.removeFirst()
    }

    func home() async throws -> HomeSnapshot {
        guard !homes.isEmpty else { throw BeanIssue.network }
        return homes.removeFirst()
    }
}

@MainActor
final class SyncCoordinatorTests: XCTestCase {
    private typealias F = V2Fixtures

    private func store() throws -> LocalCacheStore {
        try LocalCacheStore(directory: cacheTestDirectory(), gatewayKey: F.key, now: F.now)
    }

    private func upsert(_ seq: Int64, _ item: UnifiedItem) -> SyncChange {
        SyncChange(seq: seq, collection: .items, ref: item.itemRef, eventType: .upsert, item: item, command: nil)
    }

    private func voice(_ seq: Int64, _ row: VoiceCommandSummary) -> SyncChange {
        SyncChange(seq: seq, collection: .commands, ref: row.commandId, eventType: .upsert, item: nil, command: row)
    }

    private func remove(_ seq: Int64, _ ref: String, _ collection: SyncCollection = .items) -> SyncChange {
        SyncChange(seq: seq, collection: collection, ref: ref, eventType: .remove, item: nil, command: nil)
    }

    private func page(_ cursor: String, _ changes: [SyncChange] = [], removed: [String] = [],
                      more: Bool = false, reset: Bool = false, status: SourceStatus = F.fresh) -> SyncResponse {
        SyncResponse(ok: true, nextCursor: cursor, cursorResetRequired: reset, hasMore: more, changes: changes,
                     removedRefs: removed, sourceStatus: status, checkedAt: F.time())
    }

    func testFirstPullPaginationRestartAndIncrementalUpsertAndRemove() async throws {
        let root = cacheTestDirectory()
        let cache = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        let transport = ScriptedTransport([
            page("2", [upsert(1, F.item("a")), voice(2, F.command())], more: true),
            page("4", [upsert(3, F.item("b")), upsert(4, F.item("c"))]),
            page("9", [upsert(7, F.item("a", title: "新标题")), remove(6, "a"), remove(5, "b"),
                       remove(8, F.id, .commands), voice(9, F.command("other"))], removed: ["a", "c"]),
            page("10", removed: ["other"])
        ], homes: [F.home()])
        let coordinator = SyncCoordinator(transport: transport, cache: cache)
        let home = try await coordinator.refreshHome(now: F.now)
        XCTAssertEqual(home.cursor, "1042")
        let first = try await coordinator.sync(now: F.now)
        XCTAssertEqual(first.cursor, "4")
        XCTAssertEqual(Set(first.items.map(\.itemRef)), ["a", "b", "c"])
        XCTAssertEqual(first.commands, [F.command()])
        XCTAssertEqual(first.home, home)
        let restarted = try LocalCacheStore(directory: root, gatewayKey: F.key, now: F.now)
        let resumed = SyncCoordinator(transport: transport, cache: restarted)
        let second = try await resumed.sync(now: F.now)
        XCTAssertEqual(second.cursor, "9")
        XCTAssertEqual(second.items, [F.item("a", title: "新标题")])
        XCTAssertEqual(second.commands, [F.command("other")])
        let third = try await resumed.sync(now: F.now)
        XCTAssertTrue(third.commands.isEmpty)
        XCTAssertEqual(third.items, second.items)
        let requests = await transport.requests
        XCTAssertEqual(requests, ["0", "2", "4", "9"].map { SyncRequest(cursor: $0) })
    }

    func testResetDiscardsTentativePagesAndReplacesOnlyAfterCompleteFullPull() async throws {
        let cache = try store()
        let transport = ScriptedTransport([
            page("old", [upsert(1, F.item("old")), voice(2, F.command())]),
            page("stale", [upsert(3, F.item("discard"))], more: true),
            page("bad", [upsert(4, F.item("skip"))], reset: true),
            page("next", [upsert(10, F.item("new"))], more: true),
            page("fresh", [upsert(11, F.item("second"))])
        ])
        let coordinator = SyncCoordinator(transport: transport, cache: cache)
        try await coordinator.sync(now: F.now)
        let rebuilt = try await coordinator.sync(now: F.now)
        XCTAssertEqual(rebuilt.cursor, "fresh")
        XCTAssertEqual(Set(rebuilt.items.map(\.itemRef)), ["new", "second"])
        XCTAssertTrue(rebuilt.commands.isEmpty)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.cursor), ["0", "old", "stale", "0", "next"])
    }

    func testInterruptedOrMalformedPullNeverPublishesPartialStateOrLoops() async throws {
        let cache = try store()
        let start = ScriptedTransport([page("10", [upsert(1, F.item())])])
        let original = try await SyncCoordinator(transport: start, cache: cache).sync(now: F.now)
        let mismatch = SyncChange(seq: 2, collection: .items, ref: "wrong", eventType: .upsert,
                                  item: F.item(), command: nil)
        let data = try JSONEncoder().encode(F.item())
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["updatedAt"] = "broken"
        let badDate = try JSONDecoder().decode(UnifiedItem.self, from: JSONSerialization.data(withJSONObject: json))
        let scripts = [
            [page("11", [remove(11, F.ref)], more: true)],
            [page("0", reset: true), page("11", more: true)],
            [page("0", reset: true), page("0", reset: true)],
            [page("11", more: true), page("10", more: true)],
            [page("11", [mismatch])],
            [page("11", [upsert(11, badDate)])],
            [page("", [])]
        ]
        for script in scripts {
            let transport = ScriptedTransport(script)
            do {
                _ = try await SyncCoordinator(transport: transport, cache: cache).sync(now: F.now.addingTimeInterval(30))
                XCTFail("An incomplete pull advanced the cursor")
            } catch {
                XCTAssertTrue([BeanIssue.network, .invalidReceipt].contains(error as? BeanIssue ?? .invalidTransition))
            }
            let after = try await cache.snapshot(now: F.now)
            XCTAssertEqual(after, original)
            let requests = await transport.requests
            XCTAssertLessThanOrEqual(requests.count, 3)
        }
    }

    func testUnavailableSourceSurvivesIncrementalRemovalsFullResetAndReplay() async throws {
        let cache = try store()
        let missing = SourceStatus(commitments: .unavailable, works: .fresh, escalations: .fresh,
                                   approvals: .unauthorized, commands: .stale)
        let transport = ScriptedTransport([
            page("3", [upsert(1, F.item()), upsert(2, F.item("w", kind: .work)), voice(3, F.command())]),
            page("6", [remove(4, F.ref), remove(5, "w"), remove(6, F.id, .commands)],
                 removed: [F.ref, F.id], status: missing),
            page("0", reset: true),
            page("7", more: true, status: missing),
            page("8"),
            page("9", [upsert(9, F.item("recovered"))])
        ])
        let coordinator = SyncCoordinator(transport: transport, cache: cache)
        try await coordinator.sync(now: F.now)
        let partial = try await coordinator.sync(now: F.now)
        XCTAssertEqual(partial.cursor, "3")
        XCTAssertEqual(partial.items, [F.item()])
        XCTAssertEqual(partial.commands, [F.command()])
        XCTAssertEqual(partial.sourceStatus, missing)
        XCTAssertFalse(partial.isKnownEmpty)
        let reset = try await coordinator.sync(now: F.now)
        XCTAssertNil(reset.cursor)
        XCTAssertEqual(reset.items, [F.item()])
        XCTAssertEqual(reset.commands, [F.command()])
        XCTAssertEqual(reset.sourceStatus, missing)
        let recovered = try await coordinator.sync(now: F.now)
        XCTAssertEqual(recovered.cursor, "9")
        XCTAssertEqual(recovered.items, [F.item("recovered")])
        XCTAssertTrue(recovered.commands.isEmpty)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.cursor), ["0", "3", "3", "0", "7", "0"])
    }

    func testNoRowsWithIncompleteSourcesCannotEstablishEmpty() async throws {
        let transport = ScriptedTransport([page("1", status: F.partial), page("2")])
        let coordinator = SyncCoordinator(transport: transport, cache: try store())
        let partial = try await coordinator.sync(now: F.now)
        XCTAssertTrue(partial.items.isEmpty)
        XCTAssertFalse(partial.isKnownEmpty)
        XCTAssertNil(partial.cursor)
        let complete = try await coordinator.sync(now: F.now)
        XCTAssertTrue(complete.isKnownEmpty)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.cursor), ["0", "0"])
    }

    func testExpiredHomeCannotReplaceAValidOfflineSnapshot() async throws {
        let cache = try store()
        let initial = F.home(items: [F.item()])
        let expired = F.home(at: F.now.addingTimeInterval(-31 * 86400))
        let coordinator = SyncCoordinator(transport: ScriptedTransport([], homes: [initial, expired]), cache: cache)
        try await coordinator.refreshHome(now: F.now)
        do {
            _ = try await coordinator.refreshHome(now: F.now.addingTimeInterval(60))
            XCTFail("An expired response changed the offline view")
        } catch { XCTAssertEqual(error as? BeanIssue, .invalidReceipt) }
        let saved = try await cache.snapshot(now: F.now.addingTimeInterval(60))
        XCTAssertEqual(saved?.home, initial)
        XCTAssertEqual(saved?.cachedAt, F.now)
    }

    func testPartialHomeKeepsLastSummariesAndDoesNotInventZeroCounts() async throws {
        let cache = try store()
        var home = F.home(items: [F.item(), F.item("w", kind: .work)], commands: [F.command()])
        home.decisionItems = [F.item("es", kind: .escalation, bucket: .decision)]
        home.approvalSummary.items = [ApprovalSummaryItem(title: "差旅报销审批", itemRef: "ap:1", updatedAt: F.time())]
        let status = SourceStatus(commitments: .unavailable, works: .fresh, escalations: .unavailable,
                                  approvals: .unavailable, commands: .unavailable)
        let transport = ScriptedTransport([], homes: [home, F.home(status: status), F.home()])
        let coordinator = SyncCoordinator(transport: transport, cache: cache)
        try await coordinator.refreshHome(now: F.now)
        let partial = try await coordinator.refreshHome(now: F.now)
        XCTAssertEqual(partial.activeItems, [F.item()])
        XCTAssertEqual(partial.decisionItems, home.decisionItems)
        XCTAssertEqual(partial.recentCommands, home.recentCommands)
        XCTAssertEqual(partial.approvalSummary.items, home.approvalSummary.items)
        XCTAssertFalse(partial.approvalSummary.available)
        XCTAssertNil(partial.approvalSummary.pendingCount)
        XCTAssertNil(partial.approvalSummary.todayAutoCount)
        XCTAssertNil(partial.counts.decision)
        XCTAssertNil(partial.counts.active)
        XCTAssertNil(partial.counts.waiting)
        XCTAssertNil(partial.counts.completed)
        XCTAssertNil(partial.counts.parked)
        XCTAssertNil(partial.counts.needsCheckCommands)
        let restored = try await cache.snapshot(now: F.now)
        XCTAssertEqual(restored?.home, partial)
        XCTAssertNil(restored?.cursor)
        let updated = try await coordinator.refreshHome(now: F.now)
        XCTAssertTrue(updated.activeItems.isEmpty)
        XCTAssertEqual(updated.counts.active, 0)
    }

    func testTransportCannotReadAnotherBindingOrCommitAfterRePairing() async throws {
        let cache = try store()
        let wrong = ScriptedTransport([], key: "other")
        let delayed = ScriptedTransport([page("1", [upsert(1, F.item())], more: true)]) {
            try await cache.bind(gatewayKey: "next")
        }
        for transport in [wrong, delayed] {
            do {
                _ = try await SyncCoordinator(transport: transport, cache: cache).sync(now: F.now)
                XCTFail("Expected gateway mismatch")
            } catch { XCTAssertEqual(error as? BeanIssue, .pairingChanged) }
        }
        let skipped = await wrong.requests
        let stopped = await delayed.requests
        XCTAssertTrue(skipped.isEmpty)
        XCTAssertEqual(stopped.count, 1)
        let fresh = try await cache.snapshot(now: F.now)
        XCTAssertEqual(fresh?.gatewayKey, "next")
        XCTAssertTrue(fresh?.items.isEmpty == true)
        XCTAssertNil(fresh?.cachedAt)
    }

    func testActiveVoiceOutranksRunningWorkThenIdle() async throws {
        let cache = try store()
        let initial = try await cache.snapshot(now: F.now)
        var state = try XCTUnwrap(initial)
        XCTAssertEqual(SyncCoordinator.recommendedPollInterval(for: state), 30)
        state.home = F.home(commands: [F.command(status: .queued)])
        XCTAssertEqual(SyncCoordinator.recommendedPollInterval(for: state), 2.5)
        state.sourceStatus = F.fresh
        state.items = [F.item(stages: .init(audioState: .uploading))]
        XCTAssertEqual(SyncCoordinator.recommendedPollInterval(for: state), 2.5)
        state.items = [F.item(stages: .init(workState: .running))]
        XCTAssertEqual(SyncCoordinator.recommendedPollInterval(for: state), 8)
        state.commands = [F.command(status: .transcribing)]
        XCTAssertEqual(SyncCoordinator.recommendedPollInterval(for: state), 2.5)
        state.commands = [F.command(status: .completed)]
        XCTAssertEqual(SyncCoordinator.recommendedPollInterval(for: state), 8)
        var machine = CommandStateMachine()
        machine.handle(.started(fileId: 123), at: F.now)
        XCTAssertEqual(SyncCoordinator.recommendedPollInterval(for: state, localCommands: machine.commands), 2.5)
    }

    func testIncrementalSyncSelfHealsWhenServerDecisionCountExceedsLocalItems() async throws {
        let cache = try store()
        let initialSnap = try await cache.snapshot(now: F.now)
        var seeded = try XCTUnwrap(initialSnap)
        seeded.cursor = "10"
        seeded.sourceStatus = F.fresh
        seeded.items = []
        let sixDecisions = (1...6).map { idx in
            F.item("cm:dec-\(idx)", bucket: .decision, title: "待拍板 \(idx)", at: F.now.addingTimeInterval(-31 * 86400))
        }
        var home = F.home(items: [], commands: [])
        home.counts = HomeCounts(decision: 6, active: 0, waiting: 0, parked: 0, completed: 0, needsCheckCommands: 0)
        home.decisionItems = Array(sixDecisions.prefix(5))
        seeded.home = home
        try await cache.commit(seeded, now: F.now)

        let transport = ScriptedTransport([
            page("10", []), // incremental sync from cursor "10" has 0 changes
            page("16", sixDecisions.enumerated().map { upsert(Int64($0.offset + 1), $0.element) }), // self-heal full pull from "0"
        ])
        let synced = try await SyncCoordinator(transport: transport, cache: cache).sync(now: F.now)
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.cursor), ["10", "0"])
        XCTAssertEqual(synced.items.filter { $0.bucket == ItemBucket.decision }.count, 6)
        XCTAssertEqual(synced.cursor, "16")
    }
}
