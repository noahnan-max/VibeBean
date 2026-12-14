import FrankBeanCore
import SwiftUI
import UserNotifications

/// Consumer-clean Settings with one-tap QR re-pair & tucked-away manual connection diagnostics.
struct SettingsView: View {
    let vm: WorkspaceViewModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage(FailureNotice.preference) private var notify = false

    @State private var showScanner = false
    @State private var pairingInFlight = false
    @State private var showDiagnostics = false
    @State private var address = ""
    @State private var deviceId = ""
    @State private var secret = ""
    @State private var message: String?
    @State private var healthy: String?
    @State private var checking = false

    private var uploader: TwoStageUploader { vm.bean.uploader }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Frank 服务连接")
                                .font(VibeType.itemTitle)
                                .foregroundStyle(VibeColor.ink)
                            Text(connectionSummary)
                                .font(VibeType.caption)
                                .foregroundStyle(VibeColor.inkSecondary)
                        }
                        Spacer()
                        VibeBadge(
                            text: !vm.isPaired ? "未连接" : (vm.authExpired ? "授权已失效" : (vm.isOffline ? "离线" : "在线")),
                            style: !vm.isPaired ? .neutral : (vm.authExpired ? .danger : (vm.isOffline ? .decision : .settled))
                        )
                    }
                    .padding(.vertical, 4)

                    Button {
                        VibeFeedback.lightImpact()
                        message = nil
                        showScanner = true
                    } label: {
                        HStack {
                            Label(vm.isPaired ? "重新扫码连接" : "扫码连接 Frank", systemImage: "qrcode.viewfinder")
                                .foregroundStyle(VibeColor.cobalt)
                            Spacer()
                            if pairingInFlight { ProgressView() }
                        }
                    }
                    .disabled(pairingInFlight)
                } footer: {
                    Text("在电脑端 Frank 工作台点「连接手机」生成一次性二维码，扫一下即可完成加密配对。")
                }

                Section {
                    Toggle("仅在发送异常时提醒我", isOn: Binding(get: { notify }, set: setNotifications))
                } footer: {
                    Text("日常处理成功时保持静默。系统通知不会显示录音原文。")
                }

                Section {
                    HStack {
                        Text("最近同步")
                        Spacer()
                        Text(vm.updatedLabel ?? "尚未同步")
                            .foregroundStyle(.secondary)
                    }
                    Button("清空手机端离线缓存", role: .destructive) {
                        VibeFeedback.warning()
                        Task { await vm.clearCache() }
                    }
                } header: {
                    Text("数据与缓存")
                } footer: {
                    Text("只清除手机上的任务快照缓存，不会删除录音豆原件或 Frank 后台数据。")
                }

                Section {
                    DisclosureGroup("连接诊断与手动配置", isExpanded: $showDiagnostics) {
                        HStack {
                            Label("粘贴配对信息", systemImage: "doc.on.clipboard")
                            Spacer()
                            PasteButton(payloadType: String.self) { strings in
                                guard let value = strings.first else { return }
                                if let pairing = try? JSONDecoder().decode(Pairing.self, from: Data(value.utf8)) {
                                    fill(pairing)
                                } else {
                                    Task { await exchangeCode(value) }
                                }
                            }
                        }

                        VStack(alignment: .leading) {
                            Text("服务地址").font(.subheadline)
                            TextField("https://…", text: $address)
                                .keyboardType(.URL)
                                .privacySensitive()
                        }
                        VStack(alignment: .leading) {
                            Text("设备编号").font(.subheadline)
                            TextField("设备 ID", text: $deviceId)
                                .privacySensitive()
                        }
                        VStack(alignment: .leading) {
                            Text("安全密钥").font(.subheadline)
                            SecureField("64 位小写十六进制", text: $secret)
                                .privacySensitive()
                        }

                        Button {
                            Task { await check() }
                        } label: {
                            HStack {
                                Label("测试服务连通性", systemImage: "stethoscope")
                                Spacer()
                                if checking { ProgressView() }
                            }
                        }
                        .disabled(checking)

                        Button("保存手动配置") {
                            saveManual()
                        }
                        .disabled(checking)
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                    if let healthy {
                        Text(healthy).foregroundStyle(.secondary)
                    }
                    if let message {
                        Text(message).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { code in
                    Task { await exchangeCode(code) }
                }
            }
            .onAppear {
                if let existing = uploader.pairing { fill(existing) }
            }
            .onChange(of: address) { _, _ in healthy = nil }
        }
    }

    private var connectionSummary: String {
        guard let pairing = uploader.pairing else { return "尚未配对 Mac mini 服务" }
        return pairing.baseURL.host ?? pairing.baseURL.absoluteString
    }

    private func fill(_ pairing: Pairing) {
        address = pairing.baseURL.absoluteString
        deviceId = pairing.deviceId
        secret = pairing.deviceSecret
        healthy = nil
        message = nil
    }

    private func exchangeCode(_ raw: String) async {
        message = nil
        healthy = nil
        pairingInFlight = true
        defer { pairingInFlight = false }
        do {
            try await vm.applyScannedPairing(raw)
            if let current = uploader.pairing { fill(current) }
            VibeFeedback.success()
            vm.showBanner("已更新 Frank 服务连接")
            dismiss()
        } catch is CancellationError {
            return
        } catch {
            VibeFeedback.warning()
            message = "配对码无效或已过期，请在电脑端重新生成后再试。"
        }
    }

    private func saveManual() {
        message = nil
        let trim = CharacterSet.whitespacesAndNewlines
        do {
            let pairing = try Pairing(
                address: address.trimmingCharacters(in: trim),
                deviceId: deviceId.trimmingCharacters(in: trim),
                deviceSecret: secret.trimmingCharacters(in: trim)
            )
            try vm.saveManualPairing(pairing)
            VibeFeedback.success()
            vm.showBanner("已保存手动连接配置")
            dismiss()
        } catch BeanIssue.pairing {
            message = "请检查服务地址、设备编号和 64 位安全密钥。"
        } catch {
            message = "本机钥匙串写入失败，请解锁手机后重试。"
        }
    }

    private func check() async {
        healthy = nil
        message = nil
        checking = true
        defer { checking = false }
        let target = address
        do {
            let adapter = try await uploader.checkHealth(address: target.trimmingCharacters(in: .whitespacesAndNewlines))
            if address == target {
                healthy = adapter == "dry_run" ? "服务在线（当前为演练模式）。" : "服务在线，连接正常。"
            }
        } catch BeanIssue.pairing {
            message = "请先填写有效的服务地址。"
        } catch {
            message = "服务暂未响应，请检查地址和当前网络。"
        }
    }

    private func setNotifications(_ enabled: Bool) {
        guard enabled else { notify = false; return }
        Task {
            notify = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])) == true
            if !notify { message = "请在系统设置中允许 VibeBean 发送通知。" }
        }
    }
}
