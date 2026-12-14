import FrankBeanCore
import Observation
import SwiftUI
import UIKit

@MainActor @Observable
final class WorkspaceViewModel {
    struct UndoToast: Equatable {
        let id: UUID
        let message: String
        let itemRef: String
        let undoAction: ItemActionKind
        let updatedItem: UnifiedItem
        let gatewayKey: String
        let pairingToken: UInt64
    }

    struct PendingDispatchRecord: Equatable {
        let idempotencyKey: String
        var uncertain: Bool
    }

    enum ActionOutcome {
        case succeeded(ItemActionResponse)
        case conflicted(message: String, refreshedItem: UnifiedItem?)
        case failed(message: String)
    }

    let bean: BeanBLEManager
    private let cacheDirectory: URL
    private let pairingGate = PairingOperationGate()

    private(set) var cache: LocalCacheStore?
    private(set) var snapshot: LocalCacheSnapshot?
    private(set) var capabilities: CapabilitiesResponse?
    private(set) var isRefreshing = false
    private(set) var isOffline = false
    private(set) var authExpired = false
    private(set) var cacheBindFailed = false
    private(set) var lastError: String?
    private(set) var bannerMessage: String?
    private(set) var undoToast: UndoToast?
    private(set) var inFlightItemRefs: Set<String> = []
    private(set) var pendingDispatches: [String: PendingDispatchRecord] = [:]

    private var pollTask: Task<Void, Never>?
    private var boundGatewayKey: String?
    private var lastSceneActive = true

    init(bean: BeanBLEManager, directory: URL) {
        self.bean = bean
        self.cacheDirectory = directory
        let key = bean.uploader.pairing?.gatewayKey
        if let store = try? LocalCacheStore(directory: directory, gatewayKey: key) {
            self.cache = store
            self.boundGatewayKey = key
        } else {
            self.cache = nil
            self.boundGatewayKey = nil
        }
        Task { await loadCachedSnapshot() }
    }

    var isPaired: Bool { bean.uploader.pairing != nil }

    var currentGatewayKey: String? { bean.uploader.pairing?.gatewayKey }

    var canOperateTasks: Bool { capabilities?.features.taskActions == true && !isOffline && !authExpired }

    var canQuickDispatch: Bool { capabilities?.features.quickDispatch == true && !isOffline && !authExpired }

    var sourceStatus: SourceStatus? {
        snapshot?.sourceStatus ?? snapshot?.home?.sourceStatus
    }

    var coverageNotice: String? {
        if isOffline { return "当前离线，录音会先保存在手机，联网后自动发出。" }
        if let status = sourceStatus { return DisplayMapper.coverage(status) }
        return nil
    }

    var updatedLabel: String? {
        guard let cachedAt = snapshot?.cachedAt else { return nil }
        return DisplayMapper.updatedAt(cachedAt)
    }

    var decisionItems: [UnifiedItem] {
        let items = allItems.filter { $0.bucket == .decision }
        if !items.isEmpty { return items }
        return snapshot?.home?.decisionItems ?? []
    }

    var activeAndWaitingItems: [UnifiedItem] {
        let items = allItems.filter { $0.bucket == .active || $0.bucket == .waiting }
        if !items.isEmpty { return items }
        return snapshot?.home?.activeItems ?? []
    }

    var allItems: [UnifiedItem] {
        if let items = snapshot?.items, !items.isEmpty { return items }
        guard let home = snapshot?.home else { return [] }
        var seen = Set<String>()
        return (home.decisionItems + home.activeItems).filter { seen.insert($0.itemRef).inserted }
    }

    var serverCommands: [VoiceCommandSummary] {
        if let commands = snapshot?.commands, !commands.isEmpty { return commands }
        return snapshot?.home?.recentCommands ?? []
    }

    var approvalSummary: ApprovalSummary? {
        snapshot?.home?.approvalSummary
    }

    private func publishSnapshot(_ candidate: LocalCacheSnapshot?) {
        guard let activeKey = currentGatewayKey,
              let candidate,
              candidate.gatewayKey == activeKey,
              boundGatewayKey == activeKey else {
            snapshot = nil
            return
        }
        snapshot = candidate
    }

    private func ensureCacheReady(for targetKey: String?) async -> Bool {
        if cache == nil {
            if let created = try? LocalCacheStore(directory: cacheDirectory, gatewayKey: targetKey) {
                cache = created
                boundGatewayKey = targetKey
                cacheBindFailed = false
                return true
            }
            cacheBindFailed = targetKey != nil
            snapshot = nil
            if targetKey != nil {
                lastError = "本地缓存初始化失败，请确认手机已解锁并有足够存储空间。"
            }
            return false
        }

        guard boundGatewayKey != targetKey else {
            cacheBindFailed = false
            return true
        }

        // Immediately drop any visible snapshot from the previous gateway before rebinding.
        snapshot = nil
        do {
            try await cache?.bind(gatewayKey: targetKey)
            boundGatewayKey = targetKey
            cacheBindFailed = false
            return true
        } catch {
            // Do NOT update boundGatewayKey or fall back to old gateway snapshot.
            cacheBindFailed = true
            snapshot = nil
            lastError = "切换服务缓存失败，请检查手机剩余空间后重试。"
            return false
        }
    }

    func handleScenePhase(_ phase: ScenePhase) {
        lastSceneActive = (phase == .active)
        if phase == .active {
            bean.resumeForeground()
            bean.minutesUploader.wake()
            startPolling()
            Task { await refreshNow() }
        } else {
            stopPolling()
        }
    }

    func onPairingChanged() {
        bean.minutesUploader.onPairingChanged(bean.uploader.pairing)
        bean.routingChanged()
        let targetKey = currentGatewayKey
        snapshot = nil
        capabilities = nil
        undoToast = nil
        pendingDispatches.removeAll()
        isOffline = false
        authExpired = false
        lastError = nil
        cacheBindFailed = false
        Task {
            let ready = await ensureCacheReady(for: targetKey)
            guard targetKey == currentGatewayKey else { return }
            guard ready else {
                stopPolling()
                return
            }
            let cached = try? await cache?.snapshot()
            publishSnapshot(cached)
            if targetKey != nil {
                await refreshNow()
                if lastSceneActive { startPolling() }
            } else {
                stopPolling()
            }
        }
    }

    func startPolling() {
        guard pollTask == nil, isPaired else { return }
        pollTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refreshNow(silent: true)
                let interval = self.snapshot.map {
                    SyncCoordinator.recommendedPollInterval(for: $0, localCommands: self.bean.store.machine.commands)
                } ?? 10
                try? await Task.sleep(for: .seconds(interval))
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    func loadCachedSnapshot() async {
        let targetKey = currentGatewayKey
        guard await ensureCacheReady(for: targetKey), targetKey == currentGatewayKey else { return }
        let cached = try? await cache?.snapshot()
        publishSnapshot(cached)
    }

    func refreshNow(silent: Bool = false) async {
        guard let pairing = bean.uploader.pairing else {
            snapshot = nil
            capabilities = nil
            boundGatewayKey = nil
            authExpired = false
            cacheBindFailed = false
            return
        }
        let targetKey = pairing.gatewayKey
        guard await ensureCacheReady(for: targetKey), let cache, targetKey == currentGatewayKey else {
            snapshot = nil
            return
        }
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let api = MobileAPIV2(pairing: pairing)
        let coordinator = SyncCoordinator(transport: api, cache: cache)
        do {
            if let caps = try? await api.capabilities(), targetKey == currentGatewayKey {
                capabilities = caps
            }
            _ = try await coordinator.refreshHome()
            let updated = try await coordinator.sync()
            guard targetKey == currentGatewayKey else { return }
            publishSnapshot(updated)
            isOffline = false
            authExpired = false
            lastError = nil
        } catch is CancellationError {
            return
        } catch let error as MobileAPIError {
            guard targetKey == currentGatewayKey else { return }
            switch error {
            case .http(let status, _) where status == 401 || status == 403:
                isOffline = false
                authExpired = true
                capabilities = nil
                lastError = "连接授权已失效，请前往「设置」重新扫码连接。"
            case .privateContent:
                lastError = "服务端返回异常内容，已安全拦截。"
            default:
                if !silent { lastError = "暂时无法同步最新进展，已保留上次记录。" }
            }
            let cached = try? await cache.snapshot()
            publishSnapshot(cached)
        } catch {
            guard targetKey == currentGatewayKey else { return }
            isOffline = true
            if !silent { lastError = "暂时连不上 Frank 服务，已为你保留离线记录。" }
            let cached = try? await cache.snapshot()
            publishSnapshot(cached)
        }
    }

    func loadItemDetail(_ itemRef: String) async throws -> ItemDetailResponse {
        guard let pairing = bean.uploader.pairing else { throw BeanIssue.pairing }
        return try await MobileAPIV2(pairing: pairing).itemDetail(itemRef)
    }

    func loadCommandDetail(_ commandId: String) async throws -> CommandDetailResponse {
        guard let pairing = bean.uploader.pairing else { throw BeanIssue.pairing }
        return try await MobileAPIV2(pairing: pairing).commandDetail(commandId)
    }

    @discardableResult
    func performAction(
        item: UnifiedItem,
        detail: ItemDetailResponse? = nil,
        action: ItemActionKind,
        note: String? = nil,
        text: String? = nil,
        reason: String? = nil,
        sourceCommandId: String? = nil
    ) async -> ActionOutcome {
        guard let pairing = bean.uploader.pairing else {
            return .failed(message: "请先连接 Frank 服务。")
        }
        guard !inFlightItemRefs.contains(item.itemRef) else {
            return .failed(message: "正在处理中，请稍候。")
        }
        let targetKey = pairing.gatewayKey
        let pairingToken = pairingGate.currentToken
        inFlightItemRefs.insert(item.itemRef)
        defer { inFlightItemRefs.remove(item.itemRef) }

        let key = "act_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let request: ItemActionRequest
        do {
            request = try ItemActionRequest.forItem(
                item,
                detail: detail,
                action: action,
                idempotencyKey: key,
                note: note,
                text: text,
                reason: reason,
                sourceCommandId: sourceCommandId
            )
        } catch {
            VibeFeedback.warning()
            showBanner("当前状态暂不支持该操作，请下拉刷新核对。")
            return .failed(message: "当前状态暂不支持该操作，请下拉刷新核对。")
        }

        let api = MobileAPIV2(pairing: pairing)
        do {
            let response = try await api.performAction(itemRef: item.itemRef, request: request)
            guard targetKey == currentGatewayKey, pairingGate.isCurrent(pairingToken) else {
                return .failed(message: "服务连接已切换，本次操作结果已忽略。")
            }
            if let updated = response.item, let merged = try? await cache?.applyUpdatedItem(updated) {
                guard targetKey == currentGatewayKey, pairingGate.isCurrent(pairingToken) else {
                    return .failed(message: "服务连接已切换，本次操作结果已忽略。")
                }
                publishSnapshot(merged)
            }
            guard targetKey == currentGatewayKey, pairingGate.isCurrent(pairingToken) else {
                return .failed(message: "服务连接已切换，本次操作结果已忽略。")
            }
            VibeFeedback.success()
            if let undo = response.undoAction, let updated = response.item {
                showUndoToast(
                    message: response.message,
                    itemRef: item.itemRef,
                    undoAction: undo,
                    updatedItem: updated,
                    gatewayKey: targetKey,
                    pairingToken: pairingToken
                )
            } else {
                showBanner(response.message)
            }
            Task { await refreshNow(silent: true) }
            return .succeeded(response)
        } catch let error as MobileAPIError {
            guard targetKey == currentGatewayKey, pairingGate.isCurrent(pairingToken) else {
                return .failed(message: "服务连接已切换。")
            }
            VibeFeedback.warning()
            switch error {
            case .conflict(let code, let freshItem):
                if let freshItem, let merged = try? await cache?.applyUpdatedItem(freshItem) {
                    guard targetKey == currentGatewayKey, pairingGate.isCurrent(pairingToken) else {
                        return .failed(message: "服务连接已切换。")
                    }
                    publishSnapshot(merged)
                }
                guard targetKey == currentGatewayKey, pairingGate.isCurrent(pairingToken) else {
                    return .failed(message: "服务连接已切换。")
                }
                let msg = code == "DELIVERY_UNKNOWN_RETRY_BLOCKED"
                    ? "上次送达结果尚未确认，暂不支持直接重试，请先核对飞书。"
                    : "这项任务刚刚有了新变化，已为你刷新最新状态。"
                showBanner(msg)
                Task { await refreshNow(silent: true) }
                return .conflicted(message: msg, refreshedItem: freshItem)
            case .http(let status, let code) where status == 403 && code == "APPROVAL_ACTION_FORBIDDEN":
                let msg = "涉及正式审批与资金安全，请前往飞书原审批单核对签核。"
                showBanner(msg)
                return .failed(message: msg)
            case .http(let status, _) where status == 401:
                authExpired = true
                capabilities = nil
                let msg = "连接授权已失效，请前往「设置」重新扫码连接。"
                lastError = msg
                showBanner(msg)
                return .failed(message: msg)
            case .http(let status, _) where status == 503:
                let msg = "Frank 后台操作通道暂未就绪，结果待核对，请稍后刷新。"
                showBanner(msg)
                return .failed(message: msg)
            default:
                let msg = "操作未能确认完成，请刷新核对当前状态。"
                showBanner(msg)
                return .failed(message: msg)
            }
        } catch {
            guard targetKey == currentGatewayKey, pairingGate.isCurrent(pairingToken) else {
                return .failed(message: "服务连接已切换。")
            }
            VibeFeedback.warning()
            let msg = "暂时连不上 Frank 服务，结果待核对，请稍后刷新确认。"
            showBanner(msg)
            return .failed(message: msg)
        }
    }

    func executeUndo() async {
        guard let toast = undoToast else { return }
        undoToast = nil
        // Never allow a stale undo toast from a previous gateway or pairing generation to act on a new gateway.
        guard toast.gatewayKey == currentGatewayKey, pairingGate.isCurrent(toast.pairingToken) else { return }
        _ = await performAction(item: toast.updatedItem, action: toast.undoAction)
    }

    func quickDispatch(
        text: String,
        mode: QuickDispatchMode,
        dueDate: String?,
        idempotencyKey: String? = nil
    ) async throws -> QuickDispatchResponse {
        guard let pairing = bean.uploader.pairing else { throw BeanIssue.pairing }
        let key = idempotencyKey ?? ("dsp_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        let request = QuickDispatchRequest(text: text, mode: mode, dueDate: dueDate, idempotencyKey: key)
        let response = try await MobileAPIV2(pairing: pairing).quickDispatch(request)
        Task { await refreshNow(silent: true) }
        return response
    }

    func promoteCommand(
        commandId: String,
        mode: QuickDispatchMode,
        dueDate: String?,
        idempotencyKey: String? = nil
    ) async throws -> QuickDispatchResponse {
        guard let pairing = bean.uploader.pairing else { throw BeanIssue.pairing }
        let key = idempotencyKey ?? ("prm_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        let request = PromoteCommandRequest(mode: mode, dueDate: dueDate, idempotencyKey: key)
        let response = try await MobileAPIV2(pairing: pairing).promoteCommand(commandId, request: request)
        Task { await refreshNow(silent: true) }
        return response
    }

    func checkDispatchReceipt(_ idempotencyKey: String) async throws -> QuickDispatchResponse {
        guard let pairing = bean.uploader.pairing else { throw BeanIssue.pairing }
        return try await MobileAPIV2(pairing: pairing).dispatchReceipt(idempotencyKey)
    }

    func pendingDispatch(for fingerprint: String) -> PendingDispatchRecord? {
        pendingDispatches[fingerprint]
    }

    func savePendingDispatch(_ record: PendingDispatchRecord, for fingerprint: String) {
        guard let gw = currentGatewayKey, fingerprint.hasPrefix("\(gw)|") else { return }
        pendingDispatches[fingerprint] = record
    }

    func clearPendingDispatch(for fingerprint: String) {
        pendingDispatches.removeValue(forKey: fingerprint)
    }

    func activePendingPromote(for commandId: String) -> (mode: QuickDispatchMode, record: PendingDispatchRecord)? {
        guard let gw = currentGatewayKey else { return nil }
        for mode in QuickDispatchMode.allCases {
            let key = "\(gw)|promote|\(commandId)|\(mode.rawValue)"
            if let record = pendingDispatches[key] {
                return (mode, record)
            }
        }
        return nil
    }

    func clearCache() async {
        let targetKey = currentGatewayKey
        snapshot = nil
        undoToast = nil
        pendingDispatches.removeAll()
        guard let cache else {
            showBanner("已清空本地缓存")
            return
        }
        do {
            try await cache.bind(gatewayKey: nil)
            boundGatewayKey = nil
            let ready = await ensureCacheReady(for: targetKey)
            if ready {
                let cached = try? await cache.snapshot()
                publishSnapshot(cached)
                showBanner("已清空本地缓存")
            }
        } catch {
            cacheBindFailed = true
            lastError = "清空本地缓存失败，请检查存储空间后重试。"
        }
    }

    func showBanner(_ text: String) {
        undoToast = nil
        bannerMessage = text
        Task {
            try? await Task.sleep(for: .seconds(3.5))
            if bannerMessage == text { bannerMessage = nil }
        }
    }

    private func showUndoToast(
        message: String,
        itemRef: String,
        undoAction: ItemActionKind,
        updatedItem: UnifiedItem,
        gatewayKey: String,
        pairingToken: UInt64
    ) {
        bannerMessage = nil
        let toast = UndoToast(
            id: UUID(),
            message: message,
            itemRef: itemRef,
            undoAction: undoAction,
            updatedItem: updatedItem,
            gatewayKey: gatewayKey,
            pairingToken: pairingToken
        )
        undoToast = toast
        Task {
            try? await Task.sleep(for: .seconds(5.0))
            if undoToast?.id == toast.id { undoToast = nil }
        }
    }

    /// Unified manual save entry point that invalidates any in-flight QR pairing exchange.
    func saveManualPairing(_ pairing: Pairing) throws {
        _ = pairingGate.begin()
        try bean.uploader.save(pairing)
        onPairingChanged()
    }

    /// Supports three clean inputs with strict generation fencing against concurrent manual saves:
    /// 1) QR ticket JSON: {"baseUrl":"https://...","ticket":"..."}
    /// 2) Deep-link QR: vibebean://pair?url=https://...&ticket=...
    /// 3) Direct Pairing JSON fallback: {"baseUrl":"...","deviceId":"...","deviceSecret":"..."}
    func applyScannedPairing(_ raw: String) async throws {
        let token = pairingGate.begin()
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = try? JSONDecoder().decode(Pairing.self, from: Data(trimmed.utf8)) {
            guard pairingGate.isCurrent(token) else { throw CancellationError() }
            try bean.uploader.save(direct)
            onPairingChanged()
            return
        }

        struct TicketPayload: Decodable {
            let baseUrl: String?
            let baseURL: String?
            let serverUrl: String?
            let url: String?
            let ticket: String

            var resolvedAddress: String? { baseUrl ?? baseURL ?? serverUrl ?? url }
        }

        var address: String?
        var ticket: String?

        if let payload = try? JSONDecoder().decode(TicketPayload.self, from: Data(trimmed.utf8)),
           let resolved = payload.resolvedAddress, !payload.ticket.isEmpty {
            address = resolved
            ticket = payload.ticket
        } else if let components = URLComponents(string: trimmed),
                  let items = components.queryItems {
            address = items.first(where: { ["url", "baseUrl", "baseURL"].contains($0.name) })?.value
            ticket = items.first(where: { $0.name == "ticket" })?.value
        }

        guard let resolvedAddress = address?.trimmingCharacters(in: .whitespacesAndNewlines),
              let resolvedTicket = ticket?.trimmingCharacters(in: .whitespacesAndNewlines),
              !resolvedAddress.isEmpty, !resolvedTicket.isEmpty else {
            throw BeanIssue.pairing
        }

        let name = UIDevice.current.name
        let grant = try await MobileAPIV2.exchangePairing(
            address: resolvedAddress,
            request: PairingExchangeRequest(ticket: resolvedTicket, deviceName: name)
        )
        // A newer manual save or newer scan arrived while this request was in flight — do NOT overwrite!
        guard pairingGate.isCurrent(token) else { throw CancellationError() }
        let pairing = try grant.pairing(address: resolvedAddress)
        try bean.uploader.save(pairing)
        onPairingChanged()
    }
}

extension DisplayTone {
    var badgeStyle: VibeBadgeStyle {
        switch self {
        case .neutral: .neutral
        case .progress: .cobalt
        case .attention: .decision
        case .recording: .danger
        case .settled: .settled
        }
    }
}

extension ItemOrigin {
    var displayLabel: String {
        switch self {
        case .bean: "录音豆"
        case .appText: "手机快派"
        case .feishu: "飞书"
        case .agent: "协作代理"
        case .schedule: "定时计划"
        case .other: "Frank"
        }
    }
}
