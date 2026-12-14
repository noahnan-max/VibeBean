import Foundation
import XCTest
@testable import FrankBeanCore

extension XCTestCase {
    func cacheTestDirectory() -> URL {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: ".v2-test-" + UUID().uuidString, directoryHint: .isDirectory)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        }
        return root
    }
}

enum V2Fixtures {
    static let secret = String(repeating: "0123456789abcdef", count: 4)
    static let address = "https://bridge.example/bean"
    static let device = "iphone-noah-15"
    static let key = address + "|" + device
    static let now = Date(timeIntervalSince1970: 1_797_220_000)
    static let id = "550e8400-e29b-41d4-a716-446655440000"
    static let ref = "cm:commitment_0123456789abcdef0123456789abcdef"
    static let fresh = SourceStatus(commitments: .fresh, works: .fresh, escalations: .fresh,
                                    approvals: .fresh, commands: .fresh)
    static let partial = SourceStatus(commitments: .unavailable, works: .fresh, escalations: .fresh,
                                      approvals: .fresh, commands: .fresh)

    static func time(_ date: Date = now) -> String {
        date.ISO8601Format(.init(includingFractionalSeconds: true))
    }

    static func item(_ ref: String = ref, kind: ItemKind = .commitment, bucket: ItemBucket = .active,
                     title: String = "交付日期", stages: StatusStages = StatusStages(),
                     at date: Date = now, sync: ItemSyncState = .synced) -> UnifiedItem {
        UnifiedItem(itemRef: ref, kind: kind, bucket: bucket, title: title,
                    summary: "等回复", origin: .bean, nextActor: .frank, counterparty: nil,
                    dueText: nil, overdue: false, needsAttention: false, statusStages: stages,
                    progressStage: 1, progressLabel: "网关 JSON 已办结",
                    versions: .init(businessVersion: 12, trackingVersion: 4, contentVersion: nil, viewRevision: "rev"),
                    allowedActions: ["open_feishu"], linkedCommandIds: [id], authority: .frank,
                    syncState: sync, updatedAt: time(date))
    }

    static func command(_ id: String = id, status: ServerStatus = .completed, at date: Date = now,
                        full: String? = nil) -> VoiceCommandSummary {
        VoiceCommandSummary(commandId: id, mode: .command, status: status, riskLevel: "R1", durationMs: 8420,
                            recordedAt: time(date), createdAt: time(date), updatedAt: time(date),
                            transcriptPreview: "帮我核对日期", transcriptFull: full, replyPreview: "收到",
                            errorCode: nil, audioAvailable: true, linkedItemRefs: [ref])
    }

    static func home(items: [UnifiedItem] = [], commands: [VoiceCommandSummary] = [],
                     status: SourceStatus = fresh, at date: Date = now) -> HomeSnapshot {
        HomeSnapshot(ok: true, checkedAt: time(date), cursor: "1042",
                     counts: HomeCounts(decision: 0, active: items.count, waiting: 0, parked: 0,
                                        completed: 0, needsCheckCommands: 0),
                     recentCommands: commands, decisionItems: [], activeItems: items,
                     approvalSummary: ApprovalSummary(available: true, pendingCount: 1, todayAutoCount: 2, items: []),
                     sourceStatus: status, warnings: [])
    }
}
