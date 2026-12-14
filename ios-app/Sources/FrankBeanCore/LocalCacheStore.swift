import Foundation

public struct LocalCacheSnapshot: Codable, Sendable, Equatable {
    public let gatewayKey: String
    public internal(set) var cursor: String?
    public internal(set) var sourceStatus: SourceStatus?
    public internal(set) var items: [UnifiedItem] = []
    public internal(set) var commands: [VoiceCommandSummary] = []
    public internal(set) var home: HomeSnapshot?
    public fileprivate(set) var cachedAt: Date?
    public internal(set) var schemaVersion: Int = Self.currentSchemaVersion

    // Bump when retention semantics widen so older pruned disk caches perform a one-time full resync.
    static let currentSchemaVersion = 2

    // A late response must not overwrite a newer sync, even after switching A → B → A.
    fileprivate var revision = UUID()

    public init(gatewayKey: String) {
        self.gatewayKey = gatewayKey
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        gatewayKey = try fields.decode(String.self, forKey: .gatewayKey)
        cursor = try fields.decodeIfPresent(String.self, forKey: .cursor)
        sourceStatus = try fields.decodeIfPresent(SourceStatus.self, forKey: .sourceStatus)
        items = try fields.decodeIfPresent([UnifiedItem].self, forKey: .items) ?? []
        commands = try fields.decodeIfPresent([VoiceCommandSummary].self, forKey: .commands) ?? []
        home = try fields.decodeIfPresent(HomeSnapshot.self, forKey: .home)
        cachedAt = try fields.decodeIfPresent(Date.self, forKey: .cachedAt)
        revision = try fields.decodeIfPresent(UUID.self, forKey: .revision) ?? UUID()
        schemaVersion = try fields.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
    }

    /// A missing source, non-zero server counts, or an empty newly bound cache is not evidence of an empty work list.
    public var isKnownEmpty: Bool {
        let serverCountsClear: Bool = {
            guard let home else { return true }
            return home.sourceStatus.isComplete
                && (home.counts.decision ?? 1) == 0
                && (home.counts.active ?? 1) == 0
                && (home.counts.waiting ?? 1) == 0
                && (home.counts.parked ?? 1) == 0
                && (home.approvalSummary.pendingCount ?? 0) == 0
        }()
        return sourceStatus?.isComplete == true && serverCountsClear
            && cursor != nil && items.isEmpty && commands.isEmpty
    }

    static let retention: TimeInterval = 30 * 24 * 60 * 60

    static func timestamp(_ value: String) throws -> Date {
        let date = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
        guard let date else { throw BeanIssue.invalidReceipt }
        return date
    }

    private static func isSettled(_ item: UnifiedItem) -> Bool {
        item.bucket == .completed || item.bucket == .ignored
    }

    fileprivate mutating func prune(now: Date) throws {
        let cutoff = now.addingTimeInterval(-Self.retention)
        func summaries(_ rows: [VoiceCommandSummary]) throws -> [VoiceCommandSummary] {
            try rows.compactMap { row in
                guard try Self.timestamp(row.updatedAt) >= cutoff else { return nil }
                var summary = row
                summary.transcriptFull = nil
                return summary
            }
        }
        // Upgrade older pre-v2 caches that may have pruned >30d unsettled items: clear cursor so next sync re-pulls cleanly.
        if schemaVersion < Self.currentSchemaVersion {
            cursor = nil
            schemaVersion = Self.currentSchemaVersion
        }
        // If the whole offline cache has not been refreshed for >30 days, expire everything cleanly.
        if let cachedAt, cachedAt < cutoff {
            self.cachedAt = nil
            cursor = nil
            sourceStatus = nil
            items = []
            commands = []
            home = nil
            return
        }
        // Keep unsettled (decision / active / waiting / parked) items intact while cache is live;
        // only prune settled history and old voice records past the 30-day rolling window.
        let shouldPruneItem: (UnifiedItem) throws -> Bool = { item in
            let date = try Self.timestamp(item.updatedAt)
            return Self.isSettled(item) && date < cutoff
        }
        try items.removeAll(where: shouldPruneItem)
        commands = try summaries(commands)
        guard var home else { return }
        guard try Self.timestamp(home.checkedAt) >= cutoff else {
            self.home = nil
            return
        }
        home.recentCommands = try summaries(home.recentCommands)
        try home.activeItems.removeAll(where: shouldPruneItem)
        try home.decisionItems.removeAll(where: shouldPruneItem)
        try home.approvalSummary.items.removeAll { item in
            guard let updatedAt = item.updatedAt else { return false }
            return try Self.timestamp(updatedAt) < cutoff
        }
        self.home = home
    }
}

/// One writer per cache directory. The only file this store replaces or unlinks is v2-cache.json.
public actor LocalCacheStore {
    public nonisolated let fileURL: URL
    private var gatewayKey: String?

    /// Pass the shared application data root. V2Cache is a sibling of the upload queue.
    public init(directory: URL, gatewayKey: String?, now: Date = Date()) throws {
        var folder = directory.appending(path: "V2Cache", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #if os(iOS)
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try folder.setResourceValues(flags)
        #endif
        fileURL = folder.appending(path: "v2-cache.json")
        self.gatewayKey = gatewayKey
        try Self.prepare(fileURL, key: gatewayKey, now: now)
    }

    private static func prepare(_ url: URL, key: String?, now: Date) throws {
        let exists = FileManager.default.fileExists(atPath: url.path)
        guard let key else {
            if exists { try FileManager.default.removeItem(at: url) }
            return
        }
        guard !key.isEmpty else { throw BeanIssue.pairing }
        if exists {
            // A read failure (for example a locked phone) must not invalidate a healthy file.
            let bytes = try Data(contentsOf: url)
            if let saved = try? JSONDecoder().decode(LocalCacheSnapshot.self, from: bytes), saved.gatewayKey == key {
                var restored = saved
                try restored.prune(now: now)
                if restored != saved { try write(restored, to: url) }
                return
            }
        }
        // Different binding or unreadable JSON. This is a disposable projection, never the outbox.
        try write(LocalCacheSnapshot(gatewayKey: key), to: url)
    }

    private static func write(_ snapshot: LocalCacheSnapshot, to url: URL) throws {
        let bytes = try JSONEncoder().encode(snapshot)
        try V2Privacy.check(bytes)
        #if os(iOS)
        try bytes.write(to: url, options: [.atomic, .completeFileProtection])
        #else
        try bytes.write(to: url, options: .atomic)
        #endif
    }

    public func bind(gatewayKey key: String?) throws {
        guard key != gatewayKey else { return }
        try Self.prepare(fileURL, key: key, now: Date())
        gatewayKey = key
    }

    private func read(_ key: String) throws -> LocalCacheSnapshot {
        guard gatewayKey == key else { throw BeanIssue.pairingChanged }
        let bytes = try Data(contentsOf: fileURL)
        let saved = try JSONDecoder().decode(LocalCacheSnapshot.self, from: bytes)
        guard saved.gatewayKey == key else { throw BeanIssue.pairingChanged }
        return saved
    }

    public func snapshot(now: Date = Date()) throws -> LocalCacheSnapshot? {
        guard let gatewayKey else { return nil }
        let saved = try read(gatewayKey)
        var current = saved
        try current.prune(now: now)
        if current != saved { try Self.write(current, to: fileURL) }
        return current
    }

    /// Only merge a server projection already known to this cache. Counts and cursors
    /// describe a server snapshot and cannot be recomputed from a single receipt.
    @discardableResult
    public func applyUpdatedItem(_ item: UnifiedItem, now: Date = Date()) throws -> LocalCacheSnapshot? {
        guard let gatewayKey else { return nil }
        if let source = item.responseGatewayKey, source != gatewayKey { throw BeanIssue.pairingChanged }
        try V2Privacy.check(JSONEncoder().encode(item))
        guard var state = try snapshot(now: now) else { return nil }
        let matches: (UnifiedItem) -> Bool = { $0.itemRef == item.itemRef }
        let previous = [state.items.first(where: matches), state.home?.decisionItems.first(where: matches),
                        state.home?.activeItems.first(where: matches)].compactMap { $0 }
        guard !previous.isEmpty else { return state }
        let updatedAt = try LocalCacheSnapshot.timestamp(item.updatedAt)
        for row in previous {
            guard row.kind == item.kind else { throw BeanIssue.invalidReceipt }
            let existingAt = try LocalCacheSnapshot.timestamp(row.updatedAt)
            if existingAt > updatedAt { return state }
            let versionPairs: [(Int?, Int?)] = [
                (row.versions.businessVersion, item.versions.businessVersion),
                (row.versions.trackingVersion, item.versions.trackingVersion),
                (row.versions.contentVersion, item.versions.contentVersion),
            ]
            var anyIncreased = false
            for (oldV, newV) in versionPairs {
                if let oldV, let newV {
                    if newV < oldV { return state }
                    if newV > oldV { anyIncreased = true }
                } else if oldV != nil && newV == nil {
                    return state
                } else if oldV == nil && newV != nil {
                    anyIncreased = true
                }
            }
            if existingAt == updatedAt && !anyIncreased && row.versions.viewRevision != item.versions.viewRevision {
                return state
            }
        }

        func replace(in rows: inout [UnifiedItem], include: Bool) {
            let index = rows.firstIndex(where: matches) ?? 0
            rows.removeAll(where: matches)
            if include { rows.insert(item, at: index) }
        }
        replace(in: &state.items, include: true)
        if var home = state.home {
            replace(in: &home.decisionItems, include: item.bucket == .decision)
            replace(in: &home.activeItems, include: item.bucket == .active)
            state.home = home
        }
        return try commit(state, now: now)
    }

    func validate(_ snapshot: LocalCacheSnapshot) throws {
        let prior = try read(snapshot.gatewayKey)
        guard prior.revision == snapshot.revision else { throw BeanIssue.invalidTransition }
    }

    @discardableResult
    func commit(_ snapshot: LocalCacheSnapshot, now: Date) throws -> LocalCacheSnapshot {
        try Task.checkCancellation()
        try validate(snapshot)
        var next = snapshot
        next.revision = UUID()
        next.cachedAt = now
        try next.prune(now: now)
        try Self.write(next, to: fileURL)
        return next
    }
}

/// Monotonic generation guard preventing stale async QR pairing exchanges from overwriting newer saves.
@MainActor
public final class PairingOperationGate {
    private var generation: UInt64 = 0

    public init() {}

    public var currentToken: UInt64 { generation }

    @discardableResult
    public func begin() -> UInt64 {
        generation &+= 1
        return generation
    }

    public func isCurrent(_ token: UInt64) -> Bool {
        token == generation
    }
}
