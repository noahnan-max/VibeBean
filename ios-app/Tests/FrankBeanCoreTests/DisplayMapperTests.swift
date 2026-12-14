import Foundation
import XCTest
@testable import FrankBeanCore

final class DisplayMapperTests: XCTestCase {
    private typealias F = V2Fixtures
    private let jargon = ["网关", "查回执", "重新拉取", "JSON", "dBm", "音频冲突", "静音已忽略", "转写中",
                          "DELIVERY_UNKNOWN", "指令", "普通录音", "D3200", "正在校验", "重传", "RSSI"]

    private func check(_ display: DisplayStatus, canClose: Bool = false,
                       file: StaticString = #filePath, line: UInt = #line) {
        let text = display.label + (display.subtitle ?? "")
        XCTAssertFalse(display.label.isEmpty, file: file, line: line)
        XCTAssertFalse(jargon.contains(where: text.contains), text, file: file, line: line)
        if !canClose {
            XCTAssertFalse(text.contains("已办结") || text.contains("已核验完成"), text, file: file, line: line)
        }
    }

    // Decode a persisted row so we can exercise all states without relaxing fileprivate setters.
    private func row(_ state: CommandState, server: ServerStatus? = nil, issue: BeanIssue? = nil,
                     paused: Bool = false, cancelling: Bool = false, mode: BeanMode = .command,
                     ms: Int = 2000, error: String? = nil) throws -> BeanCommand {
        var machine = CommandStateMachine()
        machine.handle(.started(fileId: 123), at: F.now)
        let data = try JSONEncoder().encode(XCTUnwrap(machine.recording))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["state"] = state.rawValue
        json["mode"] = mode.rawValue
        json["serverStatus"] = server?.rawValue
        json["issue"] = issue?.rawValue
        json["durationMs"] = ms
        json["paused"] = paused
        json["cancelPending"] = cancelling
        json["errorCode"] = error
        json["replyPreview"] = "网关 JSON 已办结"
        return try JSONDecoder().decode(BeanCommand.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testEveryLocalStateAndRecoveryHint() throws {
        let expected: [(CommandState, String)] = [
            (.disconnected, "录音豆未连接"), (.connecting, "正在连接录音豆"), (.ready, "录音豆已连接"),
            (.recording, "正在录音"), (.waitingFileFinalized, "正在取回录音"), (.downloading, "正在取回录音"),
            (.verifying, "正在取回录音"), (.queued, "准备发送录音"), (.uploading, "正在发送录音"),
            (.serverAccepted, "录音已收到"), (.completed, "录音处理完毕"), (.needsReview, "录音需要核对"),
            (.failed, "录音需要核对")
        ]
        for (state, label) in expected {
            let result = DisplayMapper.command(try row(state))
            XCTAssertEqual(result.label, label)
            check(result)
        }
        let issues: [BeanIssue] = [.invalidTransition, .interruptedRecording, .incomplete, .tooLarge, .damagedAudio,
                                  .network, .pairing, .conflict, .rejected, .invalidReceipt, .serverFailure, .cancelled,
                                  .pairingChanged, .nonceReplay, .deliveryInProgress, .recorderMismatch]
        for issue in issues { check(DisplayMapper.command(try row(.needsReview, issue: issue))) }
        XCTAssertEqual(DisplayMapper.command(try row(.recording, paused: true)).label, "已暂停")
        XCTAssertEqual(DisplayMapper.command(try row(.recording)).tone, .recording)
        XCTAssertEqual(DisplayMapper.command(try row(.recording, mode: .note)).subtitle, "只做记录")
        XCTAssertEqual(DisplayMapper.command(try row(.queued, issue: .network)).subtitle, "联网后自动发")
        XCTAssertEqual(DisplayMapper.command(try row(.uploading, cancelling: true)).label, "正在取消")
        XCTAssertEqual(DisplayMapper.command(try row(.needsReview, issue: .conflict)).label, "状态暂未确认，点此核对")
    }

    func testEveryServerStatusAndSilentOrLongRecording() throws {
        let expected: [(ServerStatus, String)] = [
            (.queued, "录音已收到"), (.transcribing, "正在听清你说的话"), (.dispatching, "Frank 正在处理"),
            (.completed, "已有回复"), (.failed, "录音处理遇到问题"), (.cancelled, "已取消"),
            (.ignoredSilence, "未检测到语音"), (.expired, "这条录音超时未发，需要你确认是否继续"),
            (.confirmation, "需要你亲手确认")
        ]
        for (status, label) in expected {
            let result = DisplayMapper.command(try row(status.state, server: status))
            XCTAssertEqual(result.label, label)
            XCTAssertEqual(result.isHiddenOnHome, status == .ignoredSilence)
            XCTAssertEqual(result, DisplayMapper.command(F.command(status: status)))
            check(result)
        }
        XCTAssertTrue(DisplayMapper.command(try row(.completed, server: .completed, ms: 1499)).isHiddenOnHome)
        XCTAssertFalse(DisplayMapper.command(try row(.completed, server: .completed, ms: 1500)).isHiddenOnHome)
        let long = DisplayMapper.command(try row(.completed, server: .completed, mode: .note, ms: 180001))
        XCTAssertEqual(long.label, "录音已保存")
        XCTAssertTrue(long.subtitle?.contains("暂未交给 Frank") == true)
        check(long)
        let uncertain = DisplayMapper.command(try row(.failed, server: .failed, error: "DELIVERY_UNKNOWN"))
        XCTAssertEqual(uncertain.label, "状态暂未确认，点此核对")
        check(uncertain)
    }

    func testAllFourStageCombinationsAreIndependentAndOnlyClosureCanSettle() {
        var count = 0
        for audio in StatusStages.AudioState.allCases {
            for work in StatusStages.WorkState.allCases {
                for delivery in StatusStages.DeliveryState.allCases {
                    for closure in StatusStages.ClosureState.allCases {
                        let stages = StatusStages(audioState: audio, workState: work, deliveryState: delivery,
                                                  closureState: closure)
                        let parts = DisplayMapper.stages(stages)
                        XCTAssertEqual(parts.audio, DisplayMapper.stages(.init(audioState: audio)).audio)
                        XCTAssertEqual(parts.work, DisplayMapper.stages(.init(workState: work)).work)
                        XCTAssertEqual(parts.delivery, DisplayMapper.stages(.init(deliveryState: delivery)).delivery)
                        XCTAssertEqual(parts.closure, DisplayMapper.stages(.init(closureState: closure)).closure)
                        for part in [parts.audio, parts.work, parts.delivery].compactMap({ $0 }) { check(part) }
                        let display = DisplayMapper.item(F.item(bucket: .completed, stages: stages))
                        let settled = closure == .verifiedComplete || closure == .ownerClosed
                        if let business = parts.closure { check(business, canClose: settled) }
                        check(display, canClose: settled)
                        XCTAssertEqual(display.tone == .settled, settled)
                        XCTAssertEqual(display.isHiddenOnHome, closure == .ignored)
                        if closure == .verifiedComplete { XCTAssertEqual(display.label, "已核验完成") }
                        if closure == .ownerClosed { XCTAssertEqual(display.label, "你已办结") }
                        count += 1
                    }
                }
            }
        }
        XCTAssertEqual(count, 2268)
    }

    func testIndependentDeliveryAndDecisionHintsAndUnconfirmedClosure() {
        let stages = StatusStages(audioState: .received, workState: .ready, deliveryState: .succeeded,
                                  closureState: .waitingPeer)
        let parts = DisplayMapper.stages(stages)
        XCTAssertEqual(parts.audio?.label, "录音已收到")
        XCTAssertEqual(parts.work?.label, "结果已生成")
        XCTAssertEqual(parts.delivery?.label, "已同步到飞书")
        XCTAssertEqual(parts.closure?.label, "等对方回复")
        let item = F.item(stages: .init(deliveryState: .unknown, closureState: .needsDecision))
        XCTAssertEqual(DisplayMapper.item(item).label, "等你拍板")
        XCTAssertEqual(DisplayMapper.item(item).subtitle, "送达结果核对中")
        XCTAssertNil(DisplayMapper.stages(.init(deliveryState: .quiet)).delivery)
        for state in [ItemSyncState.pendingSync, .unknown] {
            check(DisplayMapper.item(F.item(stages: .init(closureState: .ownerClosed), sync: state)))
        }
        for bucket in ItemBucket.allCases {
            let audioOnly = F.item(bucket: bucket, stages: .init(audioState: .received))
            XCTAssertEqual(DisplayMapper.item(audioOnly).label, "录音已收到")
        }
        XCTAssertNil(DisplayMapper.coverage(F.fresh))
        XCTAssertEqual(DisplayMapper.coverage(F.partial), "部分数据暂未同步 · 点此重试")
        XCTAssertEqual(DisplayMapper.updatedAt(F.now, now: F.now.addingTimeInterval(333)), "更新于 5 分钟前")
    }
}
