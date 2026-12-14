import FrankBeanCore
import SwiftUI
import UIKit

/// Tab 3 ("录音"): Unified local in-flight recordings + synced Frank voice history & notes.
struct RecordingsView: View {
    let vm: WorkspaceViewModel
    let onSelectCommand: (String) -> Void

    @State private var filter: VoiceFilter = .all
    @State private var query = ""
    @State private var cancelling: BeanCommand?

    enum VoiceFilter: String, CaseIterable, Identifiable {
        case all, minutes, command, note, needsCheck
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "全部"
            case .minutes: "飞书妙记"
            case .command: "交给 Frank"
            case .note: "只做记录"
            case .needsCheck: "待核对"
            }
        }
    }

    private enum RecordingRowModel: Identifiable {
        case minutes(MinutesRecording)
        case local(BeanCommand)
        case remote(VoiceCommandSummary)

        var id: String {
            switch self {
            case .minutes(let row): "minutes-" + row.id.uuidString
            case .local(let row): row.id.uuidString.lowercased()
            case .remote(let cmd): cmd.commandId.lowercased()
            }
        }

        var mode: BeanMode? {
            switch self {
            case .minutes: nil
            case .local(let row): row.mode
            case .remote(let cmd): cmd.mode
            }
        }

        var needsCheck: Bool {
            switch self {
            case .minutes(let row): [.partial, .needsReview, .failed].contains(row.state)
            case .local(let row): DisplayMapper.command(row).tone == .attention
            case .remote(let cmd): DisplayMapper.command(cmd).tone == .attention
            }
        }

        var recordedAt: Date {
            switch self {
            case .local(let row): return row.recordedAt
            case .minutes(let row): return row.recordedAt
            case .remote(let cmd):
                return (try? Date(cmd.recordedAt, strategy: .iso8601.time(includingFractionalSeconds: true)))
                    ?? (try? Date(cmd.recordedAt, strategy: .iso8601)) ?? .distantPast
            }
        }

        var searchableText: String {
            switch self {
            case .minutes(let row): "飞书妙记 " + row.recordedAt.formatted(date: .numeric, time: .shortened)
            case .local(let row): (row.transcriptPreview ?? "") + " " + (row.replyPreview ?? "")
            case .remote(let cmd): (cmd.transcriptPreview ?? "") + " " + (cmd.replyPreview ?? "")
            }
        }
    }

    private var mergedRows: [RecordingRowModel] {
        var seen = Set<String>()
        var combined: [RecordingRowModel] = []
        let activeGateway = vm.currentGatewayKey

        for row in vm.bean.store.machine.commands {
            let otherGateway = isOtherGateway(row, activeGateway: activeGateway)
            // Hide terminal records from a previous gateway; keep unfinished V1 outbox rows only with redacted preview.
            if otherGateway && (row.state == .completed || row.serverStatus?.isTerminal == true) {
                continue
            }
            let key = row.id.uuidString.lowercased()
            if seen.insert(key).inserted {
                combined.append(.local(row))
            }
        }
        for cmd in vm.serverCommands {
            let key = cmd.commandId.lowercased()
            if seen.insert(key).inserted {
                combined.append(.remote(cmd))
            }
        }

        let minutes = vm.bean.minutesStore.machine.recordings
        if !minutes.isEmpty {
            combined += minutes.map(RecordingRowModel.minutes)
            combined = combined.map { ($0, $0.recordedAt) }.sorted { $0.1 > $1.1 }.map(\.0)
        }
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return combined.filter { item in
            let matchesFilter: Bool = switch filter {
            case .all: true
            case .command: item.mode == .command
            case .note: item.mode == .note
            case .minutes: item.mode == nil
            case .needsCheck: item.needsCheck
            }
            guard matchesFilter else { return false }
            guard !needle.isEmpty else { return true }
            if case .local(let row) = item, isOtherGateway(row, activeGateway: activeGateway) {
                return false
            }
            return item.searchableText.lowercased().contains(needle)
        }
    }

    private func isOtherGateway(_ row: BeanCommand, activeGateway: String?) -> Bool {
        if row.issue == .pairingChanged { return true }
        if let activeGateway, let bound = row.boundGatewayKey, bound != activeGateway { return true }
        return false
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(VibeColor.inkTertiary)
                    TextField("搜索说过的话或归档笔记", text: $query)
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.ink)
                    if !query.isEmpty {
                        Button { query = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(VibeColor.inkTertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 40)
                .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(VibeColor.subtle))

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 7) {
                        ForEach(VoiceFilter.allCases) { item in
                            Button {
                                VibeFeedback.lightImpact()
                                filter = item
                            } label: {
                                Text(item.title)
                                    .font(VibeType.caption)
                                    .foregroundStyle(filter == item ? VibeColor.card : VibeColor.inkSecondary)
                                    .padding(.horizontal, 13)
                                    .frame(height: 34)
                                    .background(
                                        Capsule(style: .continuous)
                                            .fill(filter == item ? VibeColor.ink : VibeColor.card)
                                            .overlay(
                                                Capsule(style: .continuous)
                                                    .strokeBorder(filter == item ? VibeColor.ink : VibeColor.hairline, lineWidth: 1)
                                            )
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                let rows = mergedRows
                if rows.isEmpty {
                    VibeSurfaceCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("还没有录音记录")
                                .font(VibeType.itemTitle)
                                .foregroundStyle(VibeColor.ink)
                            Text("按下录音豆说话，松手停录后会自动取回并整理到这里。")
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.inkSecondary)
                        }
                    }
                } else {
                    LazyVStack(spacing: 10) {
                        ForEach(rows) { row in
                            switch row {
                            case .minutes(let item): MinutesRecordingCard(vm: vm, row: item)
                            case .local(let local): localCard(local)
                            case .remote(let remote): remoteCard(remote)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, VibeSpace.pageHorizontal)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(VibeColor.canvas.ignoresSafeArea())
        .refreshable {
            VibeFeedback.lightImpact()
            await vm.refreshNow()
        }
        .confirmationDialog("取消发送这条录音？", isPresented: Binding(
            get: { cancelling != nil },
            set: { if !$0 { cancelling = nil } }
        ), titleVisibility: .visible, presenting: cancelling) { row in
            Button("取消发送", role: .destructive) {
                VibeFeedback.warning()
                vm.bean.uploader.cancel(row.id)
            }
            Button("保留", role: .cancel) {}
        } message: { _ in
            Text("录音豆里的原件仍然保留。若已经送达 Frank 服务，将按服务端结果为准。")
        }
    }

    private func localCard(_ row: BeanCommand) -> some View {
        let display = DisplayMapper.command(row)
        let otherGateway = isOtherGateway(row, activeGateway: vm.currentGatewayKey)
        return VibeSurfaceCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    VibeBadge(text: display.label, style: display.tone.badgeStyle)
                    Spacer()
                    Text(row.recordedAt, format: .dateTime.month().day().hour().minute())
                        .font(VibeType.micro)
                        .monospacedDigit()
                        .foregroundStyle(VibeColor.inkTertiary)
                }

                if otherGateway {
                    Text("已切换 Frank 服务，这条旧录音的原件仍保留在录音豆里，旧服务的文字内容已隔离隐藏。")
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.inkSecondary)
                } else if let transcript = row.transcriptPreview, !transcript.isEmpty {
                    Text(transcript)
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.ink)
                        .lineLimit(4)
                        .textSelection(.enabled)
                        .privacySensitive()
                } else if let sub = display.subtitle {
                    Text(sub)
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.inkSecondary)
                }

                if !otherGateway, let reply = row.replyPreview, !reply.isEmpty, row.deliveryWarning == nil {
                    HStack(alignment: .top, spacing: 8) {
                        FrankAvatarBadge(size: 20)
                        Text(reply)
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.inkSecondary)
                            .lineLimit(3)
                            .privacySensitive()
                    }
                    .padding(.top, 2)
                }

                HStack(spacing: 10) {
                    Text(DisplayMapper.mode(row.mode))
                        .font(VibeType.micro)
                        .foregroundStyle(VibeColor.inkTertiary)
                    if let ms = row.durationMs {
                        Text("· \(Self.formatDuration(ms))")
                            .font(VibeType.micro)
                            .monospacedDigit()
                            .foregroundStyle(VibeColor.inkTertiary)
                    }
                    Spacer()
                    if row.canRetry {
                        Button("再试一次") {
                            VibeFeedback.lightImpact()
                            vm.bean.retry(row.id)
                        }
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.cobalt)
                    }
                    if row.canCancel {
                        Button("取消") {
                            cancelling = row
                        }
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.recordingInk)
                    }
                    if row.serverStatus != nil && vm.isPaired {
                        Button("详情") {
                            VibeFeedback.lightImpact()
                            onSelectCommand(row.id.uuidString.lowercased())
                        }
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.cobalt)
                    }
                }
            }
        }
    }

    private func remoteCard(_ cmd: VoiceCommandSummary) -> some View {
        let display = DisplayMapper.command(cmd)
        return Button {
            VibeFeedback.lightImpact()
            onSelectCommand(cmd.commandId)
        } label: {
            VibeSurfaceCard {
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        VibeBadge(text: display.label, style: display.tone.badgeStyle)
                        Spacer()
                        Text(Self.formatDuration(cmd.durationMs))
                            .font(VibeType.micro)
                            .monospacedDigit()
                            .foregroundStyle(VibeColor.inkTertiary)
                    }
                    if let transcript = cmd.transcriptPreview, !transcript.isEmpty {
                        Text(transcript)
                            .font(VibeType.body)
                            .foregroundStyle(VibeColor.ink)
                            .lineLimit(3)
                            .privacySensitive()
                    }
                    HStack {
                        Text(DisplayMapper.mode(cmd.mode))
                            .font(VibeType.micro)
                            .foregroundStyle(VibeColor.inkTertiary)
                        Text("· \(cmd.audioAvailable ? "原音频保留期内" : "已保留文字转写")")
                            .font(VibeType.micro)
                            .foregroundStyle(VibeColor.inkTertiary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(VibeColor.inkTertiary)
                    }
                }
            }
        }
        .buttonStyle(.plain)
    }

    private static func formatDuration(_ ms: Int) -> String {
        RecordingTime.format(max(1, ms / 1000))
    }
}

/// Recording detail sheet fetching full redacted transcript and linked Frank tasks.
struct RecordingDetailSheet: View {
    let commandId: String
    let vm: WorkspaceViewModel
    let onSelectItem: (UnifiedItem) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var detail: CommandDetailResponse?
    @State private var loading = true
    @State private var errorText: String?
    @State private var promoting = false
    @State private var promoteResult: QuickDispatchResponse?
    @State private var promoteError: String?

    private var activePendingPromote: (mode: QuickDispatchMode, record: WorkspaceViewModel.PendingDispatchRecord)? {
        vm.activePendingPromote(for: commandId)
    }

    private func promoteFingerprint(for mode: QuickDispatchMode) -> String {
        "\(vm.currentGatewayKey ?? "")|promote|\(commandId)|\(mode.rawValue)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在读取完整转写…")
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.inkSecondary)
                        }
                        .padding(.top, 20)
                    } else if let errorText {
                        VibeSurfaceCard {
                            Text(errorText)
                                .font(VibeType.body)
                                .foregroundStyle(VibeColor.decisionInk)
                        }
                    } else if let detail {
                        let cmd = detail.command
                        let display = DisplayMapper.command(cmd)
                        HStack {
                            VibeBadge(text: display.label, style: display.tone.badgeStyle)
                            VibeBadge(text: DisplayMapper.mode(cmd.mode), style: .neutral)
                            Spacer()
                            Text(cmd.audioAvailable ? "原音频保留期内" : "原音频已自动清理")
                                .font(VibeType.micro)
                                .foregroundStyle(VibeColor.inkTertiary)
                        }

                        let bodyText = (cmd.transcriptFull?.isEmpty == false ? cmd.transcriptFull : cmd.transcriptPreview) ?? "暂无文字转写内容。"
                        VibeSurfaceCard {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("原话转写")
                                        .font(VibeType.micro)
                                        .foregroundStyle(VibeColor.inkTertiary)
                                    Spacer()
                                    Button("复制文字") {
                                        UIPasteboard.general.string = bodyText
                                        VibeFeedback.success()
                                        vm.showBanner("已复制转写内容")
                                    }
                                    .font(VibeType.micro)
                                    .foregroundStyle(VibeColor.cobalt)
                                }
                                Text(bodyText)
                                    .font(VibeType.body)
                                    .foregroundStyle(VibeColor.ink)
                                    .textSelection(.enabled)
                                    .privacySensitive()
                            }
                        }

                        if let reply = cmd.replyPreview, !reply.isEmpty {
                            VibeSurfaceCard {
                                HStack(alignment: .top, spacing: 10) {
                                    FrankAvatarBadge(size: 24)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("Frank 回复")
                                            .font(VibeType.micro)
                                            .foregroundStyle(VibeColor.inkTertiary)
                                        Text(reply)
                                            .font(VibeType.body)
                                            .foregroundStyle(VibeColor.ink)
                                            .textSelection(.enabled)
                                            .privacySensitive()
                                    }
                                }
                            }
                        }

                        if cmd.mode == .note, vm.canQuickDispatch, bodyText != "暂无文字转写内容。" {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("转交给 Frank")
                                    .font(VibeType.sectionEyebrow)
                                    .foregroundStyle(VibeColor.inkSecondary)

                                if let promoteResult {
                                    VibeSurfaceCard(accentBorder: VibeColor.cobalt.opacity(0.35)) {
                                        VStack(alignment: .leading, spacing: 8) {
                                            HStack(spacing: 8) {
                                                FrankAvatarBadge(size: 22)
                                                Text(promoteResult.message)
                                                    .font(VibeType.itemTitle)
                                                    .foregroundStyle(VibeColor.ink)
                                            }
                                            if let reply = promoteResult.reply, !reply.isEmpty {
                                                Text(reply)
                                                    .font(VibeType.caption)
                                                    .foregroundStyle(VibeColor.inkSecondary)
                                                    .textSelection(.enabled)
                                                    .privacySensitive()
                                            }
                                        }
                                    }
                                } else {
                                    HStack(spacing: 10) {
                                        Button {
                                            VibeFeedback.mediumImpact()
                                            Task { await promote(mode: .auto) }
                                        } label: {
                                            HStack(spacing: 6) {
                                                if promoting { ProgressView().controlSize(.mini).tint(VibeColor.card) }
                                                Text("交给 Frank 处理")
                                                    .font(VibeType.caption)
                                            }
                                            .foregroundStyle(VibeColor.card)
                                            .frame(maxWidth: .infinity)
                                            .frame(height: 42)
                                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(VibeColor.ink))
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(promoting || activePendingPromote?.record.uncertain == true || (activePendingPromote != nil && activePendingPromote?.mode != .auto))

                                        Button {
                                            VibeFeedback.lightImpact()
                                            Task { await promote(mode: .todo) }
                                        } label: {
                                            Text("转为待办卡")
                                                .font(VibeType.caption)
                                                .foregroundStyle(VibeColor.ink)
                                                .frame(maxWidth: .infinity)
                                                .frame(height: 42)
                                                .background(
                                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                        .fill(VibeColor.card)
                                                        .overlay(
                                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                                .strokeBorder(VibeColor.hairline, lineWidth: 1)
                                                        )
                                                )
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(promoting || activePendingPromote?.record.uncertain == true || (activePendingPromote != nil && activePendingPromote?.mode != .todo))
                                    }
                                    if activePendingPromote?.record.uncertain == true {
                                        Text("上次转交可能已送达 Frank，已拦截重复发卡。请先前往飞书私聊核对结果。")
                                            .font(VibeType.caption)
                                            .foregroundStyle(VibeColor.recordingInk)
                                    } else if let promoteError {
                                        Text(promoteError)
                                            .font(VibeType.caption)
                                            .foregroundStyle(VibeColor.recordingInk)
                                    }
                                }
                            }
                        }

                        if !detail.linkedItems.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("已关联的 Frank 任务")
                                    .font(VibeType.sectionEyebrow)
                                    .foregroundStyle(VibeColor.inkSecondary)
                                VibeSurfaceCard(padding: 0) {
                                    ForEach(Array(detail.linkedItems.enumerated()), id: \.element.itemRef) { idx, linked in
                                        if idx > 0 { VibeHairline(inset: 16) }
                                        UnifiedTaskRow(item: linked) {
                                            dismiss()
                                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                                onSelectItem(linked)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, VibeSpace.pageHorizontal)
                .padding(.vertical, 16)
            }
            .background(VibeColor.canvas.ignoresSafeArea())
            .navigationTitle("录音详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(VibeColor.ink)
                        .disabled(promoting)
                }
            }
            .interactiveDismissDisabled(promoting)
            .task {
                do {
                    detail = try await vm.loadCommandDetail(commandId)
                } catch {
                    errorText = "暂时读不到这条录音的完整详情，请检查网络连接。"
                }
                loading = false
            }
        }
    }

    private func promote(mode: QuickDispatchMode) async {
        let fingerprint = promoteFingerprint(for: mode)
        if let pending = vm.activePendingPromote(for: commandId) {
            if pending.record.uncertain || pending.mode != mode { return }
        }
        promoting = true
        promoteError = nil
        defer { promoting = false }

        let key: String
        if let existing = vm.pendingDispatch(for: fingerprint) {
            if existing.uncertain { return }
            do {
                let receipt = try await vm.checkDispatchReceipt(existing.idempotencyKey)
                promoteResult = receipt
                vm.clearPendingDispatch(for: fingerprint)
                VibeFeedback.success()
                return
            } catch let err as MobileAPIError {
                switch err {
                case .http(404, _):
                    break
                case .conflict(let code, _) where code == "ACTION_OUTCOME_UNKNOWN" || code == "ACTION_IN_PROGRESS":
                    vm.savePendingDispatch(.init(idempotencyKey: existing.idempotencyKey, uncertain: true), for: fingerprint)
                    promoteError = "上次转交可能已送达 Frank，请先在飞书核对结果，避免重复发卡。"
                    VibeFeedback.warning()
                    return
                default:
                    promoteError = "暂时无法核对上次转交结果，请稍后重试或前往飞书查看。"
                    VibeFeedback.warning()
                    return
                }
            } catch {
                promoteError = "暂时连不上 Frank 服务，请稍后核对上次转交结果。"
                VibeFeedback.warning()
                return
            }
            key = existing.idempotencyKey
        } else {
            key = "prm_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            vm.savePendingDispatch(.init(idempotencyKey: key, uncertain: false), for: fingerprint)
        }

        do {
            let res = try await vm.promoteCommand(commandId: commandId, mode: mode, dueDate: nil, idempotencyKey: key)
            promoteResult = res
            vm.clearPendingDispatch(for: fingerprint)
            VibeFeedback.success()
        } catch let err as MobileAPIError {
            VibeFeedback.warning()
            switch err {
            case .conflict(let code, _) where code == "ACTION_OUTCOME_UNKNOWN" || code == "ACTION_IN_PROGRESS":
                vm.savePendingDispatch(.init(idempotencyKey: key, uncertain: true), for: fingerprint)
                promoteError = "上次转交可能已送达 Frank，请先在飞书核对结果，避免重复发卡。"
            case .http(400, "TEXT_TOO_LONG_FOR_TODO"):
                vm.clearPendingDispatch(for: fingerprint)
                promoteError = "这条录音超过 500 字，暂不能直接转为单条待办卡，请选择「交给 Frank 处理」。"
            case .http(let status, _) where status == 401 || status == 403:
                vm.clearPendingDispatch(for: fingerprint)
                promoteError = "当前连接没有交办权限或授权已失效，请在「设置」重新扫码连接。"
            default:
                promoteError = "转交未能确认完成，再次点击会先自动核对上次结果，避免重复发卡。"
            }
        } catch {
            VibeFeedback.warning()
            promoteError = "暂时连不上 Frank 服务，再次点击会先核对上次结果，避免重复发卡。"
        }
    }
}
