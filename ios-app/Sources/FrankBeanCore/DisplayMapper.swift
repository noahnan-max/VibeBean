import Foundation

public enum DisplayTone: Sendable, Equatable {
    case neutral, progress, attention, recording, settled
}

public struct DisplayStatus: Sendable, Equatable {
    public let label: String
    public let tone: DisplayTone
    public let subtitle: String?
    public let isHiddenOnHome: Bool

    init(_ label: String, _ tone: DisplayTone = .neutral, subtitle: String? = nil, hidden: Bool = false) {
        self.label = label
        self.tone = tone
        self.subtitle = subtitle
        self.isHiddenOnHome = hidden
    }
}

public struct StageDisplay: Sendable, Equatable {
    public let audio: DisplayStatus?
    public let work: DisplayStatus?
    public let delivery: DisplayStatus?
    public let closure: DisplayStatus?
}

public struct ActionDescriptor: Sendable, Equatable {
    public let title: String
    public let confirmHint: String?
    public let isDestructive: Bool

    init(_ title: String, confirmHint: String? = nil, isDestructive: Bool = false) {
        self.title = title
        self.confirmHint = confirmHint
        self.isDestructive = isDestructive
    }
}

public enum DisplayMapper {
    private static let uncertain = DisplayStatus("状态暂未确认，点此核对", .attention)
    private static let expired = DisplayStatus("这条录音超时未发，需要你确认是否继续", .attention)
    private static let silence = DisplayStatus("未检测到语音", hidden: true)
    private static let received = DisplayStatus("录音已收到", .progress)
    private static let processing = DisplayStatus("Frank 正在处理", .progress)
    private static let cancelled = DisplayStatus("已取消")

    public static func action(_ kind: ItemActionKind) -> ActionDescriptor {
        switch kind {
        case .complete: .init("已办结", confirmHint: "可能联动关闭关联跟进与请示")
        case .ignore: .init("忽略", isDestructive: true)
        case .reopen, .resume: .init("恢复跟进")
        case .park: .init("暂缓")
        case .resolve: .init("标记已处理", confirmHint: "仅更新 Frank 待处理状态，不会自动给同事发消息")
        case .cancelEscalation: .init("取消请示", confirmHint: "仅关闭这条请示，不会自动通知同事", isDestructive: true)
        case .supplement: .init("补充说明", confirmHint: "补充后会重新推进，未执行的旧草稿会自动取消")
        case .cancelWork: .init("停止执行", isDestructive: true)
        case .retryWork: .init("重新尝试")
        case .openFeishu: .init("在飞书中打开")
        }
    }

    public static func mode(_ mode: BeanMode) -> String {
        mode == .command ? "交给 Frank" : "只做记录"
    }

    public static func command(_ row: BeanCommand) -> DisplayStatus {
        if row.issue == .pairingChanged { return .init("连接已更换", .attention, subtitle: "请核对这条录音") }
        if row.cancelPending { return .init("正在取消", .progress) }
        if row.issue == .cancelled { return cancelled }
        if row.issue == .conflict || row.issue == .invalidReceipt { return uncertain }
        if row.issue?.requiresStatusCheck == true { return .init("正在确认是否收到", .progress) }
        if let status = row.serverStatus {
            return voice(status, mode: row.mode, duration: row.durationMs, error: row.errorCode, reply: row.replyPreview)
        }
        switch row.state {
        case .disconnected: return .init("录音豆未连接", subtitle: "把录音豆靠近手机")
        case .connecting: return .init("正在连接录音豆", .progress)
        case .ready: return .init("录音豆已连接", .settled)
        case .recording:
            return .init(row.paused ? "已暂停" : "正在录音", row.paused ? .neutral : .recording, subtitle: mode(row.mode))
        case .waitingFileFinalized, .downloading, .verifying:
            return .init("正在取回录音", .progress)
        case .queued:
            if row.issue == .network { return .init("录音已保存在手机", subtitle: "联网后自动发") }
            return .init("准备发送录音", .progress)
        case .uploading: return .init("正在发送录音", .progress)
        case .serverAccepted: return received
        case .completed: return .init("录音处理完毕")
        case .needsReview, .failed:
            switch row.issue {
            case .interruptedRecording, .incomplete:
                return .init("录音未取完整", .attention, subtitle: "请靠近录音豆，再试一次")
            case .damagedAudio: return .init("录音无法播放", .attention, subtitle: "请核对原录音")
            case .tooLarge: return .init("这段录音太大，暂时无法发送", .attention)
            case .pairing: return .init("请重新连接 Frank", .attention, subtitle: "扫码连接 Frank")
            case .recorderMismatch: return .init("请确认是你的录音豆", .attention)
            case .network: return .init("录音暂未发出", .attention, subtitle: "联网后再试一次")
            default: return .init("录音需要核对", .attention, subtitle: "请查看录音详情")
            }
        }
    }

    public static func command(_ command: VoiceCommandSummary) -> DisplayStatus {
        voice(command.status, mode: command.mode, duration: command.durationMs, error: command.errorCode,
              reply: command.replyPreview)
    }

    private static func voice(_ status: ServerStatus, mode: BeanMode, duration: Int?,
                              error: String?, reply: String?) -> DisplayStatus {
        if status == .ignoredSilence || (duration.map { (1..<1500).contains($0) } == true) { return silence }
        if error == "DELIVERY_UNKNOWN" { return uncertain }
        switch status {
        case .queued: return received
        case .transcribing: return .init("正在听清你说的话", .progress)
        case .dispatching: return mode == .note ? .init("正在整理录音", .progress) : processing
        case .completed:
            if mode == .note {
                let hint = (duration ?? 0) > 180_000 ? "这段录音较长，已先帮你完整记下来，暂未交给 Frank" : "只做记录"
                return .init("录音已保存", subtitle: hint)
            }
            return reply?.isEmpty == false ? .init("已有回复", subtitle: "查看 Frank 的回复") : .init("录音已收到")
        case .failed: return .init("录音处理遇到问题", .attention, subtitle: "请查看录音详情")
        case .cancelled: return cancelled
        case .ignoredSilence: return silence
        case .expired: return expired
        case .confirmation: return .init("需要你亲手确认", .attention)
        }
    }

    public static func stages(_ stages: StatusStages) -> StageDisplay {
        let audio: DisplayStatus? = switch stages.audioState {
        case .none: nil
        case .recording: .init("正在录音", .recording)
        case .uploading: .init("正在发送录音", .progress)
        case .received: received
        case .failed: .init("录音暂未发出", .attention, subtitle: "请核对录音")
        case .expired: expired
        }
        let work: DisplayStatus? = switch stages.workState {
        case .none: nil
        case .queued: .init("Frank 已接手", .progress)
        case .running: processing
        case .ready: .init("结果已生成")
        case .waitingInput: .init("等你补充", .attention)
        case .failed: .init("处理遇到问题", .attention, subtitle: "请查看工作进展")
        case .cancelled: cancelled
        }
        let delivery: DisplayStatus? = switch stages.deliveryState {
        case .none, .quiet: nil
        case .sending: .init("正在同步到飞书", .progress)
        case .succeeded: .init("已同步到飞书")
        case .unknown: .init("送达结果核对中", .attention)
        case .failed: .init("未能送达飞书", .attention, subtitle: "请核对飞书消息")
        }
        let closure: DisplayStatus? = switch stages.closureState {
        case .none: nil
        case .tracking: .init("正在推进", .progress)
        case .waitingPeer: .init("等对方回复")
        case .needsDecision: .init("等你拍板", .attention)
        case .parked: .init("已暂缓")
        case .verifiedComplete: .init("已核验完成", .settled)
        case .ownerClosed: .init("你已办结", .settled)
        case .cancelled: cancelled
        case .ignored: .init("已忽略", hidden: true)
        }
        return StageDisplay(audio: audio, work: work, delivery: delivery, closure: closure)
    }

    // Never infer a business outcome from a bucket, free-form progress label or recording status.
    public static func item(_ item: UnifiedItem) -> DisplayStatus {
        let parts = stages(item.statusStages)
        if item.syncState != .synced {
            return .init("正在确认最新进展", .attention, subtitle: "请稍后查看")
        }
        let visible = [parts.delivery, parts.work, parts.audio].compactMap { $0 }
        let warning = visible.first { $0.tone == .attention }
        if let closure = parts.closure {
            let hint = warning?.label ?? (item.overdue ? "已逾期" : nil)
            return .init(closure.label, closure.tone, subtitle: hint, hidden: closure.isHiddenOnHome)
        }
        if let warning { return warning }
        if let delivery = parts.delivery {
            return .init(delivery.label, delivery.tone, subtitle: parts.work?.label)
        }
        return parts.work ?? parts.audio ?? .init("进展待更新")
    }

    public static func coverage(_ status: SourceStatus) -> String? {
        status.isComplete ? nil : "部分数据暂未同步 · 点此重试"
    }

    public static func updatedAt(_ cachedAt: Date, now: Date = Date()) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(cachedAt) / 60))
        if minutes == 0 { return "刚刚更新" }
        if minutes < 60 { return "更新于 \(minutes) 分钟前" }
        if minutes < 1440 { return "更新于 \(minutes / 60) 小时前" }
        return "更新于 \(minutes / 1440) 天前"
    }
}
