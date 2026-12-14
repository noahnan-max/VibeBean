import FrankBeanCore
import SwiftUI
import UIKit

/// Foolproof quick dispatch half-sheet: type or use iOS keyboard dictation to ask Frank or create a todo candidate.
struct QuickDispatchSheet: View {
    let vm: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var text = ""
    @State private var mode: QuickDispatchMode = .auto
    @State private var includeDueDate = false
    @State private var dueDate = Calendar.current.date(byAdding: .day, value: 1, to: Date()) ?? Date()
    @State private var sending = false
    @State private var errorMessage: String?
    @State private var result: QuickDispatchResponse?
    @FocusState private var editorFocused: Bool

    private var maxLength: Int { mode == .todo ? 500 : 2000 }
    private var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var measuredLength: Int { mode == .todo ? trimmedText.utf16.count : trimmedText.count }
    private var dueDateString: String? { (mode == .todo && includeDueDate) ? Self.formatDay(dueDate) : nil }
    private var currentFingerprint: String {
        "\(vm.currentGatewayKey ?? "")|dispatch|\(mode.rawValue)|\(dueDateString ?? "")|\(trimmedText)"
    }
    private var pendingRecord: WorkspaceViewModel.PendingDispatchRecord? {
        vm.pendingDispatch(for: currentFingerprint)
    }
    private var outcomeUncertain: Bool { pendingRecord?.uncertain == true }
    private var canSubmit: Bool {
        !sending && !outcomeUncertain && trimmedText.count >= 2 && measuredLength <= maxLength
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let result {
                        resultCard(result)
                    } else {
                        composerSection
                    }
                }
                .padding(.horizontal, VibeSpace.pageHorizontal)
                .padding(.vertical, 16)
            }
            .background(VibeColor.canvas.ignoresSafeArea())
            .navigationTitle("交代给 Frank")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(result == nil ? "取消" : "完成") { dismiss() }
                        .foregroundStyle(VibeColor.ink)
                        .disabled(sending)
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                    editorFocused = true
                }
            }
        }
        .interactiveDismissDisabled(sending)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var composerSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 8) {
                modePill(title: "自动判断", target: .auto)
                modePill(title: "记为待办", target: .todo)
                modePill(title: "只查不建", target: .query)
            }

            VibeSurfaceCard(padding: 12) {
                ZStack(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(placeholderText)
                            .font(VibeType.body)
                            .foregroundStyle(VibeColor.inkTertiary)
                            .padding(.top, 8)
                            .padding(.leading, 5)
                    }
                    TextEditor(text: $text)
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.ink)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 112)
                        .focused($editorFocused)
                        .disabled(sending)
                }
                HStack {
                    Text("可直接点键盘右下角语音输入")
                        .font(VibeType.micro)
                        .foregroundStyle(VibeColor.inkTertiary)
                    Spacer()
                    Text("\(measuredLength)/\(maxLength)")
                        .font(VibeType.micro)
                        .monospacedDigit()
                        .foregroundStyle(measuredLength > maxLength ? VibeColor.recordingInk : VibeColor.inkTertiary)
                }
                .padding(.top, 6)
            }

            if mode == .todo {
                VibeSurfaceCard(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        Toggle("指定截止日期", isOn: $includeDueDate)
                            .font(VibeType.body)
                            .tint(VibeColor.cobalt)
                            .disabled(sending)
                        if includeDueDate {
                            DatePicker("截止日", selection: $dueDate, displayedComponents: .date)
                                .datePickerStyle(.compact)
                                .environment(\.locale, Locale(identifier: "zh_CN"))
                                .disabled(sending)
                        }
                    }
                }
            }

            if outcomeUncertain {
                Text("这条内容上次交办可能已送达 Frank，已拦截重复发送。请先前往飞书私聊核对结果。")
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.recordingInk)
            } else if let errorMessage {
                Text(errorMessage)
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.recordingInk)
            }

            Button {
                VibeFeedback.mediumImpact()
                Task { await submit() }
            } label: {
                HStack(spacing: 8) {
                    if sending {
                        ProgressView().tint(VibeColor.card)
                    }
                    Text(sending ? "正在交给 Frank…" : "发给 Frank")
                        .font(VibeType.itemTitle)
                }
                .foregroundStyle(VibeColor.card)
                .frame(maxWidth: .infinity)
                .frame(height: VibeSpace.buttonHeight)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(canSubmit ? VibeColor.ink : VibeColor.inkTertiary)
                )
            }
            .buttonStyle(.plain)
            .disabled(!canSubmit)
        }
    }

    private func resultCard(_ res: QuickDispatchResponse) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            VibeSurfaceCard(accentBorder: borderFor(res.outcome)) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        FrankAvatarBadge(size: 26)
                        VibeBadge(text: badgeTitle(res.outcome), style: badgeStyle(res.outcome))
                        Spacer()
                    }
                    Text(res.message)
                        .font(VibeType.itemTitle)
                        .foregroundStyle(VibeColor.ink)
                    if let reply = res.reply, !reply.isEmpty {
                        VibeHairline()
                        Text(reply)
                            .font(VibeType.body)
                            .foregroundStyle(VibeColor.inkSecondary)
                            .textSelection(.enabled)
                            .privacySensitive()
                    }
                }
            }

            if (res.outcome == .candidateCardSent || res.outcome == .needsConfirmation),
               let url = URL(string: "feishu://") {
                Button {
                    VibeFeedback.lightImpact()
                    UIApplication.shared.open(url)
                } label: {
                    Text(res.outcome == .candidateCardSent ? "前往飞书点确认入库" : "前往飞书手动核对")
                        .font(VibeType.itemTitle)
                        .foregroundStyle(VibeColor.card)
                        .frame(maxWidth: .infinity)
                        .frame(height: VibeSpace.buttonHeight)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VibeColor.ink))
                }
                .buttonStyle(.plain)
            }

            Button {
                VibeFeedback.lightImpact()
                text = ""
                result = nil
                errorMessage = nil
                editorFocused = true
            } label: {
                Text("再交代一件事")
                    .font(VibeType.itemTitle)
                    .foregroundStyle(VibeColor.ink)
                    .frame(maxWidth: .infinity)
                    .frame(height: VibeSpace.buttonHeight)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(VibeColor.card)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(VibeColor.hairline, lineWidth: 1)
                            )
                    )
            }
            .buttonStyle(.plain)
        }
    }

    private func modePill(title: String, target: QuickDispatchMode) -> some View {
        let active = mode == target
        return Button {
            VibeFeedback.lightImpact()
            mode = target
            errorMessage = nil
        } label: {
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
        .disabled(sending)
    }

    private var placeholderText: String {
        switch mode {
        case .auto: "例如：帮我查一下今天的重点待办，或者提醒我明天十点核对样品进度…"
        case .todo: "例如：明天上午十点前核对新品样品寄出进度…"
        case .query: "例如：上周北美渠道有哪些核心进展？"
        }
    }

    private func badgeTitle(_ outcome: QuickDispatchOutcome) -> String {
        switch outcome {
        case .answered: "Frank 已回复"
        case .candidateCardSent: "已发飞书确认卡"
        case .needsConfirmation: "需在飞书确认"
        case .dryRun: "演练模式"
        }
    }

    private func badgeStyle(_ outcome: QuickDispatchOutcome) -> VibeBadgeStyle {
        switch outcome {
        case .answered: .cobalt
        case .candidateCardSent: .settled
        case .needsConfirmation: .decision
        case .dryRun: .neutral
        }
    }

    private func borderFor(_ outcome: QuickDispatchOutcome) -> Color? {
        switch outcome {
        case .needsConfirmation: VibeColor.decisionInk.opacity(0.35)
        case .candidateCardSent: VibeColor.settledInk.opacity(0.30)
        default: nil
        }
    }

    private func submit() async {
        // Snapshot all submission fields before any await so mid-flight UI edits can never alter the request.
        let submittedText = trimmedText
        let submittedMode = mode
        let submittedDue = dueDateString
        let fingerprint = currentFingerprint
        guard !sending, submittedText.count >= 2 else { return }
        if vm.pendingDispatch(for: fingerprint)?.uncertain == true { return }

        errorMessage = nil
        sending = true
        editorFocused = false
        defer { sending = false }

        let key: String
        if let existing = vm.pendingDispatch(for: fingerprint) {
            if existing.uncertain { return }
            // Check server receipt first before retrying after a timeout so confirmation cards are never duplicated.
            do {
                let receipt = try await vm.checkDispatchReceipt(existing.idempotencyKey)
                result = receipt
                vm.clearPendingDispatch(for: fingerprint)
                VibeFeedback.success()
                return
            } catch let err as MobileAPIError {
                switch err {
                case .http(404, _):
                    break // Definitely never reached server; safe to retry with the same key.
                case .conflict(let code, _) where code == "ACTION_OUTCOME_UNKNOWN" || code == "ACTION_IN_PROGRESS":
                    vm.savePendingDispatch(.init(idempotencyKey: existing.idempotencyKey, uncertain: true), for: fingerprint)
                    VibeFeedback.warning()
                    errorMessage = "上次交办可能已送达 Frank，请先在飞书核对结果，避免重复发送确认卡。"
                    return
                default:
                    VibeFeedback.warning()
                    errorMessage = "暂时无法核对上次交办结果，请稍后再试或前往飞书查看。"
                    return
                }
            } catch {
                VibeFeedback.warning()
                errorMessage = "暂时连不上 Frank 服务，请稍后重试核对上次结果。"
                return
            }
            key = existing.idempotencyKey
        } else {
            key = "dsp_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            vm.savePendingDispatch(.init(idempotencyKey: key, uncertain: false), for: fingerprint)
        }

        do {
            let response = try await vm.quickDispatch(
                text: submittedText,
                mode: submittedMode,
                dueDate: submittedDue,
                idempotencyKey: key
            )
            result = response
            vm.clearPendingDispatch(for: fingerprint)
            if response.outcome == .needsConfirmation {
                VibeFeedback.warning()
            } else {
                VibeFeedback.success()
            }
        } catch let err as MobileAPIError {
            VibeFeedback.warning()
            switch err {
            case .conflict(let code, _) where code == "ACTION_OUTCOME_UNKNOWN" || code == "ACTION_IN_PROGRESS":
                vm.savePendingDispatch(.init(idempotencyKey: key, uncertain: true), for: fingerprint)
                errorMessage = "上次交办可能已送达 Frank，请先在飞书核对结果，避免重复发送确认卡。"
            case .http(let status, let code) where status == 400 && code == "TEXT_TOO_LONG_FOR_TODO":
                vm.clearPendingDispatch(for: fingerprint)
                errorMessage = "待办说明请控制在 500 字以内，方便在飞书确认卡中清晰展示。"
            case .http(let status, _) where status == 401 || status == 403:
                vm.clearPendingDispatch(for: fingerprint)
                errorMessage = "当前连接没有交办权限或授权已失效，请在「设置」重新扫码连接。"
            case .privateContent:
                vm.clearPendingDispatch(for: fingerprint)
                errorMessage = "返回内容包含受保护字段，已安全拦截。"
            default:
                errorMessage = "请求未能确认完成，再次点击「发给 Frank」会先自动核对上次结果，避免重复发送。"
            }
        } catch {
            VibeFeedback.warning()
            errorMessage = "暂时连不上 Frank 服务，再次点击「发给 Frank」会先核对上次结果，避免重复发送。"
        }
    }

    private static func formatDay(_ date: Date) -> String {
        // Use the same local calendar components as DatePicker so the chosen date never drifts across timezones.
        let comps = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
    }
}
