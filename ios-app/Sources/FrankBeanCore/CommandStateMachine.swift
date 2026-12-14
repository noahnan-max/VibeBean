import Foundation

public enum BeanMode: String, Codable, Sendable { case command, note }

public enum CommandState: String, Codable, Sendable {
    case disconnected, connecting, ready, recording, waitingFileFinalized
    case downloading, verifying, queued, uploading, serverAccepted, completed, needsReview, failed
}

public enum ServerStatus: String, Codable, Sendable {
    case queued, transcribing, dispatching, completed, failed, cancelled
    case ignoredSilence = "ignored_silence"
    case expired = "expired_manual_review"
    case confirmation = "needs_confirmation"

    public var isTerminal: Bool { state != .serverAccepted }

    public var state: CommandState {
        switch self {
        case .queued, .transcribing, .dispatching: return .serverAccepted
        case .completed, .ignoredSilence, .cancelled: return .completed
        case .confirmation, .expired: return .needsReview
        case .failed: return .failed
        }
    }
}

public enum BeanIssue: String, Codable, Error, Sendable {
    case invalidTransition, interruptedRecording, incomplete, tooLarge, damagedAudio
    case network, pairing, conflict, rejected, invalidReceipt, serverFailure, cancelled
    case pairingChanged, nonceReplay, deliveryInProgress, recorderMismatch

    public var requiresStatusCheck: Bool { self == .nonceReplay || self == .deliveryInProgress }
}

public struct BeanCommand: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let fileId: UInt32
    public let recordedAt: Date
    public fileprivate(set) var mode: BeanMode
    public fileprivate(set) var state: CommandState = .recording
    public fileprivate(set) var durationMs: Int?
    public fileprivate(set) var audioSha256: String?
    public fileprivate(set) var boundGatewayKey: String?
    public fileprivate(set) var attempts = 0
    public fileprivate(set) var retryAt: Date?
    public fileprivate(set) var backgroundTaskId: Int?
    public fileprivate(set) var serverStatus: ServerStatus?
    public fileprivate(set) var errorCode: String?
    public fileprivate(set) var transcriptPreview: String?
    public fileprivate(set) var replyPreview: String?
    public fileprivate(set) var issue: BeanIssue?
    public fileprivate(set) var paused = false
    public fileprivate(set) var cancelPending = false

    public var canRetry: Bool {
        guard !cancelPending, serverStatus == nil, issue != .pairingChanged else { return false }
        return (state == .failed && issue != .damagedAudio) ||
            (state == .needsReview && (issue == .incomplete || issue == .interruptedRecording))
    }

    public var canCancel: Bool {
        !cancelPending && issue != .pairingChanged && (state == .serverAccepted || (serverStatus == nil &&
            [.queued, .uploading, .failed, .needsReview].contains(state) && issue != .conflict))
    }

    public var hasUploadAttempt: Bool {
        boundGatewayKey != nil || attempts > 0 || state == .uploading || backgroundTaskId != nil || serverStatus != nil
    }

    public var canCancelLocally: Bool {
        !hasUploadAttempt && issue != .pairingChanged && [.queued, .failed, .needsReview].contains(state)
    }

    public var canRefresh: Bool {
        serverStatus != nil && !cancelPending && issue != .pairingChanged && issue != .conflict
    }

    public var deliveryWarning: String? {
        guard serverStatus == .failed || serverStatus == .confirmation, let errorCode, !errorCode.isEmpty else {
            return nil
        }
        return "投递失败/状态未知"
    }

    public var needsAudio: Bool { audioSha256 != nil && serverStatus == nil && issue != .cancelled }
}

/// Connection and transfer states are independent: the next button press can arrive during a PUT.
public struct CommandStateMachine: Codable, Equatable, Sendable {
    public private(set) var connection: CommandState = .disconnected
    public private(set) var peripheralID: UUID?
    public private(set) var recorderIdentity: RecorderIdentity?
    public var mode: BeanMode = .command
    public private(set) var commands: [BeanCommand] = []
    public var recording: BeanCommand? { commands.first { $0.state == .recording } }
    public subscript(id: UUID) -> BeanCommand? { commands.first { $0.id == id } }

    public init() {}

    public mutating func connect(_ state: CommandState) throws {
        guard [.disconnected, .connecting, .ready].contains(state),
              state != .ready || connection == .connecting else { throw BeanIssue.invalidTransition }
        connection = state
    }

    /// A peripheral ID alone from an older index is not evidence of a manual confirmation.
    public mutating func verifyRecorder(_ identity: RecorderIdentity, confirmedID: UUID?) throws {
        guard peripheralID == nil || peripheralID == identity.id else { throw BeanIssue.recorderMismatch }
        if let recorderIdentity {
            guard recorderIdentity.matches(identity) else { throw BeanIssue.recorderMismatch }
        } else {
            guard confirmedID == identity.id else { throw BeanIssue.recorderMismatch }
            peripheralID = identity.id
            recorderIdentity = identity
        }
    }

    private mutating func interruptRecording() {
        guard let i = commands.firstIndex(where: { $0.state == .recording }) else { return }
        commands[i].state = .needsReview
        commands[i].paused = false
        commands[i].issue = .interruptedRecording
    }

    /// Only reconcile the recorded start that was current when 01/01 was requested.
    /// A stop or a new start may have arrived while listFiles was in progress.
    public mutating func recoverRecording(_ id: UUID, isRecording: Bool?, finalizedFileID: UInt32?) {
        guard let active = recording, active.id == id, isRecording == false else { return }
        if active.fileId == finalizedFileID { handle(.stopped) }
        else { interruptRecording() }
    }

    @discardableResult
    public mutating func handle(_ event: BeanEvent, at time: Date = Date(), id: UUID = UUID()) -> UUID? {
        switch event {
        case .started(let fileId):
            guard fileId > 0, !commands.contains(where: { $0.id == id || $0.fileId == fileId }) else { return nil }
            interruptRecording()
            // A D3200 file ID is usually the UTC start second. Never move a recording into the future.
            let start = fileId > 1_500_000_000 ? min(time, Date(timeIntervalSince1970: Double(fileId))) : time
            commands.insert(BeanCommand(id: id, fileId: fileId, recordedAt: start, mode: mode), at: 0)
        case .paused:
            if let i = commands.firstIndex(where: { $0.state == .recording }) { commands[i].paused = true }
        case .stopped:
            guard let i = commands.firstIndex(where: { $0.state == .recording }) else { return nil }
            commands[i].paused = false
            commands[i].state = .waitingFileFinalized
            return commands[i].id
        case .charging, .battery: break
        }
        return nil
    }

    private func index(_ id: UUID, in allowed: [CommandState]) throws -> Int {
        guard let i = commands.firstIndex(where: { $0.id == id }), allowed.contains(commands[i].state)
        else { throw BeanIssue.invalidTransition }
        return i
    }

    /// Device duration counts actual 20 ms frames. Notification delay and pauses don't count.
    @discardableResult
    public mutating func finalize(_ id: UUID, fileId: UInt32, durationMs: Int) throws -> Bool {
        let i = try index(id, in: [.waitingFileFinalized])
        guard commands[i].fileId == fileId, durationMs > 0 else { throw BeanIssue.incomplete }
        if durationMs < 1_500 {
            commands.remove(at: i)
            return false
        }
        if durationMs > 180_000 { commands[i].mode = .note }
        commands[i].durationMs = durationMs
        commands[i].state = .downloading
        return true
    }

    public mutating func verifying(_ id: UUID) throws {
        let i = try index(id, in: [.downloading])
        commands[i].state = .verifying
    }

    mutating func queue(_ id: UUID, audio: VerifiedAudio) throws {
        let i = try index(id, in: [.verifying])
        guard commands[i].fileId == audio.fileId, commands[i].durationMs == audio.durationMs
        else { throw BeanIssue.incomplete }
        commands[i].audioSha256 = audio.sha256
        commands[i].state = .queued
        commands[i].issue = nil
    }

    public mutating func downloadFailed(_ id: UUID, issue: BeanIssue = .incomplete) throws {
        let i = try index(id, in: [.waitingFileFinalized, .downloading, .verifying])
        commands[i].state = .needsReview
        commands[i].issue = issue
    }

    public mutating func resumeDownload(_ id: UUID) throws {
        let i = try index(id, in: [.downloading, .verifying])
        commands[i].state = .waitingFileFinalized
    }

    public static let uploadLimit = 2

    /// Count ordinary launches that have not run yet and surviving URLSession PUTs only once.
    public func availableUploads(reserved: Set<UUID>) -> Int {
        let active = commands.lazy.filter {
            $0.state == .uploading && (!$0.cancelPending || $0.backgroundTaskId != nil)
        }.map(\.id)
        return max(0, Self.uploadLimit - reserved.union(active).count)
    }

    /// An old attempted row with no binding cannot safely inherit today's credentials.
    public mutating func checkGateway(_ key: String) {
        for i in commands.indices {
            let row = commands[i]
            guard row.hasUploadAttempt, row.boundGatewayKey != key, row.issue != .pairingChanged else { continue }
            commands[i].state = .needsReview
            commands[i].issue = .pairingChanged
            commands[i].backgroundTaskId = nil
            commands[i].retryAt = nil
        }
    }

    public mutating func beginUpload(_ id: UUID, gatewayKey: String, now: Date = Date()) throws {
        let i = try index(id, in: [.queued])
        guard !gatewayKey.isEmpty, !commands[i].hasUploadAttempt || commands[i].boundGatewayKey == gatewayKey
        else { throw BeanIssue.pairingChanged }
        guard availableUploads(reserved: []) > 0, commands[i].needsAudio, !commands[i].cancelPending,
              (commands[i].retryAt ?? .distantPast) <= now
        else { throw BeanIssue.invalidTransition }
        commands[i].boundGatewayKey = gatewayKey
        commands[i].state = .uploading
        commands[i].retryAt = nil
        if commands[i].issue?.requiresStatusCheck != true { commands[i].issue = nil }
        commands[i].attempts += 1
    }

    public mutating func background(_ id: UUID, taskId: Int) throws {
        let i = try index(id, in: [.uploading])
        guard commands[i].backgroundTaskId == nil, !commands[i].cancelPending,
              commands[i].issue?.requiresStatusCheck != true else { throw BeanIssue.invalidTransition }
        commands[i].backgroundTaskId = taskId
    }

    /// Clear only the matching task. Keep uploading on disk until a signed GET resolves the outcome.
    public mutating func reconcile(_ id: UUID, taskId: Int?, after issue: BeanIssue? = nil) throws {
        let i = try index(id, in: [.uploading])
        guard !commands[i].cancelPending, commands[i].backgroundTaskId == taskId else {
            throw BeanIssue.invalidTransition
        }
        commands[i].backgroundTaskId = nil
        if issue?.requiresStatusCheck == true { commands[i].issue = issue }
    }

    mutating func confirmedMissing(_ id: UUID) throws {
        let i = try index(id, in: [.uploading])
        guard commands[i].issue == .nonceReplay, !commands[i].cancelPending else { throw BeanIssue.invalidTransition }
        commands[i].issue = nil
    }

    public static func backoff(attempt: Int) -> TimeInterval {
        min(1800, 5 * pow(2.0, Double(min(10, max(1, attempt)) - 1)))
    }

    public mutating func uploadFailed(_ id: UUID, issue: BeanIssue, now: Date = Date()) throws {
        let i = try index(id, in: [.uploading, .queued])
        guard !commands[i].cancelPending else { throw BeanIssue.invalidTransition }
        commands[i].backgroundTaskId = nil
        commands[i].issue = issue
        if (issue == .network && commands[i].attempts < 10) || issue.requiresStatusCheck {
            commands[i].retryAt = now.addingTimeInterval(Self.backoff(attempt: commands[i].attempts))
            commands[i].state = .queued
        } else {
            commands[i].retryAt = nil
            commands[i].state = [.conflict, .damagedAudio, .invalidReceipt, .tooLarge].contains(issue)
                ? .needsReview : .failed
        }
    }

    public mutating func reportConflict(_ id: UUID) throws {
        guard let i = commands.firstIndex(where: { $0.id == id }), commands[i].issue != .pairingChanged
        else { throw BeanIssue.invalidTransition }
        commands[i].state = .needsReview
        commands[i].issue = .conflict
        commands[i].cancelPending = false
        commands[i].backgroundTaskId = nil
        commands[i].retryAt = nil
    }

    public mutating func retry(_ id: UUID) throws {
        let i = try index(id, in: [.failed, .needsReview, .queued])
        guard commands[i].canRetry || (commands[i].state == .queued && !commands[i].cancelPending &&
                                      commands[i].issue?.requiresStatusCheck != true)
        else { throw BeanIssue.invalidTransition }
        commands[i].state = commands[i].audioSha256 == nil ? .waitingFileFinalized : .queued
        commands[i].retryAt = nil
        commands[i].issue = nil
        // Preserve evidence of a previous send. A retry always probes the server first.
        commands[i].attempts = min(commands[i].attempts, 1)
    }

    mutating func receive(_ receipt: GatewayReceipt) throws {
        let i = try index(receipt.commandId, in: [.uploading, .serverAccepted, .queued, .failed, .needsReview, .completed])
        var command = commands[i]
        guard command.state == .uploading || command.serverStatus != nil || command.cancelPending,
              command.state != .completed || command.serverStatus == receipt.status,
              !command.cancelPending || receipt.status.isTerminal,
              command.issue != .conflict, command.issue != .pairingChanged,
              receipt.audioSha256 == nil || receipt.audioSha256 == command.audioSha256 else { throw BeanIssue.conflict }
        command.state = receipt.status.state
        command.serverStatus = receipt.status
        command.errorCode = receipt.errorCode
        command.issue = receipt.status == .failed ? .serverFailure : nil
        command.transcriptPreview = receipt.transcriptPreview ?? command.transcriptPreview
        command.replyPreview = receipt.replyPreview ?? command.replyPreview
        command.retryAt = nil
        command.backgroundTaskId = nil
        command.cancelPending = false
        commands[i] = command
    }

    public mutating func requestCancel(_ id: UUID) throws {
        guard let current = self[id], current.canCancel else { throw BeanIssue.invalidTransition }
        let i = try index(id, in: [current.state])
        commands[i].cancelPending = true
        commands[i].retryAt = nil
    }

    /// Release the slot after URLSession has been told to stop the PUT. The cancellation
    /// itself remains pending until the gateway acknowledges it.
    public mutating func stopBackgroundUpload(_ id: UUID, taskId: Int) throws {
        let i = try index(id, in: [.uploading])
        guard commands[i].cancelPending, commands[i].backgroundTaskId == taskId else {
            throw BeanIssue.invalidTransition
        }
        commands[i].backgroundTaskId = nil
    }

    mutating func cancelLocal(_ id: UUID) throws {
        guard let i = commands.firstIndex(where: { $0.id == id && $0.cancelPending && $0.canCancelLocally })
        else { throw BeanIssue.invalidTransition }
        commands[i].cancelPending = false
        commands[i].backgroundTaskId = nil
        commands[i].state = .completed
        commands[i].issue = .cancelled
    }

    mutating func restore() {
        connection = .disconnected
        // Scene launches often lack launch options. Only the verified recorder can resolve an active start.
        for i in commands.indices where [.downloading, .verifying].contains(commands[i].state) {
            commands[i].state = .waitingFileFinalized
        }
        // Uploading stays in-flight until URLSession has returned its surviving tasks.
    }
}
