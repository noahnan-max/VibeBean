import FrankBeanCore
import SwiftUI
import UIKit

struct CaptureModePicker: View {
    let vm: WorkspaceViewModel
    @State private var confirming = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var routing: BeanRoutingState { vm.bean.minutesStore.routing }
    private var unavailable: Bool {
        routing.destination == .feishuMinutes && vm.capabilities?.features.feishuMinutes == false
    }

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 4) {
                ForEach(CaptureDestination.allCases, id: \.self) { destination in
                    let selected = routing.destination == destination
                    Button {
                        guard !selected else { return }
                        VibeFeedback.mediumImpact()
                        if destination == .feishuMinutes && !routing.minutesConsentAccepted {
                            confirming = true
                        } else { select(destination) }
                    } label: {
                        Text(destination == .frankAI ? "⚡ 控 AI" : "🎙️ 飞书妙记")
                            .font(VibeType.itemTitle)
                            .foregroundStyle(selected ? VibeColor.card : VibeColor.inkSecondary)
                            .frame(maxWidth: .infinity, minHeight: VibeSpace.minTapTarget)
                            .background(Capsule().fill(selected ? VibeColor.ink : Color.clear))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(4)
            .background(Capsule().fill(VibeColor.card).overlay(Capsule().strokeBorder(VibeColor.hairline)))
            .animation(reduceMotion ? nil : VibeMotion.snappy, value: routing.destination)
            Text(hint)
                .font(VibeType.caption)
                .foregroundStyle(unavailable ? VibeColor.decisionInk : VibeColor.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .alert("开启飞书妙记？", isPresented: $confirming) {
            Button("取消", role: .cancel) {}
            Button("同意并切换") { select(.feishuMinutes, accepting: true) }
        } message: {
            Text("录音将不限时长自动上传至你的个人飞书云盘并生成飞书妙记（超 5.5 小时自动无损分段）。仅对切换后新开的录音生效。")
        }
    }

    private var hint: String {
        if unavailable { return "当前 Mac mini 后端尚未开启飞书妙记通道" }
        if routing.destination == .feishuMinutes { return "不限时录音，停录后自动生成飞书妙记" }
        return vm.bean.store.machine.mode == .note ? "只做本地记录，保留转写文字" : "短指令交给 Frank，超过 3 分钟只做本地记录"
    }

    private func select(_ mode: CaptureDestination, accepting: Bool = false) {
        do {
            try vm.bean.minutesStore.setDestination(mode, acceptingConsent: accepting)
            vm.bean.routingChanged()
            if vm.bean.isRecording { vm.showBanner("当前录音仍按原模式完成，新模式将在下一段录音生效") }
        } catch { vm.showBanner("切换未保存，请检查手机存储空间后重试") }
    }
}

struct BLEHandoverCard: View {
    let bean: BeanBLEManager
    var showSettings = false
    @Environment(\.openURL) private var openURL
    @State private var counting = false
    @State private var count: Int?
    @State private var confirming = false
    @State private var errorText: String?

    var body: some View {
        VibeSurfaceCard(accentBorder: bean.released ? VibeColor.decisionInk.opacity(0.55) : nil) {
            VStack(alignment: .leading, spacing: 10) {
                if bean.released {
                    Label("蓝牙已临时让给官方飞书 App", systemImage: "pause.circle")
                        .font(VibeType.itemTitle)
                        .foregroundStyle(VibeColor.decisionInk)
                    Text("请先断开官方 App 与录音豆的连接，再恢复接管。")
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.inkSecondary)
                    Button {
                        VibeFeedback.mediumImpact()
                        report(bean.reclaimBLEFromOfficialApp())
                    } label: {
                        Text("恢复 VibeBean 接管")
                            .font(VibeType.itemTitle)
                            .foregroundStyle(VibeColor.card)
                            .frame(maxWidth: .infinity, minHeight: VibeSpace.minTapTarget)
                            .background(RoundedRectangle(cornerRadius: 11).fill(VibeColor.ink))
                    }
                    .buttonStyle(.plain)
                    if showSettings, let url = URL(string: UIApplication.openSettingsURLString) {
                        Button("打开系统设置") { openURL(url) }
                            .font(VibeType.caption).foregroundStyle(VibeColor.cobalt)
                            .frame(minHeight: VibeSpace.compactButtonHeight)
                    }
                } else {
                    Text("蓝牙使用权（官方 App 切换）").font(VibeType.itemTitle).foregroundStyle(VibeColor.ink)
                    Text(bean.isRecording ? "请先停止当前录音再释放蓝牙" : "让出后将暂停自动连接，已取回的录音仍会继续处理。")
                        .font(VibeType.caption).foregroundStyle(VibeColor.inkSecondary)
                    Button {
                        counting = true
                        VibeFeedback.lightImpact()
                        Task {
                            count = await bean.fetchBeanFileCount()
                            counting = false
                            confirming = !bean.isRecording && !bean.released
                        }
                    } label: {
                        Text(counting ? "正在查看离线录音…" : "临时释放蓝牙给官方 App")
                            .font(VibeType.body)
                            .frame(maxWidth: .infinity, minHeight: VibeSpace.minTapTarget)
                            .background(RoundedRectangle(cornerRadius: 11).fill(VibeColor.subtle))
                    }
                    .foregroundStyle(bean.isRecording ? VibeColor.inkTertiary : VibeColor.ink)
                    .buttonStyle(.plain)
                    .disabled(counting || bean.isRecording)
                }
                if let errorText { Text(errorText).font(VibeType.caption).foregroundStyle(VibeColor.recordingInk) }
            }
        }
        .alert("临时释放蓝牙？", isPresented: $confirming) {
            Button("保留接管", role: .cancel) {}
            Button("确认释放", role: .destructive) {
                VibeFeedback.warning()
                report(bean.releaseBLEToOfficialApp())
            }
        } message: {
            let prefix = count.map { "录音豆中当前留存 \($0) 条离线录音" } ?? "暂时无法确认录音豆里有多少条离线录音"
            Text(prefix + "，官方 App 连接后可能会自动同步至飞书妙记，包括原本只想留在本地的录音。")
        }
    }

    private func report(_ result: Result<Void, BLEHandoverError>) {
        if case .failure(let error) = result { errorText = error.errorDescription }
        else { errorText = nil }
    }
}

enum RecordingTime {
    static func format(_ seconds: Int, includeHours: Bool = false) -> String {
        if includeHours || seconds >= 3600 {
            return String(format: "%02d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

struct MinutesRecordingCard: View {
    let vm: WorkspaceViewModel
    let row: MinutesRecording
    @State private var confirmingCancel = false
    private var isolated: Bool {
        row.issue == .pairingChanged || row.boundGatewayKey.map { $0 != vm.currentGatewayKey } == true
    }
    private var downloading: Bool { [.waitingFileFinalized, .downloading].contains(row.state) }

    var body: some View {
        VibeSurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    VibeBadge(text: "飞书妙记", style: .cobalt)
                    Text(row.recordedAt, format: .dateTime.month().day().hour().minute())
                        .font(VibeType.caption).foregroundStyle(VibeColor.inkSecondary)
                    Spacer(minLength: 0)
                    if let duration = row.durationMs {
                        Text(RecordingTime.format(duration / 1000))
                            .monospacedDigit().font(VibeType.caption).foregroundStyle(VibeColor.ink)
                    }
                }
                if isolated {
                    Text("已更换服务，这段录音已隔离。").foregroundStyle(VibeColor.decisionInk)
                } else {
                    HStack {
                        Text(status).font(VibeType.itemTitle).foregroundStyle(VibeColor.ink)
                        Spacer(minLength: 4)
                        if row.audioSha256 != nil {
                            Label("\(row.marksMs.count) 个重点", systemImage: "bookmark")
                                .font(VibeType.caption).foregroundStyle(VibeColor.inkSecondary)
                        }
                    }
                    if !row.cancelPending { progress }
                    if let detail {
                        Text(detail).font(VibeType.caption).foregroundStyle(VibeColor.decisionInk)
                    }
                    if !row.segments.isEmpty { segments }
                    if row.canCancel || row.canRetry {
                        HStack(spacing: 20) {
                            if row.canRetry {
                                Button("重试") {
                                    VibeFeedback.mediumImpact()
                                    vm.bean.retryMinutes(row.id)
                                }.foregroundStyle(VibeColor.cobalt)
                            }
                            if row.canCancel {
                                Button("取消") { confirmingCancel = true }.foregroundStyle(VibeColor.inkSecondary)
                            }
                        }
                        .font(VibeType.caption).buttonStyle(.plain)
                        .frame(minHeight: VibeSpace.compactButtonHeight)
                    }
                }
            }
        }
        .privacySensitive()
        .alert("取消这条飞书妙记？", isPresented: $confirmingCancel) {
            Button("保留", role: .cancel) {}
            Button("确认取消", role: .destructive) {
                VibeFeedback.warning()
                vm.bean.cancelMinutes(row.id)
            }
        } message: {
            Text("会清除手机上的临时音频。录音豆原件保留，已经生成的云盘文件或妙记不会被删除。")
        }
    }

    @ViewBuilder private var progress: some View {
        if downloading || row.state == .uploading || row.state == .queued {
            let fraction = downloading ? row.downloadFraction : row.uploadFraction
            HStack(spacing: 12) {
                ProgressView(value: fraction).tint(VibeColor.cobalt)
                Text(fraction, format: .percent.precision(.fractionLength(0)))
                    .font(VibeType.caption).monospacedDigit().foregroundStyle(VibeColor.inkSecondary)
            }
        } else if row.state == .serverProcessing || row.state == .verifying {
            if row.segmentCount > 0 {
                ProgressView(value: Double(row.readySegmentURLs.count), total: Double(row.segmentCount))
                    .tint(VibeColor.cobalt)
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(row.state == .verifying ? "正在检查音频是否完整" : "生成后可以在这里直接打开")
                        .font(VibeType.caption).foregroundStyle(VibeColor.inkSecondary)
                }
            }
        }
    }

    private var segments: some View {
        ForEach(row.segments, id: \.partNo) { segment in
            let single = row.segmentCount == 1
            let label = single ? "打开飞书妙记" : "第 \(segment.partNo) 段"
            if let url = segment.url {
                Link(destination: url) {
                    HStack {
                        Label(label, systemImage: "arrow.up.right.square")
                        Spacer()
                        if !single { Text(RecordingTime.format(segment.durationMs / 1000)).monospacedDigit() }
                    }
                    .font(VibeType.body).foregroundStyle(VibeColor.cobalt)
                    .padding(.horizontal, 12)
                    .frame(minHeight: VibeSpace.minTapTarget)
                    .background(RoundedRectangle(cornerRadius: 10).fill(VibeColor.cobaltTint))
                }
            } else {
                Text("第 \(segment.partNo) 段 · " + (row.isTerminal || ["failed", "unknown"].contains(segment.state)
                    ? "请在飞书中核对" : "正在生成"))
                    .font(VibeType.caption).foregroundStyle(VibeColor.inkSecondary)
            }
        }
    }

    private var status: String {
        if row.cancelPending { return "正在确认取消" }
        if row.cancellationFailed { return "取消未确认，已停止自动重试" }
        if downloading && vm.bean.released { return "恢复接管后继续取回" }
        switch row.state {
        case .recording: return row.paused ? "已暂停" : "正在录音"
        case .waitingFileFinalized: return row.downloadReceivedBytes > 0 ? "等待继续取回" : "等待取回录音"
        case .downloading: return "正在从录音豆取回"
        case .verifying: return "正在整理录音"
        case .queued: return "等待上传"
        case .uploading: return "正在上传"
        case .serverProcessing: return "正在生成妙记"
        case .completed: return row.readySegmentURLs.isEmpty ? "请在飞书中核对" : "妙记已生成"
        case .partial: return "部分妙记已生成"
        case .failed, .needsReview: return "需要核对"
        case .cancelled: return "已取消"
        }
    }

    private var detail: String? {
        if row.errorCode == "UPLOAD_EXPIRED", row.needsLocalAudio, row.canRetry {
            return "上传会话已过期，本地音频仍安全保留，点击重试可重新上传"
        }
        return switch row.issue {
        case .insufficientLocalStorage: "手机剩余空间不足，腾出空间后再试。"
        case .serverQuotaExceeded: "Mac mini 存储空间不足，清理后再试。"
        case .pairing, .unauthorized: "请检查配对和飞书妙记使用权限。"
        case .network, .serverUnavailable: "暂时连不上服务，稍后会自动重试。"
        case .interruptedRecording, .incomplete: "录音还未取齐，连接录音豆后可以重试。"
        case .damagedAudio: "音频不完整，请核对录音豆里的原件。"
        case .conflict, .invalidReceipt: "录音信息不一致，已暂停发送。"
        case .serverFailure: "请到飞书中核对生成结果。"
        default: nil
        }
    }
}
