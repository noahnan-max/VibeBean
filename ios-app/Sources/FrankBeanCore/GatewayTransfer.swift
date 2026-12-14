import Foundation

/// Never forward signed headers or audio to a redirect target.
public final class RefuseRedirects: NSObject, URLSessionTaskDelegate {
    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// The outbox is read again at every suspension boundary. A re-pair, cancellation or
/// background handoff invalidates the old operation, even if its HTTP response arrives later.
@MainActor
public final class GatewayTransfer {
    typealias Exchange = @MainActor (URLRequest, URL?) async throws -> (Data, Int)
    private let store: OutboxStore
    private let exchange: Exchange
    private var lastTimestamp: Int64 = 0

    init(store: OutboxStore, exchange: @escaping Exchange) {
        self.store = store
        self.exchange = exchange
    }

    public convenience init(store: OutboxStore, session: URLSession) {
        self.init(store: store) { request, file in
            let result: (Data, URLResponse)
            if let file { result = try await session.upload(for: request, fromFile: file) }
            else { result = try await session.data(for: request) }
            return (result.0, (result.1 as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    public func request(_ operation: Pairing.Operation, for row: BeanCommand, pairing: Pairing) throws -> URLRequest {
        guard store.machine[row.id] == row else { throw BeanIssue.invalidTransition }
        // Even an immediate replay response within the same millisecond gets a fresh signature.
        lastTimestamp = max(Int64(Date().timeIntervalSince1970 * 1000), lastTimestamp + 1)
        return try pairing.request(operation, for: row, timestampMs: lastTimestamp)
    }

    private func perform(_ operation: Pairing.Operation, _ row: BeanCommand,
                         pairing: Pairing) async throws -> GatewayReceipt? {
        try Task.checkCancellation()
        let request = try request(operation, for: row, pairing: pairing)
        let file = operation == .audio ? try store.checkedFile(row.id) : nil
        let (body, code) = try await exchange(request, file)
        try Task.checkCancellation()
        guard store.machine[row.id] == row else { throw BeanIssue.invalidTransition }
        if operation == .status && code == 404 { return nil }
        return try GatewayReceipt.parse(body, code: code, for: row, operation: operation,
                                        signedAtMs: request.value(forHTTPHeaderField: "X-Bean-Timestamp"))
    }

    public func status(_ row: BeanCommand, pairing: Pairing, after issue: BeanIssue? = nil) async throws -> GatewayReceipt? {
        let pending = issue ?? row.issue
        do {
            let receipt = try await perform(.status, row, pairing: pairing)
            if receipt == nil {
                if pending == .deliveryInProgress { throw BeanIssue.deliveryInProgress }
                if row.issue == .nonceReplay && !row.cancelPending {
                    try store.update { try $0.confirmedMissing(row.id) }
                }
            }
            return receipt
        } catch {
            // A lost GET does not establish absence. Keep polling after a retryable 409.
            let failure = error as? BeanIssue ?? .network
            if let pending, pending.requiresStatusCheck,
               [.network, .invalidReceipt, .nonceReplay].contains(failure) { throw pending }
            throw error
        }
    }

    public func upload(_ row: BeanCommand, pairing: Pairing) async throws -> GatewayReceipt {
        guard row.state == .uploading, row.backgroundTaskId == nil, !row.cancelPending,
              row.issue?.requiresStatusCheck != true
        else { throw BeanIssue.invalidTransition }
        do {
            if let receipt = try await perform(.audio, row, pairing: pairing) { return receipt }
        } catch let issue as BeanIssue where issue.requiresStatusCheck {
            // The background time window can expire during the GET. Persist the reason
            // before suspending so neither a handoff nor a relaunch can skip this check.
            try store.update { try $0.reconcile(row.id, taskId: nil, after: issue) }
            guard let pending = store.machine[row.id] else { throw BeanIssue.invalidTransition }
            if let receipt = try await status(pending, pairing: pairing) { return receipt }
            // Only NONCE_REPLAY followed by a definite 404 permits one immediate PUT retry.
            // A second replay goes back to the durable retry queue instead of looping here.
            if let receipt = try await perform(.audio, row, pairing: pairing) { return receipt }
        }
        throw BeanIssue.invalidReceipt
    }

    public func cancel(_ row: BeanCommand, pairing: Pairing) async throws -> GatewayReceipt {
        guard row.cancelPending, row.hasUploadAttempt else { throw BeanIssue.invalidTransition }
        do {
            if let receipt = try await perform(.cancel, row, pairing: pairing) { return receipt }
        } catch let issue as BeanIssue where issue.requiresStatusCheck {
            guard let receipt = try await status(row, pairing: pairing, after: issue),
                  receipt.status.isTerminal else { throw issue }
            return receipt
        }
        throw BeanIssue.invalidReceipt
    }
}
