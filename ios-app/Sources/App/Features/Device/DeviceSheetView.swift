import FrankBeanCore
import SwiftUI

/// Half-sheet hardware companion panel ("我的录音豆"): battery, mode toggle, discovery & settings shortcut.
struct DeviceSheetView: View {
    let vm: WorkspaceViewModel
    private var bean: BeanBLEManager { vm.bean }
    private var isPaired: Bool { vm.isPaired }
    private var isOffline: Bool { vm.isOffline }
    let onOpenSettings: () -> Void
    let onOpenOnboarding: () -> Void
    @Environment(\.dismiss) private var dismiss

    private var machine: CommandStateMachine { bean.store.machine }
    private var connected: Bool { machine.connection == .ready }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if bean.released {
                        BLEHandoverCard(bean: bean, showSettings: true)
                    } else {
                        statusHeader
                        if connected { batteryCards }
                        if !bean.candidates.isEmpty { candidateList }
                    }
                    if isPaired { CaptureModePicker(vm: vm) }
                    if bean.minutesStore.routing.destination == .frankAI { modeSelector }
                    if !bean.released { BLEHandoverCard(bean: bean, showSettings: true) }
                    quickLinks
                }
                .padding(.horizontal, VibeSpace.pageHorizontal)
                .padding(.vertical, 16)
            }
            .background(VibeColor.canvas.ignoresSafeArea())
            .overlay(alignment: .bottom) {
                if let banner = vm.bannerMessage {
                    Text(banner)
                        .font(VibeType.caption).foregroundStyle(VibeColor.toastForeground)
                        .padding(12).background(RoundedRectangle(cornerRadius: 16).fill(VibeColor.toastBackground))
                        .padding(.horizontal, VibeSpace.pageHorizontal).padding(.bottom, 12)
                        .allowsHitTesting(false)
                }
            }
            .navigationTitle("我的录音豆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .foregroundStyle(VibeColor.ink)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private var statusHeader: some View {
        VibeSurfaceCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    BeanGlyph(
                        state: connected ? (bean.isRecording ? .recording : .ready) : (bean.scanning || machine.connection == .connecting ? .connecting : .disconnected),
                        size: 28
                    )
                    VStack(alignment: .leading, spacing: 3) {
                        Text(headerTitle)
                            .font(VibeType.itemTitle)
                            .foregroundStyle(VibeColor.ink)
                        Text(headerSubtitle)
                            .font(VibeType.caption)
                            .foregroundStyle(VibeColor.inkSecondary)
                    }
                    Spacer(minLength: 0)
                    if bean.scanning || machine.connection == .connecting {
                        ProgressView()
                    }
                }
                if !connected && !bean.scanning && machine.connection != .connecting {
                    Button {
                        VibeFeedback.lightImpact()
                        bean.connect()
                    } label: {
                        Text(machine.recorderIdentity == nil ? "查找附近的录音豆" : "重新连接录音豆")
                            .font(VibeType.itemTitle)
                            .foregroundStyle(VibeColor.card)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(VibeColor.ink))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private var batteryCards: some View {
        HStack(spacing: 12) {
            batteryTile(title: "录音豆电量", percent: bean.battery, charging: bean.charging)
            batteryTile(title: "充电盒电量", percent: bean.caseBattery, charging: bean.caseCharging)
        }
    }

    private func batteryTile(title: String, percent: Int?, charging: Bool) -> some View {
        VibeSurfaceCard(padding: 14) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(percent.map { "\($0)%" } ?? "—")
                        .font(.system(size: 24, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(VibeColor.ink)
                    if charging {
                        Text("充电中")
                            .font(VibeType.micro)
                            .foregroundStyle(VibeColor.settledInk)
                    }
                }
                Text(title)
                    .font(VibeType.caption)
                    .foregroundStyle(VibeColor.inkSecondary)
            }
        }
    }

    private var candidateList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("发现附近的录音豆")
                .font(VibeType.sectionEyebrow)
                .foregroundStyle(VibeColor.inkSecondary)
            VibeSurfaceCard(padding: 0) {
                ForEach(Array(bean.candidates.enumerated()), id: \.element.id) { index, device in
                    if index > 0 { VibeHairline(inset: 16) }
                    Button {
                        VibeFeedback.mediumImpact()
                        bean.confirm(device.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(device.name)
                                    .font(VibeType.itemTitle)
                                    .foregroundStyle(VibeColor.ink)
                                Text("点击确认绑定，之后会自动回连")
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
    }

    private var modeSelector: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("控 AI 的录音用途")
                .font(VibeType.sectionEyebrow)
                .foregroundStyle(VibeColor.inkSecondary)
            VibeSurfaceCard {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("录音用途", selection: Binding(
                        get: { machine.mode },
                        set: { value in
                            VibeFeedback.lightImpact()
                            do {
                                try bean.store.update { $0.mode = value }
                                bean.routingChanged()
                            } catch { vm.showBanner("切换未保存，请检查手机存储空间后重试") }
                        }
                    )) {
                        Text("交给 Frank").tag(BeanMode.command)
                        Text("只做本地记录").tag(BeanMode.note)
                    }
                    .pickerStyle(.segmented)
                    .disabled(machine.recording != nil)

                    Text(machine.mode == .command
                         ? "按一下说话，再按一下自动交给 Frank 处理。短于 1.5 秒自动略过，超过 3 分钟自动转为普通记录。"
                         : "只保存本地转写归档，不打扰 Frank；随时可在「录音」里把某段转交给 Frank。")
                        .font(VibeType.caption)
                        .foregroundStyle(VibeColor.inkSecondary)
                }
            }
        }
    }

    private var quickLinks: some View {
        VibeSurfaceCard(padding: 0) {
            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onOpenSettings() }
            } label: {
                HStack {
                    Text("服务连接与诊断")
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.ink)
                    Spacer()
                    Text(isPaired ? (isOffline ? "离线" : "已连接") : "未连接")
                        .font(VibeType.caption)
                        .foregroundStyle(isPaired && !isOffline ? VibeColor.settledInk : VibeColor.decisionInk)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(VibeColor.inkTertiary)
                }
                .padding(16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            VibeHairline(inset: 16)

            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { onOpenOnboarding() }
            } label: {
                HStack {
                    Text("查看连接向导")
                        .font(VibeType.body)
                        .foregroundStyle(VibeColor.ink)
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

    private var headerTitle: String {
        if bean.scanning { return "正在查找录音豆" }
        if !bean.candidates.isEmpty { return "请确认你的录音豆" }
        if connected, let rec = bean.minutesStore.machine.recording { return rec.paused ? "录音已暂停" : "正在录音" }
        if connected, let rec = machine.recording { return rec.paused ? "录音已暂停" : "正在录音" }
        if machine.connection == .connecting { return "正在连接录音豆" }
        return connected ? "录音豆已就绪" : "录音豆未连接"
    }

    private var headerSubtitle: String {
        if let msg = bean.message, !connected { return msg }
        if connected { return "锁屏按一下即可直接说话，松手停录自动取回。" }
        return "把录音豆取出充电盒并靠近手机。"
    }
}
