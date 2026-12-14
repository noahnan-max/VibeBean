import Foundation

public protocol MobileV2Transport: Sendable {
    var gatewayKey: String { get }
    func sync(_ request: SyncRequest) async throws -> SyncResponse
    func home() async throws -> HomeSnapshot
}

extension MobileAPIV2: MobileV2Transport {}

extension SourceStatus {
    // One incomplete page makes absence unreliable for that source throughout this pull.
    func combined(with other: SourceStatus) -> SourceStatus {
        func worst(_ a: SourceFreshness, _ b: SourceFreshness) -> SourceFreshness {
            for state in [SourceFreshness.unauthorized, .unavailable, .stale] where a == state || b == state {
                return state
            }
            return .fresh
        }
        return SourceStatus(commitments: worst(commitments, other.commitments), works: worst(works, other.works),
                            escalations: worst(escalations, other.escalations), approvals: worst(approvals, other.approvals),
                            commands: worst(commands, other.commands))
    }
}

extension HomeSnapshot {
    mutating func respectCoverage(previous: HomeSnapshot? = nil) {
        let status = sourceStatus
        let workKnown = status.commitments == .fresh && status.works == .fresh
        counts = HomeCounts(decision: workKnown && status.escalations == .fresh ? counts.decision : nil,
                            active: workKnown ? counts.active : nil, waiting: workKnown ? counts.waiting : nil,
                            parked: workKnown ? counts.parked : nil, completed: workKnown ? counts.completed : nil,
                            needsCheckCommands: status.commands == .fresh ? counts.needsCheckCommands : nil)
        if !approvalSummary.available || status.approvals != .fresh {
            approvalSummary = ApprovalSummary(available: false, pendingCount: nil, todayAutoCount: nil,
                                               items: previous?.approvalSummary.items ?? approvalSummary.items)
        }
        guard let previous else { return }
        let live = Set((decisionItems + activeItems).map(\.itemRef))
        let missing: (UnifiedItem) -> Bool = { status[$0.kind] != .fresh && !live.contains($0.itemRef) }
        decisionItems += previous.decisionItems.filter(missing)
        activeItems += previous.activeItems.filter(missing)
        if status.commands != .fresh {
            let ids = Set(recentCommands.map(\.commandId))
            recentCommands += previous.recentCommands.filter { !ids.contains($0.commandId) }
        }
    }
}

public struct SyncCoordinator: Sendable {
    private let transport: any MobileV2Transport
    private let cache: LocalCacheStore

    public init(transport: any MobileV2Transport, cache: LocalCacheStore) {
        self.transport = transport
        self.cache = cache
    }

    public static func recommendedPollInterval(isActive: Bool, hasRunningWork: Bool) -> TimeInterval {
        if isActive { return 2.5 }
        return hasRunningWork ? 8 : 30
    }

    public static func recommendedPollInterval(for snapshot: LocalCacheSnapshot,
                                               localCommands: [BeanCommand] = []) -> TimeInterval {
        // A home refresh may finish before the first collections pull.
        let commands = snapshot.sourceStatus == nil ? snapshot.home?.recentCommands ?? [] : snapshot.commands
        let items = snapshot.sourceStatus == nil ? snapshot.home?.activeItems ?? [] : snapshot.items
        let active = localCommands.contains { row in
            row.cancelPending || [.recording, .waitingFileFinalized, .downloading, .verifying,
                                  .queued, .uploading, .serverAccepted].contains(row.state)
        } || commands.contains { !$0.status.isTerminal } || items.contains {
            $0.statusStages.audioState == .recording || $0.statusStages.audioState == .uploading
        }
        let running = items.contains { item in
            let stages = item.statusStages
            return stages.workState == .running || stages.workState == .queued || stages.deliveryState == .sending
        }
        return recommendedPollInterval(isActive: active, hasRunningWork: running)
    }

    private func snapshot(now: Date) async throws -> LocalCacheSnapshot {
        try Task.checkCancellation()
        guard let snapshot = try await cache.snapshot(now: now), snapshot.gatewayKey == transport.gatewayKey
        else { throw BeanIssue.pairingChanged }
        return snapshot
    }

    /// A home cursor only describes the limited home view. Never advance the collections cursor with it.
    @discardableResult
    public func refreshHome(now: Date = Date()) async throws -> HomeSnapshot {
        var state = try await snapshot(now: now)
        var home = try await transport.home()
        try Task.checkCancellation()
        guard home.ok, try LocalCacheSnapshot.timestamp(home.checkedAt) >= now.addingTimeInterval(-LocalCacheSnapshot.retention)
        else { throw BeanIssue.invalidReceipt }
        home.respectCoverage(previous: state.home)
        state.home = home
        let saved = try await cache.commit(state, now: now)
        guard let summary = saved.home else { throw BeanIssue.invalidReceipt }
        return summary
    }

    /// Accumulate pages privately. A reset, interrupted transfer or bad page cannot publish a partial view.
    @discardableResult
    public func sync(now: Date = Date()) async throws -> LocalCacheSnapshot {
        var state = try await snapshot(now: now)
        var cursor = state.cursor ?? "0"
        var full = cursor == "0" || cursor.isEmpty
        var reset = false
        var visited = Set<String>()
        var pages = [SyncResponse]()
        while true {
            try Task.checkCancellation()
            guard visited.insert(cursor).inserted else { throw BeanIssue.invalidReceipt }
            let page = try await transport.sync(SyncRequest(cursor: cursor))
            try Task.checkCancellation()
            guard page.ok else { throw BeanIssue.invalidReceipt }
            if page.cursorResetRequired {
                guard !reset else { throw BeanIssue.invalidReceipt }
                reset = true
                full = true
                cursor = "0"
                pages.removeAll()
                visited.removeAll()
            } else {
                guard !page.nextCursor.isEmpty else { throw BeanIssue.invalidReceipt }
                _ = try LocalCacheSnapshot.timestamp(page.checkedAt)
                pages.append(page)
                cursor = page.nextCursor
                if !page.hasMore {
                    // Self-heal once if an incremental pull leaves fewer open items than server's known home counts.
                    if !full && !reset && Self.needsCountRecovery(pages: pages, state: state) {
                        reset = true
                        full = true
                        cursor = "0"
                        pages.removeAll()
                        visited.removeAll()
                        try await cache.validate(state)
                        continue
                    }
                    break
                }
            }
            try await cache.validate(state)
        }
        try Self.merge(pages, full: full, into: &state)
        try Task.checkCancellation()
        return try await cache.commit(state, now: now)
    }

    private static func needsCountRecovery(pages: [SyncResponse], state: LocalCacheSnapshot) -> Bool {
        guard let home = state.home, home.sourceStatus.isComplete else { return false }
        var preview = state
        guard (try? Self.merge(pages, full: false, into: &preview)) != nil,
              preview.sourceStatus?.isComplete == true else { return false }
        let checks: [(ItemBucket, Int?)] = [
            (.decision, home.counts.decision),
            (.active, home.counts.active),
            (.waiting, home.counts.waiting),
            (.parked, home.counts.parked),
        ]
        return checks.contains { bucket, expected in
            guard let expected, expected > 0 else { return false }
            return preview.items.filter { $0.bucket == bucket }.count < expected
        }
    }

    private static func merge(_ pages: [SyncResponse], full: Bool, into state: inout LocalCacheSnapshot) throws {
        guard let last = pages.last else { throw BeanIssue.invalidReceipt }
        let status = pages.dropLast().reduce(last.sourceStatus) { $0.combined(with: $1.sourceStatus) }
        var items = [String: UnifiedItem]()
        var commands = [String: VoiceCommandSummary]()
        for item in state.items where !full || status[item.kind] != .fresh { items[item.itemRef] = item }
        if !full || status.commands != .fresh {
            for command in state.commands { commands[command.commandId] = command }
        }
        func remove(_ ref: String, from collection: SyncCollection) {
            switch collection {
            case .items:
                if let item = items[ref], status[item.kind] == .fresh { items[ref] = nil }
            case .commands:
                if status.commands == .fresh { commands[ref] = nil }
            }
        }

        for page in pages {
            var explicitRemovals = Set<String>()
            for change in page.changes.sorted(by: { $0.seq < $1.seq }) {
                guard !change.ref.isEmpty else { throw BeanIssue.invalidReceipt }
                switch (change.eventType, change.collection) {
                case (.upsert, .items):
                    guard let item = change.item, item.itemRef == change.ref else { throw BeanIssue.invalidReceipt }
                    items[change.ref] = item
                case (.upsert, .commands):
                    guard let command = change.command, command.commandId == change.ref else { throw BeanIssue.invalidReceipt }
                    commands[change.ref] = command
                case (.remove, let collection):
                    explicitRemovals.insert(change.ref)
                    remove(change.ref, from: collection)
                }
            }
            // Some pages also list the sequenced removals in removedRefs. Do not undo a later upsert.
            for ref in page.removedRefs where !explicitRemovals.contains(ref) {
                remove(ref, from: .items)
                remove(ref, from: .commands)
            }
        }
        state.items = items.values.sorted { ($0.updatedAt, $0.itemRef) > ($1.updatedAt, $1.itemRef) }
        state.commands = commands.values.sorted { ($0.updatedAt, $0.commandId) > ($1.updatedAt, $1.commandId) }
        state.sourceStatus = status
        // Keep the last safe checkpoint until the missing source can be replayed.
        if status.isComplete { state.cursor = last.nextCursor }
        else if full { state.cursor = nil }
        if !status.isComplete, var home = state.home {
            home.sourceStatus = home.sourceStatus.combined(with: status)
            home.respectCoverage()
            state.home = home
        }
    }
}
