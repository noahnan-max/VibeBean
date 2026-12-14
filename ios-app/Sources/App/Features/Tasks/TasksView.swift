import FrankBeanCore
import SwiftUI

/// Tab 2 ("任务"): Full unified Frank backend view with clear separate buckets (parked ≠ completed).
struct TasksView: View {
    let vm: WorkspaceViewModel
    let onSelectItem: (UnifiedItem) -> Void

    @State private var selectedBucket: BucketFilter = .all
    @State private var beanOnly = false
    @State private var query = ""

    enum BucketFilter: String, CaseIterable, Identifiable {
        case all, decision, active, waiting, completed, parked
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: "全部"
            case .decision: "待处理"
            case .active: "进行中"
            case .waiting: "等回复"
            case .completed: "已办结"
            case .parked: "已暂缓"
            }
        }
    }

    private var filteredItems: [UnifiedItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return vm.allItems.filter { item in
            if item.bucket == .ignored { return false }
            if beanOnly && item.origin != .bean { return false }
            let bucketMatch: Bool = switch selectedBucket {
            case .all: true
            case .decision: item.bucket == .decision
            case .active: item.bucket == .active
            case .waiting: item.bucket == .waiting
            case .completed: item.bucket == .completed
            case .parked: item.bucket == .parked
            }
            guard bucketMatch else { return false }
            guard !needle.isEmpty else { return true }
            return item.title.lowercased().contains(needle)
                || (item.summary?.lowercased().contains(needle) == true)
                || (item.counterparty?.lowercased().contains(needle) == true)
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                searchField
                filterStrip

                if let notice = vm.coverageNotice {
                    Text(notice)
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.decisionInk)
                        .padding(.horizontal, 4)
                }

                if filteredItems.isEmpty {
                    VibeSurfaceCard {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(emptyTitle)
                                .font(VibeType.itemTitle)
                                .foregroundStyle(VibeColor.ink)
                            Text("你在录音豆、飞书或电脑交办的事项都会实时汇总到这里。")
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.inkSecondary)
                        }
                    }
                } else {
                    VibeSurfaceCard(padding: 0) {
                        ForEach(Array(filteredItems.enumerated()), id: \.element.itemRef) { index, item in
                            if index > 0 { VibeHairline(inset: 16) }
                            UnifiedTaskRow(item: item) {
                                VibeFeedback.lightImpact()
                                onSelectItem(item)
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
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(VibeColor.inkTertiary)
            TextField("搜索任务、负责人或关键词", text: $query)
                .font(VibeType.body)
                .foregroundStyle(VibeColor.ink)
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(VibeColor.inkTertiary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(VibeColor.subtle)
        )
    }

    private var filterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 7) {
                ForEach(BucketFilter.allCases) { filter in
                    pillButton(title: filter.title, active: selectedBucket == filter) {
                        VibeFeedback.lightImpact()
                        selectedBucket = filter
                    }
                }
                pillButton(title: "仅看录音豆", active: beanOnly) {
                    VibeFeedback.lightImpact()
                    beanOnly.toggle()
                }
            }
        }
    }

    private func pillButton(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(VibeType.caption)
                .foregroundStyle(active ? VibeColor.card : VibeColor.inkSecondary)
                .padding(.horizontal, 13)
                .frame(height: 34)
                .background(
                    Capsule(style: .continuous)
                        .fill(active ? VibeColor.ink : VibeColor.card)
                        .overlay(
                            Capsule(style: .continuous)
                                .strokeBorder(active ? VibeColor.ink : VibeColor.hairline, lineWidth: 1)
                        )
                )
        }
        .buttonStyle(.plain)
    }

    private var emptyTitle: String {
        if !query.isEmpty { return "没有找到匹配的任务" }
        if !vm.isPaired { return "尚未连接 Frank 服务" }
        return "这一栏目前是空的"
    }
}

/// Full task detail sheet showing 4 independent stages, timeline milestones & linked recordings.
struct TaskDetailSheet: View {
    let item: UnifiedItem
    let vm: WorkspaceViewModel
    let onSelectCommand: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var detail: ItemDetailResponse?
    @State private var latestItem: UnifiedItem?
    @State private var loading = true
    @State private var loadError: String?
    @State private var confirmingAction: ItemActionKind?
    @State private var showSupplementSheet = false
    @State private var supplementText = ""
    @State private var selectedVoiceCommandId: String?
    @State private var loadingVoiceId: String?
    @State private var supplementSubmitting = false
    @State private var supplementError: String?

    var body: some View {
        let activeItem = latestItem ?? detail?.item ?? vm.allItems.first(where: { $0.itemRef == item.itemRef }) ?? item
        let display = DisplayMapper.item(activeItem)
        let stages = DisplayMapper.stages(activeItem.statusStages)
        let allowedKinds = activeItem.allowedActions.compactMap(ItemActionKind.init(rawValue:))
        let mutationActions = vm.canOperateTasks ? allowedKinds.filter(\.isMutation) : []
        let isBusy = vm.inFlightItemRefs.contains(activeItem.itemRef)

        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            VibeBadge(text: display.label, style: display.tone.badgeStyle)
                            VibeBadge(text: activeItem.origin.displayLabel, style: .neutral)
                            Spacer()
                            if let due = activeItem.dueText, !due.isEmpty {
                                Text(due)
                                    .font(VibeType.micro)
                                    .monospacedDigit()
                                    .foregroundStyle(activeItem.overdue ? VibeColor.recordingInk : VibeColor.inkTertiary)
                            }
                        }
                        Text(activeItem.title)
                            .font(VibeType.sheetTitle)
                            .foregroundStyle(VibeColor.ink)
                            .privacySensitive()
                        TaskProgressRail(
                            stage: min(max(activeItem.progressStage, 1), 4),
                            isWarning: display.tone == .attention,
                            isSettled: display.tone == .settled
                        )
                    }

                    stageBreakdownCard(stages)

                    if let goal = detail?.goal, !goal.isEmpty, goal != activeItem.title {
                        VibeSurfaceCard {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("任务目标")
                                    .font(VibeType.micro)
                                    .foregroundStyle(VibeColor.inkTertiary)
                                Text(goal)
                                    .font(VibeType.body)
                                    .foregroundStyle(VibeColor.ink)
                                    .privacySensitive()
                            }
                        }
                    }

                    if let reply = detail?.latestReply, !reply.isEmpty {
                        VibeSurfaceCard {
                            HStack(alignment: .top, spacing: 10) {
                                FrankAvatarBadge(size: 24)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("最新进展")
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

                    if loading {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在加载完整时间线…")
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.inkSecondary)
                        }
                        .padding(.vertical, 8)
                    } else if let loadError {
                        Text(loadError)
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.decisionInk)
                    } else if let detail {
                        if !detail.milestones.isEmpty {
                            milestonesSection(detail.milestones)
                        }
                        if !detail.linkedCommands.isEmpty {
                            linkedCommandsSection(detail.linkedCommands)
                        }
                    }

                    if !mutationActions.isEmpty {
                        actionPanel(item: activeItem, actions: mutationActions, isBusy: isBusy)
                    }

                    if allowedKinds.contains(.openFeishu), let url = URL(string: "feishu://") {
                        Button {
                            VibeFeedback.lightImpact()
                            UIApplication.shared.open(url)
                        } label: {
                            Text("在飞书中打开查看")
                                .font(VibeType.itemTitle)
                                .foregroundStyle(mutationActions.isEmpty ? VibeColor.card : VibeColor.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: VibeSpace.buttonHeight)
                                .background(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .fill(mutationActions.isEmpty ? VibeColor.ink : VibeColor.card)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                                .strokeBorder(VibeColor.hairline, lineWidth: mutationActions.isEmpty ? 0 : 1)
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, VibeSpace.pageHorizontal)
                .padding(.vertical, 16)
            }
            .background(VibeColor.canvas.ignoresSafeArea())
            .overlay(alignment: .bottom) {
                if let toast = vm.undoToast {
                    HStack(spacing: 14) {
                        Text(toast.message)
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.toastForeground)
                            .lineLimit(1)
                        Button("撤销") {
                            VibeFeedback.mediumImpact()
                            Task {
                                await vm.executeUndo()
                                await reloadDetail()
                            }
                        }
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.sapphireGlow)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(Capsule(style: .continuous).fill(VibeColor.toastBackground))
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else if let banner = vm.bannerMessage {
                    Text(banner)
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.toastForeground)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule(style: .continuous).fill(VibeColor.toastBackground))
                        .padding(.bottom, 16)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(VibeMotion.snappy, value: vm.undoToast)
            .animation(VibeMotion.snappy, value: vm.bannerMessage)
            .navigationTitle("任务详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(VibeColor.ink)
                }
            }
            .confirmationDialog(
                confirmingAction.map { "确认执行「\(DisplayMapper.action($0).title)」？" } ?? "",
                isPresented: Binding(
                    get: { confirmingAction != nil },
                    set: { if !$0 { confirmingAction = nil } }
                ),
                titleVisibility: .visible,
                presenting: confirmingAction
            ) { kind in
                let desc = DisplayMapper.action(kind)
                Button(desc.title, role: desc.isDestructive ? .destructive : nil) {
                    Task { await runAction(kind, on: activeItem) }
                }
                Button("取消", role: .cancel) {}
            } message: { kind in
                if let hint = DisplayMapper.action(kind).confirmHint {
                    Text(hint)
                }
            }
            .sheet(isPresented: $showSupplementSheet) {
                supplementSheetView(for: activeItem)
            }
            .task {
                await reloadDetail()
            }
        }
    }

    private func reloadDetail() async {
        loading = true
        loadError = nil
        do {
            let loaded = try await vm.loadItemDetail(item.itemRef)
            detail = loaded
            latestItem = loaded.item
        } catch {
            loadError = "暂时读不到更细的时间线，已保留概览信息。"
        }
        loading = false
    }

    @discardableResult
    private func runAction(
        _ kind: ItemActionKind,
        on current: UnifiedItem,
        text: String? = nil,
        sourceCommandId: String? = nil
    ) async -> WorkspaceViewModel.ActionOutcome {
        let outcome = await vm.performAction(
            item: current,
            detail: detail,
            action: kind,
            text: text,
            sourceCommandId: sourceCommandId
        )
        switch outcome {
        case .succeeded(let res):
            if let updated = res.item {
                latestItem = updated
            }
            if [.complete, .ignore, .resolve, .cancelEscalation].contains(kind) {
                dismiss()
            } else {
                await reloadDetail()
            }
        case .conflicted(_, let refreshed):
            if let refreshed { latestItem = refreshed }
            await reloadDetail()
        case .failed:
            break
        }
        return outcome
    }

    private func actionPanel(item current: UnifiedItem, actions: [ItemActionKind], isBusy: Bool) -> some View {
        let primaryOrder: [ItemActionKind] = [.complete, .resolve, .resume, .reopen, .retryWork, .supplement]
        let primary = primaryOrder.first(where: { actions.contains($0) })
        let secondary = actions.filter { $0 != primary }

        return VStack(alignment: .leading, spacing: 10) {
            Text("快捷处理")
                .font(VibeType.sectionEyebrow)
                .foregroundStyle(VibeColor.inkSecondary)

            if let primary {
                let desc = DisplayMapper.action(primary)
                Button {
                    trigger(primary, on: current)
                } label: {
                    HStack(spacing: 8) {
                        if isBusy { ProgressView().tint(VibeColor.card) }
                        Text(desc.title)
                            .font(VibeType.itemTitle)
                    }
                    .foregroundStyle(VibeColor.card)
                    .frame(maxWidth: .infinity)
                    .frame(height: VibeSpace.buttonHeight)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VibeColor.ink))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)

                if let hint = desc.confirmHint, [.resolve, .complete].contains(primary) {
                    Text(hint)
                        .font(VibeType.micro)
                        .foregroundStyle(VibeColor.inkTertiary)
                }
            }

            if !secondary.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(secondary, id: \.rawValue) { kind in
                        let desc = DisplayMapper.action(kind)
                        Button {
                            trigger(kind, on: current)
                        } label: {
                            Text(desc.title)
                                .font(VibeType.caption)
                                .foregroundStyle(desc.isDestructive ? VibeColor.recordingInk : VibeColor.ink)
                                .frame(maxWidth: .infinity)
                                .frame(height: VibeSpace.compactButtonHeight)
                                .background(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(VibeColor.card)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                .strokeBorder(desc.isDestructive ? VibeColor.recordingInk.opacity(0.35) : VibeColor.hairline, lineWidth: 1)
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(isBusy)
                    }
                }
            }
        }
    }

    private func trigger(_ kind: ItemActionKind, on current: UnifiedItem) {
        VibeFeedback.mediumImpact()
        if kind == .supplement {
            supplementError = nil
            showSupplementSheet = true
            return
        }
        let desc = DisplayMapper.action(kind)
        if desc.isDestructive || desc.confirmHint != nil {
            confirmingAction = kind
        } else {
            Task { await runAction(kind, on: current) }
        }
    }

    private func supplementSheetView(for current: UnifiedItem) -> some View {
        let trimmed = supplementText.trimmingCharacters(in: .whitespacesAndNewlines)
        let recentVoice = vm.serverCommands.filter { ($0.transcriptPreview?.isEmpty == false) }.prefix(3)
        return NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VibeSurfaceCard(accentBorder: VibeColor.decisionInk.opacity(0.28)) {
                        Text(DisplayMapper.action(.supplement).confirmHint ?? "补充后会重新推进，未执行的旧草稿会自动取消。")
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.inkSecondary)
                    }

                    VibeSurfaceCard(padding: 12) {
                        ZStack(alignment: .topLeading) {
                            if supplementText.isEmpty {
                                Text("输入要补充的说明、最新口径或调整要求…")
                                    .font(VibeType.body)
                                    .foregroundStyle(VibeColor.inkTertiary)
                                    .padding(.top, 8)
                                    .padding(.leading, 5)
                            }
                            TextEditor(text: $supplementText)
                                .font(VibeType.body)
                                .foregroundStyle(VibeColor.ink)
                                .scrollContentBackground(.hidden)
                                .frame(minHeight: 120)
                                .disabled(supplementSubmitting)
                        }
                    }

                    if !recentVoice.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("或直接引用刚说过的录音")
                                .font(VibeType.micro)
                                .foregroundStyle(VibeColor.inkTertiary)
                            ForEach(Array(recentVoice), id: \.commandId) { cmd in
                                Button {
                                    VibeFeedback.lightImpact()
                                    Task { await loadFullVoiceTranscript(cmd.commandId) }
                                } label: {
                                    VibeSurfaceCard(
                                        accentBorder: selectedVoiceCommandId == cmd.commandId ? VibeColor.cobalt : nil,
                                        padding: 12
                                    ) {
                                        HStack(spacing: 8) {
                                            Text("“\(cmd.transcriptPreview ?? "")”")
                                                .font(VibeType.caption)
                                                .foregroundStyle(VibeColor.ink)
                                                .lineLimit(2)
                                            Spacer(minLength: 4)
                                            if loadingVoiceId == cmd.commandId {
                                                ProgressView().controlSize(.mini)
                                            }
                                        }
                                    }
                                }
                                .buttonStyle(.plain)
                                .disabled(loadingVoiceId != nil || supplementSubmitting)
                            }
                        }
                    }

                    if let supplementError {
                        Text(supplementError)
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.recordingInk)
                    }

                    Button {
                        Task { await submitSupplement(on: current, text: trimmed) }
                    } label: {
                        HStack(spacing: 8) {
                            if supplementSubmitting { ProgressView().tint(VibeColor.card) }
                            Text(supplementSubmitting ? "正在发送补充…" : "发送补充说明")
                                .font(VibeType.itemTitle)
                        }
                        .foregroundStyle(VibeColor.card)
                        .frame(maxWidth: .infinity)
                        .frame(height: VibeSpace.buttonHeight)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(trimmed.isEmpty || trimmed.count > 2000 || supplementSubmitting ? VibeColor.inkTertiary : VibeColor.ink)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(trimmed.isEmpty || trimmed.count > 2000 || supplementSubmitting)
                }
                .padding(.horizontal, VibeSpace.pageHorizontal)
                .padding(.vertical, 16)
            }
            .background(VibeColor.canvas.ignoresSafeArea())
            .navigationTitle("补充说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showSupplementSheet = false }
                        .foregroundStyle(VibeColor.ink)
                        .disabled(supplementSubmitting)
                }
            }
        }
        .interactiveDismissDisabled(supplementSubmitting)
        .presentationDetents([.medium, .large])
    }

    private func loadFullVoiceTranscript(_ commandId: String) async {
        loadingVoiceId = commandId
        supplementError = nil
        defer { loadingVoiceId = nil }
        do {
            let cmdDetail = try await vm.loadCommandDetail(commandId)
            guard let full = cmdDetail.command.transcriptFull?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !full.isEmpty else {
                selectedVoiceCommandId = nil
                supplementError = "这条录音缺少完整全文，请手动输入补充说明，避免截断遗漏。"
                VibeFeedback.warning()
                return
            }
            supplementText = full
            if full.count > 2000 {
                selectedVoiceCommandId = nil
                supplementError = "这条录音全文共 \(full.count) 字（超过 2000 字上限），请精简编辑后再发送。"
                VibeFeedback.warning()
            } else {
                selectedVoiceCommandId = commandId
                VibeFeedback.success()
            }
        } catch {
            selectedVoiceCommandId = nil
            supplementError = "暂时读取不到这条录音的完整全文，请稍后重试或手动输入。"
            VibeFeedback.warning()
        }
    }

    private func submitSupplement(on current: UnifiedItem, text: String) async {
        supplementSubmitting = true
        supplementError = nil
        defer { supplementSubmitting = false }
        let outcome = await runAction(.supplement, on: current, text: text, sourceCommandId: selectedVoiceCommandId)
        switch outcome {
        case .succeeded:
            if supplementText.trimmingCharacters(in: .whitespacesAndNewlines) == text {
                supplementText = ""
            }
            selectedVoiceCommandId = nil
            showSupplementSheet = false
        case .conflicted(let msg, _):
            supplementError = msg + " 你的补充内容已保留，核对后可重新点击发送。"
        case .failed(let msg):
            supplementError = msg + " 你的补充内容已保留，可稍后重试。"
        }
    }

    @ViewBuilder
    private func stageBreakdownCard(_ stages: StageDisplay) -> some View {
        let rows: [(String, DisplayStatus)] = [
            ("语音接收", stages.audio),
            ("Frank 执行", stages.work),
            ("消息送达", stages.delivery),
            ("业务进展", stages.closure),
        ].compactMap { title, status in
            guard let status else { return nil }
            return (title, status)
        }

        if !rows.isEmpty {
            VibeSurfaceCard(padding: 0) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { VibeHairline(inset: 16) }
                    HStack {
                        Text(row.0)
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.inkSecondary)
                        Spacer()
                        VibeBadge(text: row.1.label, style: row.1.tone.badgeStyle)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
        }
    }

    private func milestonesSection(_ milestones: [ItemMilestone]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("推进时间线")
                .font(VibeType.sectionEyebrow)
                .foregroundStyle(VibeColor.inkSecondary)
            VibeSurfaceCard {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(milestones, id: \.id) { node in
                        HStack(alignment: .top, spacing: 10) {
                            Circle()
                                .fill(node.state == "done" ? VibeColor.ink : (node.state == "current" ? VibeColor.cobalt : VibeColor.hairline))
                                .frame(width: 8, height: 8)
                                .padding(.top, 6)
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(node.title)
                                        .font(VibeType.body)
                                        .foregroundStyle(VibeColor.ink)
                                    Spacer()
                                    if !node.actor.isEmpty {
                                        Text(node.actor)
                                            .font(VibeType.micro)
                                            .foregroundStyle(VibeColor.inkTertiary)
                                    }
                                }
                                if let detailText = node.detail, !detailText.isEmpty {
                                    Text(detailText)
                                        .font(VibeType.caption)
                                        .foregroundStyle(VibeColor.inkSecondary)
                                        .privacySensitive()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func linkedCommandsSection(_ commands: [VoiceCommandSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("关联录音")
                .font(VibeType.sectionEyebrow)
                .foregroundStyle(VibeColor.inkSecondary)
            VibeSurfaceCard(padding: 0) {
                ForEach(Array(commands.enumerated()), id: \.element.commandId) { index, cmd in
                    if index > 0 { VibeHairline(inset: 16) }
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            onSelectCommand(cmd.commandId)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(cmd.transcriptPreview?.isEmpty == false ? "“\(cmd.transcriptPreview!)”" : "查看原始录音记录")
                                    .font(VibeType.body)
                                    .foregroundStyle(VibeColor.ink)
                                    .lineLimit(2)
                                    .privacySensitive()
                                Text(cmd.audioAvailable ? "原音频保留期内" : "已保留文字转写")
                                    .font(VibeType.micro)
                                    .foregroundStyle(VibeColor.inkTertiary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(VibeColor.inkTertiary)
                        }
                        .padding(16)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}
