import BackgroundTasks
import FrankBeanCore
import UIKit

/// Both queues use the existing permitted task. An idle queue must not cancel the other queue's wakeup.
@MainActor
enum RetrySchedule {
    enum Queue { case frank, minutes }
    private static var dates: [Queue: Date] = [:]

    static func set(_ queue: Queue, _ date: Date?) {
        dates[queue] = date
        let identifier = TwoStageUploader.retryIdentifier
        guard let next = dates.values.min() else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
            return
        }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = next
        try? BGTaskScheduler.shared.submit(request)
    }
}

@MainActor
private final class MinutesTransferDelegate: NSObject, @preconcurrency URLSessionDataDelegate {
    weak var owner: MinutesUploader?
    private var responses: [Int: Data] = [:]

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        guard responses[id, default: Data()].count + data.count <= 128 * 1024 else {
            dataTask.cancel()
            return
        }
        responses[id, default: Data()].append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        owner?.didComplete(task, data: responses.removeValue(forKey: task.taskIdentifier) ?? Data(), error: error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) { owner?.didFinishEvents() }
}

@MainActor
final class MinutesUploader {
    static let identifier = "dev.noah.frankbean.minutes.upload"
    private let store: MinutesStore
    private let delegate = MinutesTransferDelegate()
    private let background: URLSession
    private var pairing: Pairing?
    private var restoring = true
    private var work: [UUID: Task<Void, Never>] = [:]
    private var windows: [UUID: UIBackgroundTaskIdentifier] = [:]
    private var slot: UUID?
    private var transfer: URLSessionTask?
    private var reply: CheckedContinuation<(Data, Int), Error>?
    // Only a create, GET or acknowledged PUT in this process authorizes the next slice.
    private var reconciled: Set<UUID> = []
    private var pollDates: [UUID: Date] = [:]
    private var timer: Task<Void, Never>?
    private var finished = false
    private var completion: (() -> Void)?

    init(store: MinutesStore, pairing: Pairing?) {
        self.store = store
        self.pairing = pairing
        let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        config.sessionSendsLaunchEvents = true
        config.isDiscretionary = false
        config.httpMaximumConnectionsPerHost = 1
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 3600
        background = URLSession(configuration: config, delegate: delegate, delegateQueue: .main)
        delegate.owner = self
    }

    func start() {
        Task {
            let tasks = await background.allTasks
            let ready = checkGateway()
            var keep = Set<String>()
            for task in tasks {
                guard ready, let pairing, slot == nil, let id = task.taskDescription.flatMap(UUID.init(uuidString:)),
                      let row = store.machine[id], row.state == .uploading, !row.cancelPending,
                      row.boundGatewayKey == pairing.gatewayKey, let index = row.nextChunk,
                      let req = task.originalRequest, req.httpMethod == "PUT",
                      req.value(forHTTPHeaderField: "X-Bean-Device-Id") == pairing.deviceId,
                      req.url == pairing.baseURL.appending(path: "v2/minutes/uploads/\(row.remoteID)/chunks/\(index)"),
                      task.state == .running || task.state == .suspended else { task.cancel(); continue }
                slot = id
                transfer = task
                keep.insert(store.chunkTempURL(id, index: index).lastPathComponent)
                if task.state == .suspended { task.resume() }
            }
            store.cleanChunks(keeping: keep)
            restoring = false
            wake()
        }
    }

    func onPairingChanged(_ newPairing: Pairing?) {
        if pairing?.gatewayKey != newPairing?.gatewayKey || pairing?.deviceSecret != newPairing?.deviceSecret {
            for task in work.values { task.cancel() }
            transfer?.cancel()
            reconciled.removeAll()
            pollDates.removeAll()
        }
        pairing = newPairing
        _ = checkGateway()
        wake()
    }

    private func checkGateway() -> Bool {
        guard let pairing else { return false }
        do { try store.update { $0.checkGateway(pairing.gatewayKey) }; return true }
        catch { return false }
    }

    private func isCurrent(_ id: UUID, pairing owner: Pairing) -> Bool {
        guard !Task.isCancelled, let row = store.machine[id], row.issue != .pairingChanged,
              row.boundGatewayKey == owner.gatewayKey, pairing?.gatewayKey == owner.gatewayKey,
              pairing?.deviceSecret == owner.deviceSecret else { return false }
        return true
    }

    func wake() {
        guard !restoring else { return }
        if pairing == nil { pairing = try? KeychainStore.load() }
        timer?.cancel()
        guard let pairing, checkGateway() else {
            RetrySchedule.set(.minutes, nil)
            finishIfReady()
            return
        }
        let now = Date()
        var dates = [Date]()
        for row in store.machine.recordings.reversed() where work[row.id] == nil && row.issue != .pairingChanged {
            let id = row.id
            guard row.transferStep(reconciled: reconciled.contains(id)) != nil else { continue }
            let needsSlot = !row.cancelPending && row.state != .serverProcessing
            if needsSlot && slot != nil { continue }
            let due = max(pollDates[id] ?? .distantPast, row.retryAt ?? .distantPast)
            if due > now { dates.append(due); continue }
            if needsSlot { slot = id }
            holdWindow(id)
            work[id] = Task {
                await advance(id, pairing: pairing)
                work[id] = nil
                if needsSlot, slot == id { slot = nil }
                endWindow(id)
                wake()
            }
        }
        if let next = dates.min() {
            timer = Task {
                do { try await Task.sleep(for: .seconds(max(0.5, next.timeIntervalSinceNow))) } catch { return }
                wake()
            }
        }
        // iOS can suspend us between the receipt and the next request.
        let fallback = work.isEmpty && slot == nil ? nil : now.addingTimeInterval(60)
        RetrySchedule.set(.minutes, (dates + [fallback].compactMap { $0 }).min())
        finishIfReady()
    }

    private func advance(_ id: UUID, pairing: Pairing) async {
        guard let row = store.machine[id], !Task.isCancelled else { return }
        let api = MinutesAPIClient(pairing: pairing) { [weak self] request, file in
            guard let self else { throw CancellationError() }
            guard await self.isCurrent(id, pairing: pairing) else { throw CancellationError() }
            if let file { return try await self.sendChunk(request, file: file, id: id) }
            return try await MinutesAPIClient.send(request, file: nil)
        }
        do {
            let receipt: MinutesReceipt
            switch row.transferStep(reconciled: reconciled.contains(id)) {
            case .cancel:
                receipt = try await api.cancel(row)
            case .create:
                try store.update { try $0.beginUpload(id, gatewayKey: pairing.gatewayKey) }
                guard let bound = store.machine[id] else { return }
                receipt = try await api.create(bound)
            case .status:
                receipt = try await api.status(row)
            case .chunk(let index):
                receipt = try await upload(row, index: index, api: api, pairing: pairing)
            case .complete:
                receipt = try await api.complete(row)
            case nil: return
            }
            guard isCurrent(id, pairing: pairing), let current = store.machine[id],
                  !current.cancelPending || row.cancelPending || current.creationPending else { return }
            try store.accept(receipt, for: id, gatewayKey: pairing.gatewayKey)
            guard let updated = store.machine[id] else { return }
            if updated.state == .uploading { reconciled.insert(id) } else { reconciled.remove(id) }
            pollDates[id] = nil
            if updated.state == .serverProcessing || updated.cancelPending {
                let terminalSummary = ["ready","partial","failed","unknown"].contains(receipt.status)
                let delay: Double = UIApplication.shared.applicationState == .background ? 30 : 6
                if !terminalSummary && (row.cancelPending || !updated.cancelPending) {
                    pollDates[id] = Date().addingTimeInterval(delay)
                }
            }
            if [.needsReview, .failed, .partial].contains(updated.state) { FailureNotice.post(id) }
        } catch {
            reconciled.remove(id)
            guard !Task.isCancelled, self.pairing?.gatewayKey == pairing.gatewayKey,
                  store.machine[id]?.cancelPending == row.cancelPending else { return }
            let issue: MinutesIssue
            if let reason = error as? MinutesIssue { issue = reason }
            else if (error as? CocoaError)?.code == .fileWriteOutOfSpace { issue = .insufficientLocalStorage }
            else { issue = .damagedAudio }
            do {
                try store.update { try $0.fail(id, issue: issue) }
                if store.machine[id]?.retryAt == nil && issue != .cancelled { FailureNotice.post(id) }
            } catch { pollDates[id] = Date().addingTimeInterval(30) }
        }
    }

    private func upload(_ row: MinutesRecording, index: Int, api: MinutesAPIClient,
                        pairing: Pairing) async throws -> MinutesReceipt {
        guard let total = row.totalBytes else { throw MinutesIssue.damagedAudio }
        let input = store.audioURL(row.id)
        let output = store.chunkTempURL(row.id, index: index)
        defer { store.removeChunk(row.id, index: index) }
        guard FileManager.default.fileExists(atPath: input.path) else { throw MinutesIssue.damagedAudio }
        let slice = try await Task.detached(priority: .utility) {
            try VerifiedMinutesAudio.extractChunk(from: input, index: index, chunkSize: row.chunkSize,
                                                  totalBytes: total, to: output)
        }.value
        guard isCurrent(row.id, pairing: pairing), store.machine[row.id]?.cancelPending == false else {
            throw CancellationError()
        }
        return try await api.putChunk(row, index: index, file: output, sha256: slice.sha256)
    }

    private func sendChunk(_ request: URLRequest, file: URL, id: UUID) async throws -> (Data, Int) {
        guard !Task.isCancelled, slot == id, transfer == nil, let row = store.machine[id],
              !row.cancelPending, row.state == .uploading, row.boundGatewayKey == pairing?.gatewayKey
        else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { continuation in
            let task = background.uploadTask(with: request, fromFile: file)
            task.taskDescription = id.uuidString
            reply = continuation
            transfer = task
            task.resume()
            endWindow(id)
            finishIfReady()
        }
    }

    fileprivate func didComplete(_ task: URLSessionTask, data: Data, error: Error?) {
        guard transfer?.taskIdentifier == task.taskIdentifier, let id = slot else { return }
        transfer = nil
        if let reply {
            self.reply = nil
            holdWindow(id)
            let status = (task.response as? HTTPURLResponse)?.statusCode ?? 0
            if let error { reply.resume(throwing: error) }
            else { reply.resume(returning: (data, status)) }
        } else {
            // Restored task. Discard the old callback body and always obtain a fresh signed snapshot.
            slot = nil
            store.cleanChunks(for: id)
            reconciled.remove(id)
            wake()
        }
    }

    func cancel(_ id: UUID) {
        do { try store.cancel(id) } catch { return }
        // Let an in-flight create finish so that a deduplicated server ID is not lost.
        if store.machine[id]?.creationPending != true { work[id]?.cancel() }
        if slot == id { transfer?.cancel() }
        pollDates[id] = nil
        reconciled.remove(id)
        wake()
    }

    private func holdWindow(_ id: UUID) {
        guard windows[id] == nil else { return }
        windows[id] = UIApplication.shared.beginBackgroundTask(withName: "VibeBean.minutes") { [weak self] in
            self?.endWindow(id)
        }
    }

    private func endWindow(_ id: UUID) {
        if let window = windows.removeValue(forKey: id), window != .invalid { UIApplication.shared.endBackgroundTask(window) }
    }

    func handleEvents(_ handler: @escaping () -> Void) {
        completion = handler
        finishIfReady()
    }

    fileprivate func didFinishEvents() {
        finished = true
        finishIfReady()
    }

    private func finishIfReady() {
        guard !restoring, finished, windows.isEmpty, let completion else { return }
        self.completion = nil
        finished = false
        completion()
    }

    func processPending() async {
        wake()
        while (restoring || !windows.isEmpty) && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(150))
        }
    }
}
