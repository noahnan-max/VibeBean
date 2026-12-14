import Foundation

public enum MinutesLocalState: String, Codable, Sendable {
    case recording, waitingFileFinalized, downloading, verifying, queued, uploading, serverProcessing
    case completed, partial, needsReview, failed, cancelled
}

public enum MinutesIssue: String, Codable, Error, Sendable {
    case incomplete, damagedAudio, insufficientLocalStorage, serverQuotaExceeded, network, pairing
    case pairingChanged, conflict, unauthorized, serverUnavailable, serverFailure, cancelled
    case interruptedRecording, invalidReceipt, invalidTransition
}

public struct MinutesSegmentInfo: Codable, Equatable, Sendable {
    public let partNo: Int
    public let startSec: Double
    public let endSec: Double
    public let durationMs: Int
    public let state: String
    public let errorCode: String?
    public let minuteUrl: String?
    public let minuteToken: String?

    public var url: URL? { minuteUrl.flatMap(Self.safeURL) }

    private static func safeURL(_ text: String) -> URL? {
        guard text.lowercased().hasPrefix("https://"), let url = URL(string: text, encodingInvalidCharacters: false),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil else { return nil }
        return url
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        partNo = try c.decode(Int.self, forKey: .partNo)
        startSec = try c.decode(Double.self, forKey: .startSec)
        endSec = try c.decode(Double.self, forKey: .endSec)
        durationMs = try c.decode(Int.self, forKey: .durationMs)
        state = try c.decode(String.self, forKey: .state)
        errorCode = try c.decodeIfPresent(String.self, forKey: .errorCode)
        minuteToken = try c.decodeIfPresent(String.self, forKey: .minuteToken)
        minuteUrl = try c.decodeIfPresent(String.self, forKey: .minuteUrl).flatMap(Self.safeURL)?.absoluteString
        guard partNo > 0, startSec >= 0, endSec >= startSec, durationMs >= 0 else {
            throw MinutesIssue.invalidReceipt
        }
    }
}

public struct MinutesRecording: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let fileId: UInt32
    public let recorderRef: String
    public let recordedAt: Date
    public fileprivate(set) var state: MinutesLocalState = .recording
    public fileprivate(set) var paused = false
    public fileprivate(set) var durationMs: Int?
    public fileprivate(set) var totalBytes: Int?
    public fileprivate(set) var chunkSize = VerifiedMinutesAudio.defaultChunkSize
    public fileprivate(set) var chunkCount: Int?
    public fileprivate(set) var audioSha256: String?
    public fileprivate(set) var marksMs: [Int] = []
    public fileprivate(set) var downloadReceivedBytes = 0
    public fileprivate(set) var downloadExpectedBytes = 0
    public fileprivate(set) var uploadedChunks = 0
    public fileprivate(set) var missingRanges: [[Int]] = []
    public fileprivate(set) var boundGatewayKey: String?
    public fileprivate(set) var hasServerSession = false
    // A second phone can resume a recording under the first phone's server ID.
    public fileprivate(set) var serverRecordingID: String?
    public fileprivate(set) var creationPending = false
    public fileprivate(set) var cancelPending = false
    public fileprivate(set) var attempts = 0
    public fileprivate(set) var retryAt: Date?
    public fileprivate(set) var issue: MinutesIssue?
    public fileprivate(set) var serverStatus: String?
    public fileprivate(set) var errorCode: String?
    public fileprivate(set) var segmentCount = 0
    public fileprivate(set) var segments: [MinutesSegmentInfo] = []

    public init(id: UUID = UUID(), fileId: UInt32, recorderRef: String, recordedAt: Date,
                boundGatewayKey: String? = nil) {
        self.id = id
        self.fileId = fileId
        self.recorderRef = recorderRef
        self.recordedAt = recordedAt
        self.boundGatewayKey = boundGatewayKey
    }

    public var remoteID: String { serverRecordingID ?? id.uuidString.lowercased() }
    // A user cancellation already discarded the audio. Only another cancellation is safe.
    fileprivate static let cancellationFailedCode = "LOCAL_CANCEL_UNCONFIRMED"
    public var cancellationFailed: Bool { errorCode == Self.cancellationFailedCode }
    public var isTerminal: Bool {
        [.completed, .partial, .cancelled].contains(state) ||
        (["unknown", "failed"].contains(serverStatus) && [.needsReview, .failed].contains(state))
    }
    public var canRetry: Bool {
        !isTerminal && !cancelPending && !cancellationFailed && [.needsReview, .failed].contains(state)
            && issue != .pairingChanged && issue != .conflict
    }
    public var canCancel: Bool {
        !isTerminal && !cancelPending && state != .recording && issue != .pairingChanged && issue != .conflict
    }
    public var canCancelLocally: Bool { canCancel && !hasServerSession && !creationPending }
    var isResumableDownload: Bool {
        state == .downloading && !cancelPending && issue != .pairingChanged
    }
    public var needsLocalAudio: Bool {
        !cancelPending && !cancellationFailed && !isTerminal && audioSha256 != nil
            && (serverStatus == nil || serverStatus == "uploading")
    }
    public var downloadFraction: Double {
        downloadExpectedBytes > 0 ? min(1, Double(downloadReceivedBytes) / Double(downloadExpectedBytes)) : 0
    }
    public var uploadFraction: Double {
        guard let n = chunkCount, n > 0 else { return 0 }
        return min(1, Double(uploadedChunks) / Double(n))
    }
    public var readySegmentURLs: [URL] { segments.compactMap(\.url) }
    public var nextChunk: Int? { missingRanges.first?.first }

    public enum TransferStep: Equatable, Sendable {
        case create, status, chunk(Int), complete, cancel
    }

    /// A restored missing-ranges list is only a hint. The session must confirm it before any PUT or complete.
    public func transferStep(reconciled: Bool) -> TransferStep? {
        guard !isTerminal, issue != .pairingChanged else { return nil }
        if cancelPending { return .cancel }
        switch state {
        case .queued: return .create
        case .uploading where reconciled: return nextChunk.map(TransferStep.chunk) ?? .complete
        case .uploading, .serverProcessing: return .status
        default: return nil
        }
    }
}

public struct MinutesStateMachine: Codable, Equatable, Sendable {
    public private(set) var recordings: [MinutesRecording] = []
    public var recording: MinutesRecording? { recordings.first { $0.state == .recording } }
    public subscript(id: UUID) -> MinutesRecording? { recordings.first { $0.id == id } }

    public init() {}

    @discardableResult
    public mutating func handleStarted(fileId: UInt32, recorderRef: String, at time: Date = Date(),
                                       id: UUID = UUID(), gatewayKey: String? = nil) -> UUID? {
        guard fileId > 0, recorderRef.wholeMatch(of: /[a-f0-9]{16,64}/) != nil,
              !recordings.contains(where: { $0.fileId == fileId || $0.id == id }) else { return nil }
        interruptRecording()
        let start = fileId > 1_500_000_000 ? min(time, Date(timeIntervalSince1970: Double(fileId))) : time
        recordings.insert(MinutesRecording(id: id, fileId: fileId, recorderRef: recorderRef,
                                            recordedAt: start, boundGatewayKey: gatewayKey), at: 0)
        return id
    }

    @discardableResult
    public mutating func handle(_ event: BeanEvent, recorderRef: String = "", at: Date = Date()) -> UUID? {
        switch event {
        case .started(let fileId): return handleStarted(fileId: fileId, recorderRef: recorderRef, at: at)
        case .paused:
            if let i = recordings.firstIndex(where: { $0.state == .recording }) { recordings[i].paused = true }
        case .stopped:
            guard let i = recordings.firstIndex(where: { $0.state == .recording }) else { return nil }
            recordings[i].paused = false
            recordings[i].state = recordings[i].issue == .pairingChanged ? .needsReview : .waitingFileFinalized
            return recordings[i].id
        default: break
        }
        return nil
    }

    public mutating func interruptRecording() {
        guard let i = recordings.firstIndex(where: { $0.state == .recording }) else { return }
        recordings[i].state = .needsReview
        recordings[i].paused = false
        if recordings[i].issue != .pairingChanged { recordings[i].issue = .interruptedRecording }
    }

    public mutating func recoverRecording(_ id: UUID, isRecording: Bool?, finalizedFileID: UInt32?) {
        guard let row = recording, row.id == id, isRecording == false else { return }
        if row.fileId == finalizedFileID { handle(.stopped) } else { interruptRecording() }
    }

    public mutating func restore() {
        for i in recordings.indices where recordings[i].isResumableDownload || recordings[i].state == .verifying {
            recordings[i].state = .waitingFileFinalized
        }
    }

    public mutating func checkGateway(_ key: String) {
        for i in recordings.indices {
            let row = recordings[i]
            guard !row.isTerminal, let old = row.boundGatewayKey, old != key else { continue }
            // Keep an active recording locked until its stop, even when pairing changes mid-capture.
            if row.state != .recording { recordings[i].state = .needsReview }
            recordings[i].issue = .pairingChanged
            recordings[i].retryAt = nil
        }
    }

    private func index(_ id: UUID, in states: [MinutesLocalState]) throws -> Int {
        guard let i = recordings.firstIndex(where: { $0.id == id }), states.contains(recordings[i].state),
              !recordings[i].cancelPending else { throw MinutesIssue.invalidTransition }
        guard recordings[i].issue != .pairingChanged else { throw MinutesIssue.pairingChanged }
        return i
    }

    @discardableResult
    public mutating func finalize(_ id: UUID, fileId: UInt32, durationMs: Int) throws -> Bool {
        let i = try index(id, in: [.waitingFileFinalized])
        guard recordings[i].fileId == fileId, durationMs > 0 else { throw MinutesIssue.incomplete }
        if durationMs < 1_500 {
            recordings.remove(at: i)
            return false
        }
        recordings[i].durationMs = durationMs
        recordings[i].downloadExpectedBytes = durationMs / 20 * 160
        recordings[i].state = .downloading
        recordings[i].issue = nil
        recordings[i].retryAt = nil
        return true
    }

    public mutating func progress(_ id: UUID, received: Int, expected: Int) throws {
        let i = try index(id, in: [.downloading])
        recordings[i].downloadReceivedBytes = max(0, received)
        recordings[i].downloadExpectedBytes = max(0, expected)
    }

    public mutating func resumeDownload(_ id: UUID, retryAt: Date? = nil) throws {
        let i = try index(id, in: [.downloading, .verifying, .waitingFileFinalized])
        recordings[i].state = .waitingFileFinalized
        recordings[i].retryAt = retryAt
    }

    public mutating func verifying(_ id: UUID) throws {
        let i = try index(id, in: [.downloading])
        recordings[i].state = .verifying
    }

    mutating func queue(_ id: UUID, audio: VerifiedMinutesAudio) throws {
        let i = try index(id, in: [.verifying])
        guard audio.fileId == recordings[i].fileId, audio.durationMs == recordings[i].durationMs,
              audio.marksMs.count <= 2000 else { throw MinutesIssue.incomplete }
        recordings[i].downloadReceivedBytes = recordings[i].downloadExpectedBytes
        recordings[i].audioSha256 = audio.sha256
        recordings[i].totalBytes = audio.totalBytes
        recordings[i].chunkSize = audio.chunkSize
        recordings[i].chunkCount = audio.chunkCount
        recordings[i].marksMs = audio.marksMs
        recordings[i].state = .queued
        recordings[i].attempts = 0
        recordings[i].issue = nil
    }

    public mutating func beginUpload(_ id: UUID, gatewayKey: String) throws {
        let i = try index(id, in: [.queued])
        guard !gatewayKey.isEmpty, recordings[i].boundGatewayKey.map({ $0 == gatewayKey }) ?? true else {
            throw MinutesIssue.pairingChanged
        }
        recordings[i].boundGatewayKey = gatewayKey
        recordings[i].creationPending = true
        recordings[i].retryAt = nil
    }

    /// A sparse create/complete response lacks segments. Get a full snapshot before declaring a terminal result.
    public mutating func receive(_ receipt: MinutesReceipt, for id: UUID, gatewayKey: String) throws {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { throw MinutesIssue.invalidTransition }
        var row = recordings[i]
        guard row.boundGatewayKey == gatewayKey, row.issue != .pairingChanged else { throw MinutesIssue.pairingChanged }
        guard !row.isTerminal, row.creationPending || row.hasServerSession,
              row.creationPending || receipt.recordingId == row.remoteID,
              [.queued, .uploading, .serverProcessing].contains(row.state) || row.cancelPending else {
            throw MinutesIssue.invalidTransition
        }
        if let chunk = receipt.chunkIndex {
            guard row.state == .uploading, !row.cancelPending,
                  let k = row.missingRanges.firstIndex(where: { $0[0] <= chunk && chunk <= $0[1] }) else {
                throw MinutesIssue.invalidTransition
            }
            let range = row.missingRanges.remove(at: k)
            if chunk < range[1] { row.missingRanges.insert([chunk + 1, range[1]], at: k) }
            if chunk > range[0] { row.missingRanges.insert([range[0], chunk - 1], at: k) }
            row.uploadedChunks += 1
        } else {
            guard let status = receipt.status else { throw MinutesIssue.invalidReceipt }
            row.creationPending = false
            row.errorCode = receipt.errorCode
            // Expiry discards only the server's chunks. Keep the complete local file for a new POST.
            if status == "cancelled", receipt.errorCode == "UPLOAD_EXPIRED", !row.cancelPending,
               (receipt.segments ?? []).isEmpty {
                row.hasServerSession = false
                row.serverRecordingID = nil
                row.serverStatus = nil
                row.uploadedChunks = 0
                row.missingRanges = []
                row.segments = []
                row.segmentCount = 0
                row.state = .needsReview
                row.issue = .incomplete
                row.attempts = 0
                row.retryAt = nil
                recordings[i] = row
                return
            }
            row.serverRecordingID = receipt.recordingId
            row.serverStatus = status
            row.hasServerSession = true
            if let parts = receipt.segments {
                row.segments = parts.sorted { $0.partNo < $1.partNo }
                row.segmentCount = receipt.segmentCount ?? parts.count
            }
            if status == "uploading" {
                try receipt.validateProgress(totalBytes: row.totalBytes)
                guard let size = receipt.chunkSize, let count = receipt.chunkCount, let uploaded = receipt.uploadedChunks,
                      let ranges = receipt.missingRanges, row.state != .serverProcessing else {
                    throw MinutesIssue.invalidReceipt
                }
                row.chunkSize = size
                row.chunkCount = count
                row.uploadedChunks = uploaded
                row.missingRanges = ranges
                row.state = .uploading
            } else {
                row.uploadedChunks = row.chunkCount ?? 0
                row.missingRanges = []
                switch status {
                case "cancelled": row.state = .cancelled
                case "ready" where receipt.segments != nil: row.state = .completed
                case "partial" where receipt.segments != nil: row.state = .partial
                case "unknown" where receipt.segments != nil: row.state = .needsReview
                case "failed" where receipt.segments != nil: row.state = .failed
                default: row.state = .serverProcessing
                }
                if row.isTerminal || ["ready", "partial", "failed", "unknown"].contains(status) {
                    row.cancelPending = false
                }
            }
        }
        row.issue = switch row.state {
        case .partial, .failed, .needsReview: .serverFailure
        case .cancelled: .cancelled
        default: nil
        }
        row.attempts = 0
        row.retryAt = nil
        recordings[i] = row
    }

    public mutating func fail(_ id: UUID, issue: MinutesIssue, now: Date = Date()) throws {
        guard let i = recordings.firstIndex(where: { $0.id == id }), !recordings[i].isTerminal,
              recordings[i].issue != .pairingChanged else { throw MinutesIssue.invalidTransition }
        if issue == .cancelled, recordings[i].cancelPending {
            recordings[i].creationPending = false
            recordings[i].cancelPending = false
            recordings[i].state = .cancelled
            recordings[i].issue = .cancelled
            recordings[i].errorCode = nil
            recordings[i].retryAt = nil
            return
        }
        recordings[i].attempts += 1
        recordings[i].issue = issue
        if issue == .network || issue == .serverUnavailable {
            let delay = min(1_800, 5 * pow(2, Double(min(recordings[i].attempts - 1, 9))))
            recordings[i].retryAt = now.addingTimeInterval(delay)
        } else if recordings[i].cancelPending {
            recordings[i].cancelPending = false
            recordings[i].retryAt = nil
            recordings[i].state = .needsReview
            recordings[i].errorCode = MinutesRecording.cancellationFailedCode
        } else {
            if [.serverQuotaExceeded, .unauthorized, .conflict].contains(issue) { recordings[i].creationPending = false }
            recordings[i].retryAt = nil
            recordings[i].state = [.conflict, .incomplete, .damagedAudio, .invalidReceipt].contains(issue)
                ? .needsReview : .failed
        }
    }

    public mutating func retry(_ id: UUID) throws {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].canRetry else {
            throw MinutesIssue.invalidTransition
        }
        let row = recordings[i]
        recordings[i].state = row.hasServerSession ? (row.needsLocalAudio ? .uploading : .serverProcessing)
            : (row.audioSha256 == nil ? .waitingFileFinalized : .queued)
        if row.errorCode == "UPLOAD_EXPIRED" { recordings[i].errorCode = nil }
        recordings[i].retryAt = nil
        recordings[i].issue = nil
        recordings[i].attempts = 0
    }

    public mutating func requestCancel(_ id: UUID) throws {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].canCancel else {
            throw MinutesIssue.invalidTransition
        }
        if recordings[i].canCancelLocally {
            recordings[i].state = .cancelled
            recordings[i].issue = .cancelled
        } else {
            recordings[i].cancelPending = true
            recordings[i].issue = nil
        }
        recordings[i].errorCode = nil
        recordings[i].retryAt = nil
    }
}
