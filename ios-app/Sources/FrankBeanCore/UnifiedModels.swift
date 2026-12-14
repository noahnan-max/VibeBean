import Foundation

// Keep wire timestamps as ISO 8601 strings, including the bridge's millisecond precision.
public enum SourceFreshness: String, Codable, Sendable {
    case fresh, stale, unavailable, unauthorized
}

public struct SourceStatus: Codable, Sendable, Equatable {
    public let commitments: SourceFreshness
    public let works: SourceFreshness
    public let escalations: SourceFreshness
    public let approvals: SourceFreshness
    public let commands: SourceFreshness

    public init(commitments: SourceFreshness, works: SourceFreshness, escalations: SourceFreshness,
                approvals: SourceFreshness, commands: SourceFreshness) {
        self.commitments = commitments
        self.works = works
        self.escalations = escalations
        self.approvals = approvals
        self.commands = commands
    }

    // A partial source map (including {} on search) cannot establish absence.
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        func read(_ key: CodingKeys) throws -> SourceFreshness {
            try fields.decodeIfPresent(SourceFreshness.self, forKey: key) ?? .unavailable
        }
        try self.init(commitments: read(.commitments), works: read(.works), escalations: read(.escalations),
                      approvals: read(.approvals), commands: read(.commands))
    }

    public var isComplete: Bool {
        [commitments, works, escalations, approvals, commands].allSatisfy { $0 == .fresh }
    }

    public subscript(kind: ItemKind) -> SourceFreshness {
        switch kind {
        case .commitment: commitments
        case .work: works
        case .escalation: escalations
        case .approvalSummary: approvals
        case .voiceIntent: commands
        }
    }
}

public enum ItemBucket: String, Codable, Sendable, CaseIterable {
    case decision, active, waiting, parked, completed, ignored
}

public enum ItemKind: String, Codable, Sendable, CaseIterable {
    case commitment, work, escalation
    case voiceIntent = "voice_intent"
    case approvalSummary = "approval_summary"
}

public enum ItemOrigin: String, Codable, Sendable {
    case bean, appText = "app_text", feishu, agent, schedule, other
}

public enum NextActor: String, Codable, Sendable {
    case owner, frank, colleague, none
}

public enum ItemAuthority: String, Codable, Sendable {
    case frank, bridge, approvalReadonly = "approval_readonly"
}

public enum ItemSyncState: String, Codable, Sendable {
    case synced, pendingSync = "pending_sync", unknown
}

public struct StatusStages: Codable, Sendable, Equatable {
    public enum AudioState: String, Codable, Sendable, CaseIterable {
        case none, recording, uploading, received, failed, expired
    }
    public enum WorkState: String, Codable, Sendable, CaseIterable {
        case none, queued, running, ready, waitingInput = "waiting_input", failed, cancelled
    }
    public enum DeliveryState: String, Codable, Sendable, CaseIterable {
        case none, sending, succeeded, unknown, failed, quiet
    }
    public enum ClosureState: String, Codable, Sendable, CaseIterable {
        case none, tracking, waitingPeer = "waiting_peer", needsDecision = "needs_decision", parked
        case verifiedComplete = "verified_complete", ownerClosed = "owner_closed", cancelled, ignored
    }

    public var audioState: AudioState
    public var workState: WorkState
    public var deliveryState: DeliveryState
    public var closureState: ClosureState

    public init(audioState: AudioState = .none, workState: WorkState = .none,
                deliveryState: DeliveryState = .none, closureState: ClosureState = .none) {
        self.audioState = audioState
        self.workState = workState
        self.deliveryState = deliveryState
        self.closureState = closureState
    }
}

public struct ItemVersions: Codable, Sendable, Equatable {
    public let businessVersion: Int?
    public let trackingVersion: Int?
    public let contentVersion: Int?
    public let viewRevision: String

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(businessVersion, forKey: .businessVersion)
        try fields.encode(trackingVersion, forKey: .trackingVersion)
        try fields.encode(contentVersion, forKey: .contentVersion)
        try fields.encode(viewRevision, forKey: .viewRevision)
    }
}

public struct UnifiedItem: Codable, Sendable, Equatable {
    public let itemRef: String
    public let kind: ItemKind
    public let bucket: ItemBucket
    public let title: String
    public let summary: String?
    public let origin: ItemOrigin
    public let nextActor: NextActor
    public let counterparty: String?
    public let dueText: String?
    public let overdue: Bool
    public let needsAttention: Bool
    public let statusStages: StatusStages
    public let progressStage: Int
    public let progressLabel: String
    public let versions: ItemVersions
    public let allowedActions: [String]
    public let linkedCommandIds: [String]
    public let authority: ItemAuthority
    public let syncState: ItemSyncState
    public let updatedAt: String

    // Local provenance of a write response. A late response may have the same itemRef
    // as a different gateway. Never read this binding from JSON or persist it per row.
    var responseGatewayKey: String?

    private enum CodingKeys: String, CodingKey {
        case itemRef, kind, bucket, title, summary, origin, nextActor, counterparty, dueText, overdue
        case needsAttention, statusStages, progressStage, progressLabel, versions, allowedActions
        case linkedCommandIds, authority, syncState, updatedAt
    }

    // Equality describes the projection, including after a cache round trip.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.itemRef == rhs.itemRef && lhs.kind == rhs.kind && lhs.bucket == rhs.bucket &&
        lhs.title == rhs.title && lhs.summary == rhs.summary && lhs.origin == rhs.origin &&
        lhs.nextActor == rhs.nextActor && lhs.counterparty == rhs.counterparty && lhs.dueText == rhs.dueText &&
        lhs.overdue == rhs.overdue && lhs.needsAttention == rhs.needsAttention && lhs.statusStages == rhs.statusStages &&
        lhs.progressStage == rhs.progressStage && lhs.progressLabel == rhs.progressLabel && lhs.versions == rhs.versions &&
        lhs.allowedActions == rhs.allowedActions && lhs.linkedCommandIds == rhs.linkedCommandIds &&
        lhs.authority == rhs.authority && lhs.syncState == rhs.syncState && lhs.updatedAt == rhs.updatedAt
    }
}

public struct VoiceCommandSummary: Codable, Sendable, Equatable {
    public let commandId: String
    public let mode: BeanMode
    public let status: ServerStatus
    public let riskLevel: String?
    public let durationMs: Int
    public let recordedAt: String
    public let createdAt: String
    public let updatedAt: String
    public let transcriptPreview: String?
    public internal(set) var transcriptFull: String?
    public let replyPreview: String?
    public let errorCode: String?
    public let audioAvailable: Bool
    public let linkedItemRefs: [String]

    // List entries explicitly carry a null transcriptFull. Only a detail can supply its value.
    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(commandId, forKey: .commandId)
        try fields.encode(mode, forKey: .mode)
        try fields.encode(status, forKey: .status)
        try fields.encode(riskLevel, forKey: .riskLevel)
        try fields.encode(durationMs, forKey: .durationMs)
        try fields.encode(recordedAt, forKey: .recordedAt)
        try fields.encode(createdAt, forKey: .createdAt)
        try fields.encode(updatedAt, forKey: .updatedAt)
        try fields.encode(transcriptPreview, forKey: .transcriptPreview)
        try fields.encode(transcriptFull, forKey: .transcriptFull)
        try fields.encode(replyPreview, forKey: .replyPreview)
        try fields.encode(errorCode, forKey: .errorCode)
        try fields.encode(audioAvailable, forKey: .audioAvailable)
        try fields.encode(linkedItemRefs, forKey: .linkedItemRefs)
    }
}

public struct HomeCounts: Codable, Sendable, Equatable {
    public let decision: Int?
    public let active: Int?
    public let waiting: Int?
    public let parked: Int?
    public let completed: Int?
    public let needsCheckCommands: Int?

    // Preserve explicit nulls in offline JSON. Missing counts are never zero.
    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(decision, forKey: .decision)
        try fields.encode(active, forKey: .active)
        try fields.encode(waiting, forKey: .waiting)
        try fields.encode(parked, forKey: .parked)
        try fields.encode(completed, forKey: .completed)
        try fields.encode(needsCheckCommands, forKey: .needsCheckCommands)
    }
}

public struct ApprovalSummaryItem: Codable, Sendable, Equatable, Identifiable {
    public var id: String { itemRef ?? title }
    public let title: String
    public let itemRef: String?
    public let updatedAt: String?

    public init(title: String, itemRef: String? = nil, updatedAt: String? = nil) {
        self.title = title
        self.itemRef = itemRef
        self.updatedAt = updatedAt
    }
}

public struct ApprovalSummary: Codable, Sendable, Equatable {
    public let available: Bool
    public let pendingCount: Int?
    public let todayAutoCount: Int?
    public internal(set) var items: [ApprovalSummaryItem]

    public init(available: Bool, pendingCount: Int?, todayAutoCount: Int?, items: [ApprovalSummaryItem]) {
        self.available = available
        self.pendingCount = pendingCount
        self.todayAutoCount = todayAutoCount
        self.items = items
    }
}

public struct HomeSnapshot: Codable, Sendable, Equatable {
    public let ok: Bool
    public let checkedAt: String
    public let cursor: String
    public internal(set) var counts: HomeCounts
    public internal(set) var recentCommands: [VoiceCommandSummary]
    public internal(set) var decisionItems: [UnifiedItem]
    public internal(set) var activeItems: [UnifiedItem]
    public internal(set) var approvalSummary: ApprovalSummary
    public internal(set) var sourceStatus: SourceStatus
    public let warnings: [String]
}

public enum SyncCollection: String, Codable, Sendable {
    case items, commands
}

public struct SyncRequest: Codable, Sendable, Equatable {
    public let cursor: String
    public let limit: Int
    public let collections: [SyncCollection]

    public init(cursor: String = "0", limit: Int = 100, collections: [SyncCollection] = [.items, .commands]) {
        self.cursor = cursor
        self.limit = limit
        self.collections = collections
    }
}

public struct SyncChange: Codable, Sendable, Equatable {
    public enum EventType: String, Codable, Sendable {
        case upsert, remove

        public init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer().decode(String.self)
            switch value {
            case "upsert": self = .upsert
            case "remove", "delete": self = .remove
            default:
                throw DecodingError.dataCorruptedError(
                    in: try decoder.singleValueContainer(),
                    debugDescription: "Unknown SyncChange.EventType: \(value)"
                )
            }
        }
    }

    public let seq: Int64
    public let collection: SyncCollection
    public let ref: String
    public let eventType: EventType
    public let item: UnifiedItem?
    public let command: VoiceCommandSummary?
}

extension SyncChange {
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        seq = try fields.decode(Int64.self, forKey: .seq)
        collection = try fields.decode(SyncCollection.self, forKey: .collection)
        ref = try fields.decode(String.self, forKey: .ref)
        eventType = try fields.decode(EventType.self, forKey: .eventType)
        switch collection {
        case .items:
            item = try fields.decodeIfPresent(UnifiedItem.self, forKey: .item)
            command = nil
        case .commands:
            // The frozen change example uses "item". Accept a named command payload as well.
            item = nil
            command = try fields.decodeIfPresent(VoiceCommandSummary.self, forKey: .command)
                ?? fields.decodeIfPresent(VoiceCommandSummary.self, forKey: .item)
        }
    }
}

public struct SyncResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let nextCursor: String
    public let cursorResetRequired: Bool
    public let hasMore: Bool
    public let changes: [SyncChange]
    public let removedRefs: [String]
    public let sourceStatus: SourceStatus
    public let checkedAt: String
}

public struct ItemSearchRequest: Codable, Sendable, Equatable {
    public enum Origin: String, Codable, Sendable { case all, bean, feishu, agent, other }

    public let bucket: String
    public let origin: Origin
    public let query: String
    public let limit: Int
    public let offset: Int

    public init(bucket: ItemBucket? = nil, origin: Origin = .all, query: String = "",
                limit: Int = 50, offset: Int = 0) {
        self.bucket = bucket?.rawValue ?? "all"
        self.origin = origin
        self.query = query
        self.limit = limit
        self.offset = offset
    }
}

public struct ItemSearchResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let items: [UnifiedItem]
    public let total: Int?
    public let hasMore: Bool
    public let sourceStatus: SourceStatus
    public let checkedAt: String
}

public struct ItemMilestone: Codable, Sendable, Equatable {
    public let id: String
    public let at: String?
    public let actor: String
    public let badge: String
    public let title: String
    public let detail: String?
    public let state: String
}

// The P1 contract only shows null for the two optional detail links. Keep their
// JSON lossless without guessing fields or allowing untyped Any into the cache.
public enum DetailValue: Codable, Sendable, Equatable {
    case text(String), number(Decimal), bool(Bool), object([String: DetailValue]), array([DetailValue]), null

    // Keep the P1 link lossless. A fractional number or a numeric string is not a version.
    public var contentVersion: Int? {
        guard case .object(let fields) = self, case .number(let number) = fields["contentVersion"]
        else { return nil }
        return Int(NSDecimalNumber(decimal: number).stringValue)
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let text = try? value.decode(String.self) { self = .text(text) }
        else if let bool = try? value.decode(Bool.self) { self = .bool(bool) }
        else if let number = try? value.decode(Decimal.self) { self = .number(number) }
        else if let array = try? value.decode([DetailValue].self) { self = .array(array) }
        else { self = .object(try value.decode([String: DetailValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
        var box = encoder.singleValueContainer()
        switch self {
        case .text(let value): try box.encode(value)
        case .number(let value): try box.encode(value)
        case .bool(let value): try box.encode(value)
        case .object(let value): try box.encode(value)
        case .array(let value): try box.encode(value)
        case .null: try box.encodeNil()
        }
    }
}

public struct ItemDetailResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let item: UnifiedItem
    public let goal: String?
    public let latestReply: String?
    public let milestones: [ItemMilestone]
    public let linkedCommands: [VoiceCommandSummary]
    public let linkedEscalation: DetailValue?
    public let linkedWorkId: String?
    public let linkedWorkVersion: Int?
    public let peerFollowup: DetailValue?
    public let warnings: [String]
}

public enum ItemActionKind: String, Codable, Sendable, CaseIterable {
    case complete, ignore, reopen, park, resume, resolve
    case cancelEscalation = "cancel_escalation"
    case supplement
    case cancelWork = "cancel_work"
    case retryWork = "retry_work"
    case openFeishu = "open_feishu"

    public var isMutation: Bool { self != .openFeishu }
}

public struct ItemActionRequest: Codable, Sendable, Equatable {
    public let action: ItemActionKind
    public let idempotencyKey: String
    public let expectedVersion: Int?
    public let expectedTrackingVersion: Int?
    public let expectedContentVersion: Int?
    public let note: String?
    public let text: String?
    public let reason: String?
    public let sourceCommandId: String?

    public init(action: ItemActionKind, idempotencyKey: String, expectedVersion: Int? = nil,
                expectedTrackingVersion: Int? = nil, expectedContentVersion: Int? = nil,
                note: String? = nil, text: String? = nil, reason: String? = nil, sourceCommandId: String? = nil) {
        self.action = action
        self.idempotencyKey = idempotencyKey
        self.expectedVersion = expectedVersion
        self.expectedTrackingVersion = expectedTrackingVersion
        self.expectedContentVersion = expectedContentVersion
        self.note = note
        self.text = text
        self.reason = reason
        self.sourceCommandId = sourceCommandId
    }

    // Both the factory and the transport enforce the same target and version column.
    // Only the factory can select the actual value from a trusted item/detail pair.
    private enum Lock { case business, tracking, content, linkedWork }

    private static func lock(_ action: ItemActionKind, for ref: String, kind: ItemKind? = nil) throws -> Lock {
        let parts = ref.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[1].isEmpty else { throw BeanIssue.invalidTransition }
        let target: ItemKind
        switch parts[0] {
        case "cm": target = .commitment
        case "wk": target = .work
        case "esc": target = .escalation
        default: throw BeanIssue.invalidTransition
        }
        guard kind == nil || kind == target else { throw BeanIssue.invalidTransition }
        switch (target, action) {
        case (.commitment, .complete), (.commitment, .ignore), (.commitment, .reopen),
             (.work, .cancelWork), (.work, .retryWork), (.work, .supplement): return .business
        case (.commitment, .park), (.commitment, .resume): return .tracking
        case (.escalation, .resolve), (.escalation, .cancelEscalation): return .content
        case (.commitment, .supplement): return .linkedWork
        default: throw BeanIssue.invalidTransition
        }
    }

    public static func forItem(_ item: UnifiedItem, detail: ItemDetailResponse?, action: ItemActionKind,
                               idempotencyKey: String, note: String? = nil, text: String? = nil,
                               reason: String? = nil, sourceCommandId: String? = nil) throws -> ItemActionRequest {
        guard item.authority != .approvalReadonly,
              !(action == .retryWork && item.statusStages.deliveryState == .unknown),
              detail.map({ $0.ok && $0.item.itemRef == item.itemRef }) ?? true
        else { throw BeanIssue.invalidTransition }
        let lock = try Self.lock(action, for: item.itemRef, kind: item.kind)
        var version: Int?
        var tracking: Int?
        var content: Int?
        switch lock {
        case .business: version = item.versions.businessVersion
        case .tracking: tracking = item.versions.trackingVersion
        case .content: content = item.versions.contentVersion ?? detail?.linkedEscalation?.contentVersion
        case .linkedWork:
            guard let detail, let id = detail.linkedWorkId, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw BeanIssue.invalidTransition }
            version = detail.linkedWorkVersion
        }
        let request = Self(action: action, idempotencyKey: idempotencyKey, expectedVersion: version,
                           expectedTrackingVersion: tracking, expectedContentVersion: content, note: note,
                           text: text, reason: reason, sourceCommandId: sourceCommandId)
        try request.validate(lock)
        return request
    }

    func validate(for ref: String) throws {
        try validate(Self.lock(action, for: ref))
    }

    private func validate(_ lock: Lock) throws {
        guard (expectedVersion != nil) == (lock == .business || lock == .linkedWork),
              (expectedTrackingVersion != nil) == (lock == .tracking),
              (expectedContentVersion != nil) == (lock == .content)
        else { throw BeanIssue.invalidTransition }
        try V2WriteValidation.key(idempotencyKey)
        guard (note?.count ?? 0) <= 400, (reason?.count ?? 0) <= 200 else { throw BeanIssue.tooLarge }
        if action == .supplement {
            guard let text else { throw BeanIssue.invalidTransition }
            try V2WriteValidation.text(text)
            if let sourceCommandId, UUID(uuidString: sourceCommandId) == nil { throw BeanIssue.invalidTransition }
        } else if text != nil || sourceCommandId != nil {
            throw BeanIssue.invalidTransition
        }
    }
}

enum V2WriteValidation {
    static func key(_ value: String) throws {
        guard value.wholeMatch(of: /[A-Za-z0-9_-]{8,100}/) != nil else { throw BeanIssue.invalidTransition }
    }

    static func text(_ value: String) throws {
        guard value.count <= 2000 else { throw BeanIssue.tooLarge }
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw BeanIssue.invalidTransition }
    }
}

public struct ItemActionResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let duplicate: Bool
    public let action: ItemActionKind
    public let itemRef: String
    public internal(set) var item: UnifiedItem?
    public let undoAction: ItemActionKind?
    public let message: String
}

public enum QuickDispatchMode: String, Codable, Sendable, CaseIterable {
    case auto, query, todo
}

public enum QuickDispatchOutcome: String, Codable, Sendable, Equatable {
    case answered
    case candidateCardSent = "candidate_card_sent"
    case needsConfirmation = "needs_confirmation"
    case dryRun = "dry_run"
}

public struct QuickDispatchRequest: Codable, Sendable, Equatable {
    public let text: String
    public let mode: QuickDispatchMode
    public let dueDate: String?
    public let idempotencyKey: String

    public init(text: String, mode: QuickDispatchMode = .auto, dueDate: String? = nil, idempotencyKey: String) {
        self.text = text
        self.mode = mode
        self.dueDate = dueDate
        self.idempotencyKey = idempotencyKey
    }
}

public struct PromoteCommandRequest: Codable, Sendable, Equatable {
    public let mode: QuickDispatchMode
    public let dueDate: String?
    public let idempotencyKey: String

    public init(mode: QuickDispatchMode = .auto, dueDate: String? = nil, idempotencyKey: String) {
        self.mode = mode
        self.dueDate = dueDate
        self.idempotencyKey = idempotencyKey
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(mode, forKey: .mode)
        try fields.encode(dueDate, forKey: .dueDate)
        try fields.encode(idempotencyKey, forKey: .idempotencyKey)
    }
}

public struct QuickDispatchResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let duplicate: Bool
    public let outcome: QuickDispatchOutcome
    public let riskLevel: String
    public let reply: String?
    public let finalizationId: String?
    public let reviewPackageId: String?
    public let publishStatus: String?
    public let sourceCommandId: String?
    public let message: String
}

public struct ActionConflictPayload: Codable, Sendable, Equatable {
    public let ok: Bool
    public let error: String
    public let upstreamCode: String?
    public let item: UnifiedItem?
}

extension ActionConflictPayload {
    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        // HTTP 409 already establishes failure for an error-only envelope.
        ok = try fields.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        error = try fields.decode(String.self, forKey: .error)
        upstreamCode = try fields.decodeIfPresent(String.self, forKey: .upstreamCode)
        item = try fields.decodeIfPresent(UnifiedItem.self, forKey: .item)
    }
}

public struct CommandSearchRequest: Codable, Sendable, Equatable {
    public enum Filter: String, Codable, Sendable {
        case all, needsCheck = "needs_check", active, completed
    }

    public let mode: String
    public let filter: Filter
    public let query: String
    public let limit: Int
    public let offset: Int

    public init(mode: BeanMode? = nil, filter: Filter = .all, query: String = "",
                limit: Int = 50, offset: Int = 0) {
        self.mode = mode?.rawValue ?? "all"
        self.filter = filter
        self.query = query
        self.limit = limit
        self.offset = offset
    }
}

public struct CommandSearchResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let commands: [VoiceCommandSummary]
    public let total: Int?
    public let hasMore: Bool
}

public struct CommandDetailResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let command: VoiceCommandSummary
    public let linkedItems: [UnifiedItem]
}

public struct CapabilitiesResponse: Codable, Sendable, Equatable {
    public struct Features: Codable, Sendable, Equatable {
        public let unifiedRead: Bool
        public let taskActions: Bool
        public let quickDispatch: Bool
        public let desktopFeed: Bool
        public let feishuMinutes: Bool

        public init(unifiedRead: Bool, taskActions: Bool, quickDispatch: Bool, desktopFeed: Bool,
                    feishuMinutes: Bool = false) {
            self.unifiedRead = unifiedRead
            self.taskActions = taskActions
            self.quickDispatch = quickDispatch
            self.desktopFeed = desktopFeed
            self.feishuMinutes = feishuMinutes
        }

        public init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            unifiedRead = try fields.decode(Bool.self, forKey: .unifiedRead)
            taskActions = try fields.decode(Bool.self, forKey: .taskActions)
            quickDispatch = try fields.decode(Bool.self, forKey: .quickDispatch)
            desktopFeed = try fields.decode(Bool.self, forKey: .desktopFeed)
            feishuMinutes = try fields.decodeIfPresent(Bool.self, forKey: .feishuMinutes) ?? false
        }
    }

    public let ok: Bool
    public let service: String
    public let apiVersion: String
    public let adapter: String
    public let deviceId: String
    public let scopes: [String]
    public let features: Features
    public let serverTime: String
}

public struct PairingExchangeRequest: Codable, Sendable, Equatable {
    public let ticket: String
    public let deviceName: String

    public init(ticket: String, deviceName: String) {
        self.ticket = ticket
        self.deviceName = deviceName
    }
}

public struct PairingExchangeResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let deviceId: String
    public let deviceSecret: String
    public let scopes: [String]
    public let issuedAt: String

    public func pairing(address: String) throws -> Pairing {
        guard ok else { throw BeanIssue.invalidReceipt }
        return try Pairing(address: address, deviceId: deviceId, deviceSecret: deviceSecret)
    }
}
