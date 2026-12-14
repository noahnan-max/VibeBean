import FrankBeanCore
import SwiftUI
import UIKit

/// 30-second three-step foolproof setup wizard:
/// 1) Wake & connect Bean (with Feishu Bluetooth conflict tip)
/// 2) Scan one-time QR from Frank desktop (with paste fallback)
/// 3) Ready to press & speak
struct OnboardingView: View {
    let vm: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss

    @State private var step: Step = .bean
    @State private var showScanner = false
    @State private var pairingInFlight = false
    @State private var errorMessage: String?

    enum Step: Int, CaseIterable {
        case bean = 0
        case pair = 1
        case ready = 2

        var title: String {
            switch self {
            case .bean: "连接录音豆"
            case .pair: "扫码连上 Frank"
            case .ready: "可以开始说话了"
            }
        }
    }

    private var beanConnected: Bool { vm.bean.store.machine.connection == .ready }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                stepIndicator
                    .padding(.horizontal, VibeSpace.pageHorizontal)
                    .padding(.top, 12)
                    .padding(.bottom, 16)

                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        switch step {
                        case .bean: beanStep
                        case .pair: pairStep
                        case .ready: readyStep
                        }
                    }
                    .padding(.horizontal, VibeSpace.pageHorizontal)
                    .padding(.bottom, 28)
                }

                VibeHairline()
                footerBar
                    .padding(.horizontal, VibeSpace.pageHorizontal)
                    .padding(.vertical, 14)
                    .background(VibeColor.canvas)
            }
            .background(VibeColor.canvas.ignoresSafeArea())
            .navigationTitle("连接向导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后再说") { dismiss() }
                        .foregroundStyle(VibeColor.inkSecondary)
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { code in
                    Task { await submitPairingCode(code) }
                }
            }
            .onAppear {
                if beanConnected && !vm.isPaired {
                    step = .pair
                } else if beanConnected && vm.isPaired {
                    step = .ready
                }
            }
        }
    }

    private var stepIndicator: some View {
        HStack(spacing: 6) {
            ForEach(Step.allCases, id: \.rawValue) { item in
                Capsule(style: .continuous)
                    .fill(item.rawValue <= step.rawValue ? VibeColor.ink : VibeColor.hairline)
                    .frame(height: 3.5)
            }
        }
        .accessibilityLabel("第 \(step.rawValue + 1) 步，共 3 步：\(step.title)")
    }

    private var beanStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            DoubleBezelCard(darkObsidian: true) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        BeanGlyph(state: beanConnected ? .ready : (vm.bean.scanning ? .connecting : .disconnected), size: 26)
                        Text(beanConnected ? "录音豆已连上" : "第一步：唤醒你的录音豆")
                            .font(VibeType.sheetTitle)
                            .foregroundStyle(VibeColor.obsidianInk)
                    }
                    Text(beanConnected
                         ? "现在手机已经接管录音豆，锁屏时直接按一下就能说话。"
                         : "把录音豆从充电盒拿出来靠近手机，然后点下方按钮搜索连接。")
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.obsidianMuted)
                }
            }

            if !beanConnected {
                VibeSurfaceCard(accentBorder: VibeColor.decisionInk.opacity(0.28)) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("小提示：防止被飞书抢占蓝牙")
                            .font(VibeType.itemTitle)
                            .foregroundStyle(VibeColor.ink)
                        Text("如果手机里的飞书以前连过这颗录音豆，建议先在系统设置里关掉飞书的蓝牙权限，避免两边抢连。")
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.inkSecondary)
                        Button {
                            VibeFeedback.lightImpact()
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        } label: {
                            Text("打开系统设置检查")
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.cobalt)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !vm.bean.candidates.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("发现附近的录音豆")
                        .font(VibeType.sectionEyebrow)
                        .foregroundStyle(VibeColor.inkSecondary)
                    VibeSurfaceCard(padding: 0) {
                        ForEach(Array(vm.bean.candidates.enumerated()), id: \.element.id) { idx, device in
                            if idx > 0 { VibeHairline(inset: 16) }
                            Button {
                                VibeFeedback.mediumImpact()
                                vm.bean.confirm(device.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(device.name)
                                            .font(VibeType.itemTitle)
                                            .foregroundStyle(VibeColor.ink)
                                        Text("点击绑定这颗录音豆")
                                            .font(VibeType.caption)
                                            .foregroundStyle(VibeColor.inkSecondary)
                                    }
                                    Spacer()
                                    Text("连接")
                                        .font(VibeType.caption)
                                        .foregroundStyle(VibeColor.cobalt)
                                }
                                .padding(16)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            } else if !beanConnected {
                Button {
                    VibeFeedback.mediumImpact()
                    vm.bean.connect()
                } label: {
                    HStack(spacing: 8) {
                        if vm.bean.scanning || vm.bean.store.machine.connection == .connecting {
                            ProgressView()
                                .tint(VibeColor.card)
                        }
                        Text(vm.bean.scanning ? "正在查找附近录音豆…" : "查找并连接录音豆")
                            .font(VibeType.itemTitle)
                    }
                    .foregroundStyle(VibeColor.card)
                    .frame(maxWidth: .infinity)
                    .frame(height: VibeSpace.buttonHeight)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VibeColor.ink))
                }
                .buttonStyle(.plain)
                .disabled(vm.bean.scanning || vm.bean.store.machine.connection == .connecting)
            }

            if let msg = vm.bean.message, !beanConnected {
                Text(msg)
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.inkSecondary)
            }
        }
    }

    private var pairStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            DoubleBezelCard(darkObsidian: true) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        FrankAvatarBadge(size: 28)
                        Text(vm.isPaired ? "已连上 Frank 服务" : "第二步：扫码连上 Frank")
                            .font(VibeType.sheetTitle)
                            .foregroundStyle(VibeColor.obsidianInk)
                    }
                    Text(vm.isPaired
                         ? "你的手机已经和 Mac mini 上的 Frank 建立了加密连接，随时同步任务和录音。"
                         : "打开电脑上的 Frank 工作台，点击顶部「连接手机」生成一次性二维码，用下面按钮一扫即可。")
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.obsidianMuted)
                }
            }

            Button {
                VibeFeedback.mediumImpact()
                errorMessage = nil
                showScanner = true
            } label: {
                HStack(spacing: 8) {
                    if pairingInFlight {
                        ProgressView().tint(VibeColor.card)
                    } else {
                        Image(systemName: "qrcode.viewfinder")
                    }
                    Text(vm.isPaired ? "重新扫码连接" : "扫描电脑端配对码")
                        .font(VibeType.itemTitle)
                }
                .foregroundStyle(VibeColor.card)
                .frame(maxWidth: .infinity)
                .frame(height: VibeSpace.buttonHeight)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VibeColor.ink))
            }
            .buttonStyle(.plain)
            .disabled(pairingInFlight)

            VibeSurfaceCard {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("或者直接粘贴配对信息")
                            .font(VibeType.itemTitle)
                            .foregroundStyle(VibeColor.ink)
                        Text("如果刚刚在电脑复制了配对口令或链接")
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.inkSecondary)
                    }
                    Spacer()
                    PasteButton(payloadType: String.self) { values in
                        guard let raw = values.first else { return }
                        Task { await submitPairingCode(raw) }
                    }
                    .labelStyle(.titleOnly)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.recordingInk)
            }
        }
    }

    private var readyStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            DoubleBezelCard(darkObsidian: true) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        BeanGlyph(state: .ready, size: 26)
                        Text("准备好了，说出去就行")
                            .font(VibeType.sheetTitle)
                            .foregroundStyle(VibeColor.obsidianInk)
                    }
                    Text("以后不需要打开 App。随时按一下录音豆说出安排，再按一下停录，VibeBean 会自动取回并交给 Frank 跟进。")
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.obsidianMuted)
                }
            }

            VibeSurfaceCard(padding: 0) {
                statusRow(title: "录音豆连接", ok: beanConnected, okText: "已就绪", pendingText: "稍后连接")
                VibeHairline(inset: 16)
                statusRow(title: "Frank 服务", ok: vm.isPaired, okText: "已连接", pendingText: "尚未扫码")
            }

            VibeSurfaceCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("试着这样说一句")
                        .font(VibeType.micro)
                        .foregroundStyle(VibeColor.inkTertiary)
                    Text("“帮我记一下，明天上午十点前确认新品样品寄出进度。”")
                        .font(VibeType.itemTitle)
                        .foregroundStyle(VibeColor.ink)
                    Text("短于 1.5 秒的误触会自动略过，放心使用。")
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.inkSecondary)
                }
            }
        }
    }

    private func statusRow(title: String, ok: Bool, okText: String, pendingText: String) -> some View {
        HStack {
            Text(title)
                .font(VibeType.body)
                .foregroundStyle(VibeColor.ink)
            Spacer()
            VibeBadge(text: ok ? okText : pendingText, style: ok ? .settled : .decision)
        }
        .padding(16)
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            if step != .bean {
                Button {
                    VibeFeedback.lightImpact()
                    withAnimation(VibeMotion.snappy) {
                        step = Step(rawValue: step.rawValue - 1) ?? .bean
                    }
                } label: {
                    Text("上一步")
                        .font(VibeType.itemTitle)
                        .foregroundStyle(VibeColor.ink)
                        .frame(width: 96, height: VibeSpace.buttonHeight)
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

            Button {
                VibeFeedback.mediumImpact()
                if step == .ready {
                    dismiss()
                } else {
                    withAnimation(VibeMotion.snappy) {
                        step = Step(rawValue: step.rawValue + 1) ?? .ready
                    }
                }
            } label: {
                Text(nextButtonTitle)
                    .font(VibeType.itemTitle)
                    .foregroundStyle(VibeColor.card)
                    .frame(maxWidth: .infinity)
                    .frame(height: VibeSpace.buttonHeight)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(VibeColor.ink))
            }
            .buttonStyle(.plain)
        }
    }

    private var nextButtonTitle: String {
        switch step {
        case .bean: beanConnected ? "下一步" : "先跳过，连接服务"
        case .pair: vm.isPaired ? "下一步" : "稍后再扫码"
        case .ready: "进入 VibeBean"
        }
    }

    private func submitPairingCode(_ raw: String) async {
        errorMessage = nil
        pairingInFlight = true
        defer { pairingInFlight = false }
        do {
            try await vm.applyScannedPairing(raw)
            VibeFeedback.success()
            vm.showBanner("已连上 Frank 服务")
            withAnimation(VibeMotion.snappy) {
                step = .ready
            }
        } catch is CancellationError {
            return
        } catch {
            VibeFeedback.warning()
            errorMessage = "二维码无效或已过期，请在电脑端重新生成后再扫。"
        }
    }
}
