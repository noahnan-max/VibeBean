import FrankBeanCore
import SwiftUI

/// Tab 1 ("此刻"): 3-second executive glance — active voice pulse, pending decisions, ongoing Frank work.
struct NowView: View {
    let vm: WorkspaceViewModel
    let onOpenDevice: () -> Void
    let onOpenOnboarding: () -> Void
    let onOpenSettings: () -> Void
    let onOpenQuickDispatch: () -> Void
    let onSwitchToTasks: () -> Void
    let onSelectItem: (UnifiedItem) -> Void
    let onSelectCommand: (String) -> Void

    private var machine: CommandStateMachine { vm.bean.store.machine }

    private var recentMinutes: MinutesRecording? {
        let visible = vm.bean.minutesStore.machine.recordings.filter {
            $0.issue != .pairingChanged && $0.boundGatewayKey == vm.currentGatewayKey && $0.state != .recording
        }
        if let active = visible.first(where: { [.waitingFileFinalized, .downloading, .verifying, .queued,
                                               .uploading, .serverProcessing].contains($0.state) }) { return active }
        guard let latest = visible.first, latest.state != .cancelled,
              latest.recordedAt >= (machine.commands.first?.recordedAt ?? .distantPast) else { return nil }
        return latest
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VibeSpace.sectionGap) {
                if vm.bean.released {
                    BLEHandoverCard(bean: vm.bean)
                } else if vm.isPaired {
                    CaptureModePicker(vm: vm)
                }

                if let notice = vm.coverageNotice {
                    coverageStrip(notice)
                }

                if (vm.authExpired || vm.cacheBindFailed), let err = vm.lastError {
                    VibeSurfaceCard(accentBorder: VibeColor.recordingInk.opacity(0.4)) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(err)
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.recordingInk)
                            Button {
                                VibeFeedback.lightImpact()
                                if vm.authExpired {
                                    onOpenSettings()
                                } else {
                                    Task { await vm.refreshNow() }
                                }
                            } label: {
                                Text(vm.authExpired ? "前往重新扫码连接" : "重新尝试")
                                    .font(VibeType.caption)
                                    .foregroundStyle(VibeColor.card)
                                    .padding(.horizontal, 14)
                                    .frame(height: 34)
                                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(VibeColor.ink))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !vm.isPaired {
                    unpairedHeroCard
                } else if let recording = machine.recording, machine.connection == .ready {
                    LiveRecordingBezelCard(recordedAt: recording.recordedAt, paused: recording.paused, mode: recording.mode)
                } else if let recording = vm.bean.minutesStore.machine.recording, machine.connection == .ready {
                    LiveRecordingBezelCard(recordedAt: recording.recordedAt, paused: recording.paused, mode: nil)
                } else if let minutes = recentMinutes {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("刚才").font(VibeType.sectionEyebrow).foregroundStyle(VibeColor.inkSecondary)
                        MinutesRecordingCard(vm: vm, row: minutes)
                    }
                } else if let recent = latestVisibleVoice {
                    recentVoiceSection(recent)
                }

                if vm.bean.store.storageError || vm.bean.minutesStore.storageError {
                    VibeSurfaceCard(accentBorder: VibeColor.recordingInk.opacity(0.4)) {
                        Text("手机本地存储空间不足，已暂停写入。原录音仍安全保留在录音豆里。")
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.recordingInk)
                    }
                }

                if vm.isPaired {
                    decisionSection
                    ongoingSection
                }
            }
            .padding(.horizontal, VibeSpace.pageHorizontal)
            .padding(.top, 8)
            .padding(.bottom, 32)
        }
        .background(VibeColor.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom) {
            if vm.isPaired && vm.canQuickDispatch {
                quickDispatchBar
            }
        }
        .refreshable {
            VibeFeedback.lightImpact()
            await vm.refreshNow()
        }
    }

    private func coverageStrip(_ text: String) -> some View {
        Button {
            VibeFeedback.lightImpact()
            Task { await vm.refreshNow() }
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(VibeColor.decisionInk)
                    .frame(width: 7, height: 7)
                Text(text)
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.inkSecondary)
                Spacer(minLength: 8)
                if let updated = vm.updatedLabel {
                    Text(updated)
                        .font(VibeType.micro)
                        .foregroundStyle(VibeColor.inkTertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(VibeColor.subtle)
            )
        }
        .buttonStyle(.plain)
    }

    private var unpairedHeroCard: some View {
        DoubleBezelCard(darkObsidian: true) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    BeanGlyph(state: .ready, size: 22)
                    Text("说出去，交给 Frank。")
                        .font(VibeType.sheetTitle)
                        .foregroundStyle(VibeColor.obsidianInk)
                }
                Text("三步连好你的录音豆与 Mac mini 上的 Frank 服务，之后按一下豆子说话，手机随时看进度。")
                    .font(VibeType.body)
                    .foregroundStyle(VibeColor.obsidianMuted)
                Button {
                    VibeFeedback.mediumImpact()
                    onOpenOnboarding()
                } label: {
                    Text("开始 30 秒连接向导")
                        .font(VibeType.itemTitle)
                        .foregroundStyle(VibeColor.obsidianSurface)
                        .frame(maxWidth: .infinity)
                        .frame(height: VibeSpace.buttonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(VibeColor.obsidianInk)
                        )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private enum RecentVoiceItem {
        case local(BeanCommand)
        case synced(VoiceCommandSummary)
    }

    private var latestVisibleVoice: RecentVoiceItem? {
        let cutoff = Date().addingTimeInterval(-3600)
        let activeGateway = vm.currentGatewayKey
        if let local = machine.commands.first(where: { row in
            // Never expose another gateway's transcript/reply on the home screen after re-pairing.
            if row.issue == .pairingChanged { return false }
            if let activeGateway, let bound = row.boundGatewayKey, bound != activeGateway { return false }
            let display = DisplayMapper.command(row)
            return !display.isHiddenOnHome && (row.recordedAt >= cutoff || row.state != .completed)
        }) {
            return .local(local)
        }
        if let remote = vm.serverCommands.first(where: { cmd in
            !DisplayMapper.command(cmd).isHiddenOnHome
        }) {
            return .synced(remote)
        }
        return nil
    }

    private func recentVoiceSection(_ recent: RecentVoiceItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("刚才")
                    .font(VibeType.sectionEyebrow)
                    .foregroundStyle(VibeColor.inkSecondary)
                Spacer()
                if case .local(let row) = recent {
                    Text(row.recordedAt, format: .dateTime.hour().minute())
                        .font(VibeType.micro)
                        .monospacedDigit()
                        .foregroundStyle(VibeColor.inkTertiary)
                }
            }

            DoubleBezelCard {
                switch recent {
                case .local(let row):
                    let status = DisplayMapper.command(row)
                    VStack(alignment: .leading, spacing: 11) {
                        HStack {
                            VibeBadge(text: status.label, style: status.tone.badgeStyle)
                            Spacer()
                            Text(DisplayMapper.mode(row.mode))
                                .font(VibeType.micro)
                                .foregroundStyle(VibeColor.inkTertiary)
                        }
                        if let transcript = row.transcriptPreview, !transcript.isEmpty {
                            Text("“\(transcript)”")
                                .font(VibeType.itemTitle)
                                .foregroundStyle(VibeColor.ink)
                                .lineLimit(3)
                                .privacySensitive()
                        } else if let sub = status.subtitle {
                            Text(sub)
                                .font(VibeType.body)
                                .foregroundStyle(VibeColor.inkSecondary)
                        }
                        if let reply = row.replyPreview, !reply.isEmpty, row.deliveryWarning == nil {
                            VibeHairline()
                            HStack(alignment: .top, spacing: 10) {
                                FrankAvatarBadge(size: 22)
                                Text(reply)
                                    .font(VibeType.caption)
                                    .foregroundStyle(VibeColor.inkSecondary)
                                    .lineLimit(4)
                                    .privacySensitive()
                            }
                        }
                        if row.canRetry {
                            Button {
                                VibeFeedback.lightImpact()
                                vm.bean.retry(row.id)
                            } label: {
                                Text("再试一次")
                                    .font(VibeType.caption)
                                    .foregroundStyle(VibeColor.card)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(VibeColor.ink))
                            }
                            .buttonStyle(.plain)
                        }
                    }

                case .synced(let cmd):
                    let status = DisplayMapper.command(cmd)
                    Button {
                        VibeFeedback.lightImpact()
                        onSelectCommand(cmd.commandId)
                    } label: {
                        VStack(alignment: .leading, spacing: 11) {
                            HStack {
                                VibeBadge(text: status.label, style: status.tone.badgeStyle)
                                Spacer()
                                Text(DisplayMapper.mode(cmd.mode))
                                    .font(VibeType.micro)
                                    .foregroundStyle(VibeColor.inkTertiary)
                            }
                            if let transcript = cmd.transcriptPreview, !transcript.isEmpty {
                                Text("“\(transcript)”")
                                    .font(VibeType.itemTitle)
                                    .foregroundStyle(VibeColor.ink)
                                    .lineLimit(3)
                                    .privacySensitive()
                            }
                            if let reply = cmd.replyPreview, !reply.isEmpty {
                                VibeHairline()
                                HStack(alignment: .top, spacing: 10) {
                                    FrankAvatarBadge(size: 22)
                                    Text(reply)
                                        .font(VibeType.caption)
                                        .foregroundStyle(VibeColor.inkSecondary)
                                        .lineLimit(3)
                                        .privacySensitive()
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var decisionSection: some View {
        let items = vm.decisionItems
        let approvalPending = vm.approvalSummary?.available == true ? (vm.approvalSummary?.pendingCount ?? 0) : 0
        let totalCount = items.count + (approvalPending > 0 ? 1 : 0)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("等你拍板")
                    .font(VibeType.sectionEyebrow)
                    .foregroundStyle(VibeColor.inkSecondary)
                if totalCount > 0 {
                    Text("\(totalCount)")
                        .font(VibeType.micro)
                        .monospacedDigit()
                        .foregroundStyle(VibeColor.decisionInk)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(VibeColor.decisionTint))
                }
                Spacer()
            }

            if items.isEmpty && approvalPending == 0 {
                let serverDecisionCount = vm.snapshot?.home?.counts.decision
                let decisionComplete = vm.sourceStatus?.commitments == .fresh
                    && vm.sourceStatus?.works == .fresh
                    && vm.sourceStatus?.escalations == .fresh
                    && serverDecisionCount != nil
                let emptyMessage: String = {
                    if let count = serverDecisionCount, count > 0 {
                        return "服务端有 \(count) 项待拍板事项正在同步，下拉刷新获取完整列表。"
                    }
                    if !decisionComplete {
                        return "部分数据暂未同步，下拉可重新核对。"
                    }
                    return "一切顺畅，目前没有需要你拍板的事。"
                }()
                VibeSurfaceCard {
                    Text(emptyMessage)
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.inkSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                VStack(spacing: 10) {
                    ForEach(items.prefix(4), id: \.itemRef) { item in
                        decisionCard(item)
                    }
                    if approvalPending > 0, let approvals = vm.approvalSummary {
                        approvalCard(approvals)
                    }
                }
            }
        }
    }

    private var quickDispatchBar: some View {
        Button {
            VibeFeedback.lightImpact()
            onOpenQuickDispatch()
        } label: {
            HStack(spacing: 10) {
                FrankAvatarBadge(size: 24)
                Text("交代一件事给 Frank…")
                    .font(VibeType.body)
                    .foregroundStyle(VibeColor.inkSecondary)
                Spacer()
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(VibeColor.cobalt)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                Capsule(style: .continuous)
                    .fill(VibeColor.card)
                    .overlay(
                        Capsule(style: .continuous)
                            .strokeBorder(VibeColor.strongLine, lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(0.06), radius: 10, y: 4)
            )
            .padding(.horizontal, VibeSpace.pageHorizontal)
            .padding(.top, 6)
            .padding(.bottom, 10)
        }
        .buttonStyle(.plain)
    }

    private func decisionCard(_ item: UnifiedItem) -> some View {
        let display = DisplayMapper.item(item)
        let allowed = Set(item.allowedActions.compactMap(ItemActionKind.init(rawValue:)))
        let isBusy = vm.inFlightItemRefs.contains(item.itemRef)
        let quickComplete = vm.canOperateTasks && item.kind == .commitment && allowed.contains(.complete) && item.versions.businessVersion != nil
        let quickPark = vm.canOperateTasks && item.kind == .commitment && allowed.contains(.park) && item.versions.trackingVersion != nil
        return VibeSurfaceCard(accentBorder: VibeColor.decisionInk.opacity(0.28)) {
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    VibeFeedback.lightImpact()
                    onSelectItem(item)
                } label: {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VibeBadge(text: display.label, style: display.tone.badgeStyle)
                            Spacer()
                            if let due = item.dueText, !due.isEmpty {
                                Text(due)
                                    .font(VibeType.micro)
                                    .monospacedDigit()
                                    .foregroundStyle(item.overdue ? VibeColor.recordingInk : VibeColor.inkTertiary)
                            }
                        }
                        Text(item.title)
                            .font(VibeType.itemTitle)
                            .foregroundStyle(VibeColor.ink)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .privacySensitive()
                        if let summary = item.summary, !summary.isEmpty {
                            Text(summary)
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.inkSecondary)
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                                .privacySensitive()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                HStack(spacing: 8) {
                    Text(item.origin.displayLabel)
                        .font(VibeType.micro)
                        .foregroundStyle(VibeColor.inkTertiary)
                    if let who = item.counterparty, !who.isEmpty {
                        Text("· \(who)")
                            .font(VibeType.micro)
                            .foregroundStyle(VibeColor.inkTertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if quickPark {
                        Button {
                            VibeFeedback.lightImpact()
                            Task { _ = await vm.performAction(item: item, action: .park) }
                        } label: {
                            Text("暂缓")
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.inkSecondary)
                                .padding(.horizontal, 12)
                                .frame(height: 32)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(VibeColor.subtle)
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }
                    if quickComplete {
                        Button {
                            VibeFeedback.mediumImpact()
                            Task { _ = await vm.performAction(item: item, action: .complete) }
                        } label: {
                            HStack(spacing: 5) {
                                if isBusy { ProgressView().controlSize(.mini).tint(VibeColor.card) }
                                Text("已办结")
                                    .font(VibeType.caption)
                            }
                            .foregroundStyle(VibeColor.card)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(VibeColor.ink)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    } else {
                        Button {
                            VibeFeedback.lightImpact()
                            onSelectItem(item)
                        } label: {
                            Text("查看处理")
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.cobalt)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private func approvalCard(_ summary: ApprovalSummary) -> some View {
        VibeSurfaceCard(accentBorder: VibeColor.decisionInk.opacity(0.28)) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    VibeBadge(text: "正式审批", style: .decision)
                    Spacer()
                    if let count = summary.pendingCount {
                        Text("\(count) 笔待核对")
                            .font(VibeType.micro)
                            .monospacedDigit()
                            .foregroundStyle(VibeColor.decisionInk)
                    }
                }
                Text(summary.items.first?.title ?? "有飞书审批单需要你亲自核对")
                    .font(VibeType.itemTitle)
                    .foregroundStyle(VibeColor.ink)
                    .lineLimit(2)
                Text("涉及正式审批与资金安全，请直接在飞书原审批卡片核对签核。")
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.inkSecondary)
                if let url = URL(string: "feishu://") {
                    Button {
                        VibeFeedback.lightImpact()
                        UIApplication.shared.open(url)
                    } label: {
                        Text("前往飞书核对")
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.card)
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(VibeColor.ink))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 2)
                }
            }
        }
    }

    private var ongoingSection: some View {
        let ongoing = vm.activeAndWaitingItems
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Frank 正在处理")
                    .font(VibeType.sectionEyebrow)
                    .foregroundStyle(VibeColor.inkSecondary)
                Spacer()
                Button {
                    VibeFeedback.lightImpact()
                    onSwitchToTasks()
                } label: {
                    HStack(spacing: 3) {
                        Text(ongoing.isEmpty ? "全部任务" : "全部 \(ongoing.count)")
                            .font(VibeType.caption)
                            .monospacedDigit()
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(VibeColor.inkSecondary)
                }
                .buttonStyle(.plain)
            }

            if ongoing.isEmpty {
                VibeSurfaceCard {
                    Text(vm.snapshot?.isKnownEmpty == true
                         ? "现在没有推进中的任务。按一下录音豆随时交给 Frank。"
                         : "下拉同步最新的 Frank 任务列表。")
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.inkSecondary)
                }
            } else {
                VibeSurfaceCard(padding: 0) {
                    ForEach(Array(ongoing.prefix(5).enumerated()), id: \.element.itemRef) { index, item in
                        if index > 0 { VibeHairline(inset: 16) }
                        UnifiedTaskRow(item: item) {
                            VibeFeedback.lightImpact()
                            onSelectItem(item)
                        }
                    }
                }
            }
        }
    }
}

struct UnifiedTaskRow: View {
    let item: UnifiedItem
    let onTap: () -> Void

    var body: some View {
        let display = DisplayMapper.item(item)
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(item.title)
                        .font(VibeType.itemTitle)
                        .foregroundStyle(VibeColor.ink)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .privacySensitive()
                    Spacer(minLength: 6)
                    Text(display.label)
                        .font(VibeType.caption)
                        .foregroundStyle(statusTextColor(display.tone))
                        .lineLimit(1)
                }

                TaskProgressRail(
                    stage: min(max(item.progressStage, 1), 4),
                    isWarning: display.tone == .attention,
                    isSettled: display.tone == .settled
                )

                HStack(spacing: 6) {
                    Text(item.origin.displayLabel)
                        .font(VibeType.micro)
                        .foregroundStyle(VibeColor.inkTertiary)
                    if let who = item.counterparty, !who.isEmpty {
                        Text("· \(who)")
                            .font(VibeType.micro)
                            .foregroundStyle(VibeColor.inkTertiary)
                            .lineLimit(1)
                    }
                    Spacer()
                    if let due = item.dueText, !due.isEmpty {
                        Text(due)
                            .font(VibeType.micro)
                            .monospacedDigit()
                            .foregroundStyle(item.overdue ? VibeColor.recordingInk : VibeColor.inkTertiary)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func statusTextColor(_ tone: DisplayTone) -> Color {
        switch tone {
        case .neutral: VibeColor.inkSecondary
        case .progress: VibeColor.cobalt
        case .attention: VibeColor.decisionInk
        case .recording: VibeColor.recordingInk
        case .settled: VibeColor.settledInk
        }
    }
}
