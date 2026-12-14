import BackgroundTasks
import FrankBeanCore
import Observation
import UIKit

/// Background events are delivered on OperationQueue.main, in delegate order.
@MainActor
private final class TransferDelegate: NSObject, @preconcurrency URLSessionDataDelegate {
    weak var owner: TwoStageUploader?
    private var bodies: [Int: Data] = [:]

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard session.configuration.identifier != nil else { return }
        let id = dataTask.taskIdentifier
        if bodies[id, default: Data()].count < 128 * 1024 { bodies[id, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard session.configuration.identifier != nil else { return }
        let body = bodies.removeValue(forKey: task.taskIdentifier) ?? Data()
        owner?.didComplete(task, data: body, error: error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        owner?.finishEvents()
    }
}

@MainActor @Observable
final class TwoStageUploader {
    static let identifier = "dev.noah.frankbean.upload"
    static let retryIdentifier = "dev.noah.frankbean.retry"

    let store: OutboxStore
    private(set) var pairing: Pairing?
    private(set) var refreshing: Set<UUID> = []
    private(set) var statusMessage: String?
    private let delegate = TransferDelegate()
    private let foreground: URLSession
    private let gateway: GatewayTransfer
    private let background: URLSession
    private var restoring = true
    private var transfers: [UUID: Task<Void, Never>] = [:]
    private var windows: [UUID: UIBackgroundTaskIdentifier] = [:]
    private var timer: Task<Void, Never>?
    private var finishHandler: (() -> Void)?
    private var eventsFinished = false
    private var checkingDelivery: Set<UUID> = []
    private var replayRetries: Set<Int> = []
    private var pollDates: [UUID: Date] = [:]
    #if DEBUG
    private var importingDebugPairing = false
    #endif

    init(store: OutboxStore) {
        self.store = store
        pairing = try? KeychainStore.load()
        let fast = URLSessionConfiguration.ephemeral
        fast.timeoutIntervalForResource = 15
        fast.httpCookieStorage = nil
        fast.urlCredentialStorage = nil
        let session = URLSession(configuration: fast, delegate: RefuseRedirects(), delegateQueue: .main)
        foreground = session
        gateway = GatewayTransfer(store: store, session: session)
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 3600
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.httpMaximumConnectionsPerHost = CommandStateMachine.uploadLimit
        background = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
        delegate.owner = self
    }

    func start() {
        #if DEBUG
        importDebugPairingIfPresent()
        #endif
        Task {
            let tasks = await background.allTasks
            let ready = checkGateway()
            var surviving: Set<UUID> = []
            for task in tasks {
                guard ready, let id = commandID(task), surviving.count < CommandStateMachine.uploadLimit,
                      let row = store.machine[id], row.backgroundTaskId == task.taskIdentifier,
                      row.boundGatewayKey == pairing?.gatewayKey,
                      row.state == .uploading, !row.cancelPending else { task.cancel(); continue }
                surviving.insert(id)
                if task.state == .suspended { task.resume() }
            }
            // An interrupted ordinary PUT may already have reached the gateway. Reconcile
            // missing tasks by GET before any retry, with the same command ID and audio hash.
            for row in store.machine.commands where row.state == .uploading && !row.cancelPending {
                if !surviving.contains(row.id) { reconcile(row) }
            }
            restoring = false
            wake()
        }
    }

    private func commandID(_ task: URLSessionTask) -> UUID? {
        if let id = task.taskDescription.flatMap(UUID.init(uuidString:)) { return id }
        guard let url = task.originalRequest?.url, url.lastPathComponent == "audio" else { return nil }
        return UUID(uuidString: url.deletingLastPathComponent().lastPathComponent)
    }

    func handleEvents(_ completion: @escaping () -> Void) {
        finishHandler = completion
        completeIfReady()
    }

    fileprivate func finishEvents() {
        eventsFinished = true
        completeIfReady()
    }

    private func completeIfReady() {
        guard eventsFinished, checkingDelivery.isEmpty, let handler = finishHandler else { return }
        finishHandler = nil
        eventsFinished = false
        handler()
    }

    func save(_ newPairing: Pairing) throws {
        try KeychainStore.save(newPairing)
        pairing = newPairing
        statusMessage = nil
        guard checkGateway() else { return }
        for id in transfers.keys where store.machine[id]?.issue == .pairingChanged { transfers[id]?.cancel() }
        Task {
            for task in await background.allTasks {
                if let id = commandID(task), store.machine[id]?.issue == .pairingChanged { task.cancel() }
            }
        }
        wake()
    }

    private func checkGateway() -> Bool {
        guard let pairing else { return false }
        do {
            try store.update { $0.checkGateway(pairing.gatewayKey) }
            return true
        } catch {
            statusMessage = "无法保存配对变更，已暂停发送。"
            return false
        }
    }

    func checkHealth(address: String) async throws -> String {
        struct Health: Decodable { let status: String; let service: String; let adapter: String }
        let (data, response) = try await foreground.data(for: Pairing.health(address: address))
        let health = try JSONDecoder().decode(Health.self, from: data)
        guard (response as? HTTPURLResponse)?.statusCode == 200, health.status == "running",
              health.service == "frank-bean-bridge" else { throw BeanIssue.invalidReceipt }
        return health.adapter
    }

    /// Start only due work. URLSession retains background PUTs while the app is suspended.
    func wake() {
        if pairing == nil { pairing = try? KeychainStore.load() }
        guard !restoring else { return }
        for row in store.machine.commands where row.cancelPending && row.canCancelLocally {
            do { try store.cancelLocal(row.id) }
            catch { statusMessage = "无法保存取消状态，请检查手机存储空间。" }
        }
        guard checkGateway() else { return }
        let now = Date()
        var slots = store.machine.availableUploads(reserved: Set(transfers.keys))
        for row in store.machine.commands where transfers[row.id] == nil && row.issue != .pairingChanged {
            let id = row.id
            if row.cancelPending {
                if row.hasUploadAttempt && (pollDates[id] ?? .distantPast) <= now { launch(id, cancelling: true) }
            } else if slots > 0 && row.state == .queued && (row.retryAt ?? .distantPast) <= now {
                slots -= 1
                launch(id, cancelling: false)
            } else if row.state == .serverAccepted && (pollDates[id] ?? .distantPast) <= now {
                pollDates[id] = now.addingTimeInterval(10)
                Task { await refresh(id) }
            }
        }
        schedule()
    }

    private func launch(_ id: UUID, cancelling: Bool) {
        windows[id] = UIApplication.shared.beginBackgroundTask(withName: "FrankBean.transfer") { [weak self] in
            guard let self else { return }
            self.transfers[id]?.cancel()
            if let row = self.ordinaryUpload(id) {
                if let issue = row.issue, issue.requiresStatusCheck { self.fail(id, issue) }
                else { self.handoff(id) }
            }
            self.endWindow(id)
        }
        transfers[id] = Task {
            if cancelling { await finishCancel(id) } else { await send(id) }
            transfers[id] = nil
            endWindow(id)
            if store.storageError { schedule() } else { wake() }
        }
    }

    private func endWindow(_ id: UUID) {
        if let window = windows.removeValue(forKey: id), window != .invalid {
            UIApplication.shared.endBackgroundTask(window)
        }
    }

    private func send(_ id: UUID) async {
        guard let pairing, let previous = store.machine[id], previous.state == .queued,
              !previous.cancelPending, !Task.isCancelled else { return }
        do {
            try store.update { try $0.beginUpload(id, gatewayKey: pairing.gatewayKey) }
            if previous.hasUploadAttempt, let row = ordinaryUpload(id), await probe(row, pairing: pairing) { return }
            guard let current = ordinaryUpload(id) else { return }
            let receipt = try await gateway.upload(current, pairing: pairing)
            guard ordinaryUpload(id) != nil else { return }
            try accept(receipt)
        } catch {
            guard let current = ordinaryUpload(id) else { return }
            let issue = error as? BeanIssue ?? .network
            // For uncertain outcomes, including timeouts, probe before scheduling a second PUT.
            guard issue == .network || issue == .invalidReceipt else { fail(id, issue); return }
            if await probe(current, pairing: pairing) { return }
            handoff(id)
        }
    }

    private func ordinaryUpload(_ id: UUID) -> BeanCommand? {
        guard let row = store.machine[id], row.state == .uploading, row.backgroundTaskId == nil,
              row.boundGatewayKey == pairing?.gatewayKey, !row.cancelPending else { return nil }
        return row
    }

    private func probe(_ row: BeanCommand, pairing: Pairing) async -> Bool {
        do {
            let receipt = try await gateway.status(row, pairing: pairing)
            guard ordinaryUpload(row.id) != nil else { return true }
            guard let receipt else { return false }
            try accept(receipt)
            return true
        } catch let issue as BeanIssue where issue != .network {
            if ordinaryUpload(row.id) != nil { fail(row.id, issue) }
            return true
        } catch { return false }
    }

    private func handoff(_ id: UUID, retryingReplay: Bool = false) {
        guard let row = ordinaryUpload(id), let pairing else { return }
        do {
            let file = try store.checkedFile(id)
            var req = try gateway.request(.audio, for: row, pairing: pairing)
            req.timeoutInterval = 45
            let task = background.uploadTask(with: req, fromFile: file)
            task.taskDescription = id.uuidString
            do { try store.update { try $0.background(id, taskId: task.taskIdentifier) } }
            catch { task.cancel(); throw error }
            if retryingReplay { replayRetries.insert(task.taskIdentifier) }
            task.resume()
        } catch { fail(id, error as? BeanIssue ?? .network) }
    }

    fileprivate func didComplete(_ task: URLSessionTask, data: Data, error: Error?) {
        let retriedReplay = replayRetries.remove(task.taskIdentifier) != nil
        guard let id = commandID(task),
              let row = store.machine[id], row.state == .uploading,
              row.boundGatewayKey == pairing?.gatewayKey,
              row.backgroundTaskId == task.taskIdentifier, !row.cancelPending else { return }
        defer { wake() }
        do {
            guard error == nil, let response = task.response else { throw BeanIssue.network }
            let timestamp = task.originalRequest?.value(forHTTPHeaderField: "X-Bean-Timestamp")
            try accept(GatewayReceipt.parse(data, code: code(response), for: row, operation: .audio,
                                            signedAtMs: timestamp))
        } catch {
            let issue = error as? BeanIssue ?? .network
            if retriedReplay && issue == .nonceReplay {
                // One immediate retry per transfer. Further replays use the durable GET-first backoff.
                fail(id, issue)
            } else if issue == .invalidReceipt || issue == .network || issue.requiresStatusCheck {
                reconcile(row, after: issue)
            } else { fail(id, issue) }
        }
    }

    private func reconcile(_ row: BeanCommand, after issue: BeanIssue = .network) {
        let id = row.id
        guard checkingDelivery.insert(id).inserted else { return }
        do { try store.update { try $0.reconcile(id, taskId: row.backgroundTaskId, after: issue) } }
        catch { checkingDelivery.remove(id); return }
        Task {
            defer {
                checkingDelivery.remove(id)
                wake()
                completeIfReady()
            }
            // Probe even after the final timed-out attempt, before displaying failure.
            guard let pairing, let current = ordinaryUpload(id) else {
                if let pending = store.machine[id], pending.state == .uploading, !pending.cancelPending {
                    if let reason = pending.issue, reason.requiresStatusCheck { fail(id, reason) }
                    else { fail(id, .network) }
                }
                return
            }
            if await probe(current, pairing: pairing) { return }
            guard ordinaryUpload(id) != nil else { return }
            if current.issue == .nonceReplay { handoff(id, retryingReplay: true) }
            else { fail(id, .network) }
        }
    }

    private func code(_ response: URLResponse) -> Int { (response as? HTTPURLResponse)?.statusCode ?? 0 }

    private func accept(_ receipt: GatewayReceipt) throws {
        let previouslyFailed = store.machine[receipt.commandId]?.serverStatus == .failed
        try store.accept(receipt)
        pollDates[receipt.commandId] = receipt.status.state == .serverAccepted ? Date().addingTimeInterval(2) : nil
        if receipt.status == .failed && !previouslyFailed { FailureNotice.post(receipt.commandId) }
    }

    private func fail(_ id: UUID, _ issue: BeanIssue) {
        do {
            try store.update { try $0.uploadFailed(id, issue: issue) }
            if store.machine[id]?.state != .queued { FailureNotice.post(id) }
        } catch { statusMessage = "无法保存发送状态，请检查手机存储空间。" }
    }

    func refresh(_ id: UUID) async {
        guard checkGateway(), let row = store.machine[id], row.canRefresh,
              let pairing, row.boundGatewayKey == pairing.gatewayKey, refreshing.insert(id).inserted else { return }
        defer {
            refreshing.remove(id)
            pollDates[id] = store.machine[id]?.state == .serverAccepted ? Date().addingTimeInterval(10) : nil
            schedule()
        }
        do {
            guard let receipt = try await gateway.status(row, pairing: pairing) else { throw BeanIssue.invalidReceipt }
            try accept(receipt)
            statusMessage = nil
        } catch BeanIssue.conflict {
            try? store.update { try $0.reportConflict(id) }
        } catch { statusMessage = "暂时查不到最新回执，已保留上次结果。" }
    }

    func cancel(_ id: UUID) {
        do { try store.update { try $0.requestCancel(id) } }
        catch { return }
        transfers[id]?.cancel()
        pollDates[id] = nil
        wake()
    }

    private func finishCancel(_ id: UUID) async {
        guard let row = store.machine[id], row.cancelPending, let pairing,
              row.boundGatewayKey == pairing.gatewayKey else { return }
        do {
            for task in await background.allTasks where commandID(task) == id { task.cancel() }
            if let taskId = row.backgroundTaskId {
                try store.update { try $0.stopBackgroundUpload(id, taskId: taskId) }
            }
            guard let pending = store.machine[id], pending.cancelPending,
                  pending.issue != .pairingChanged else { return }
            // A 404 can race the PUT validator. Only a terminal 200 closes a remote cancellation.
            let receipt = try await gateway.cancel(pending, pairing: pairing)
            try accept(receipt)
            pollDates[id] = nil
            statusMessage = nil
        } catch BeanIssue.conflict {
            try? store.update { try $0.reportConflict(id) }
        } catch {
            pollDates[id] = Date().addingTimeInterval(30)
            statusMessage = "取消尚未确认。已暂停重传，稍后再查。"
        }
    }

    private func schedule() {
        timer?.cancel()
        guard !restoring, pairing != nil else { return }
        let now = Date()
        var dates = [Date]()
        let hasSlot = store.machine.availableUploads(reserved: Set(transfers.keys)) > 0
        for row in store.machine.commands where transfers[row.id] == nil && row.issue != .pairingChanged {
            if (row.cancelPending && row.hasUploadAttempt) || row.state == .serverAccepted {
                dates.append(pollDates[row.id] ?? now)
            } else if hasSlot && row.state == .queued && !row.cancelPending {
                dates.append(row.retryAt ?? now)
            }
        }
        guard let next = dates.min() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.retryIdentifier)
            return
        }
        let delay = max(0.5, next.timeIntervalSince(now))
        timer = Task {
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            wake()
        }
        let request = BGProcessingTaskRequest(identifier: Self.retryIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = next
        try? BGTaskScheduler.shared.submit(request)
    }

    func processPending() async {
        wake()
        await Task.yield()
        while (restoring || !transfers.isEmpty || !refreshing.isEmpty || !checkingDelivery.isEmpty) && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(150))
        }
    }

    #if DEBUG
    private func importDebugPairingIfPresent() {
        guard !importingDebugPairing else { return }
        let url = FileManager.default.temporaryDirectory.appending(path: "bootstrap-pairing.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        importingDebugPairing = true
        defer { importingDebugPairing = false }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let data = (1...8_192).contains(size) ? (try? Data(contentsOf: url)) : nil
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            statusMessage = "无法清理临时配对文件，已停止导入。"
            return
        }
        guard let data, let loaded = try? JSONDecoder().decode(Pairing.self, from: data) else {
            statusMessage = "临时配对文件格式无效，已清理。"
            return
        }
        do {
            try save(loaded)
        } catch {
            statusMessage = "临时配对文件已清理，但钥匙串写入失败，请解锁后重新导入。"
        }
    }
    #endif
}
