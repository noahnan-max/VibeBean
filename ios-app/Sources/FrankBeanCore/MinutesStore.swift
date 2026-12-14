import Foundation
import Observation
import OpenBeanKit

@MainActor @Observable
public final class MinutesStore {
    private struct Index: Codable, Equatable {
        var routing = BeanRoutingState()
        var machine = MinutesStateMachine()
    }

    public let directory: URL
    private let indexURL: URL
    private let chunks: URL
    private var index: Index
    public var machine: MinutesStateMachine { index.machine }
    public var routing: BeanRoutingState { index.routing }
    public private(set) var storageError = false

    public init(directory: URL = URL.applicationSupportDirectory.appending(path: "BeanMinutes", directoryHint: .isDirectory),
                deferChunkCleanup: Bool = false) throws {
        self.directory = directory
        chunks = directory.appending(path: "chunks", directoryHint: .isDirectory)
        indexURL = directory.appending(path: "minutes-index.json")
        let fm = FileManager.default
        try fm.createDirectory(at: chunks, withIntermediateDirectories: true)
        try MinutesFiles.protect(directory)
        try MinutesFiles.protect(chunks)
        let exists = fm.fileExists(atPath: indexURL.path)
        let original = exists ? try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL)) : Index()
        var restored = original
        let rows = restored.machine.recordings
        guard Set(rows.map(\.id)).count == rows.count, rows.filter({ $0.state == .recording }).count <= 1,
              restored.routing.destination != .feishuMinutes || restored.routing.minutesConsentAccepted,
              rows.allSatisfy({ row in
                  row.marksMs.count <= 2000 && row.missingRanges.allSatisfy { $0.count == 2 } &&
                  row.recorderRef.wholeMatch(of: /[a-f0-9]{16,64}/) != nil &&
                  (1...VerifiedMinutesAudio.defaultChunkSize).contains(row.chunkSize)
              })
        else { throw MinutesIssue.invalidReceipt }
        restored.machine.restore()
        index = restored
        if !exists || restored != original { try persist(restored) }
        else { try MinutesFiles.protect(indexURL) }
        for row in rows where [.serverProcessing, .completed, .partial, .cancelled].contains(row.state) {
            removeLocalFiles(row.id)
        }
        if !deferChunkCleanup { cleanChunks() }
    }

    public func partURL(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".part") }
    public func audioURL(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".ogg") }
    public func chunkTempURL(_ id: UUID, index: Int) -> URL {
        chunks.appending(path: "\(id.uuidString)-\(index).bin")
    }

    public func availableLocalBytes() -> Int { MinutesFiles.available(at: directory) }

    public func prepareDownload(_ id: UUID, expectedFrames: Int) throws -> URL {
        let url = partURL(id)
        let existing = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        try MinutesFiles.checkSpace(max(0, expectedFrames * FrameSpool.recordSize - existing), available: availableLocalBytes())
        try MinutesFiles.create(url)
        try MinutesFiles.create(url.appendingPathExtension("marks"))
        return url
    }

    // The spool is the durable source of frame offsets. Publish progress at UI speed,
    // and persist the counters with the next transition instead of fsyncing twice a second.
    public func reportProgress(_ id: UUID, received: Int, expected: Int) {
        try? index.machine.progress(id, received: received, expected: expected)
    }

    private func persist(_ next: Index) throws {
        // Set protection on the replacement before renaming, so a failed write never publishes a preference.
        let tmp = directory.appending(path: ".minutes-index-\(UUID().uuidString).tmp")
        let fm = FileManager.default
        do {
            defer { try? fm.removeItem(at: tmp) }
            try MinutesFiles.create(tmp)
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            try handle.write(contentsOf: JSONEncoder().encode(next))
            try handle.synchronize()
            if fm.fileExists(atPath: indexURL.path) {
                _ = try fm.replaceItemAt(indexURL, withItemAt: tmp, options: .usingNewMetadataOnly)
            } else {
                try fm.moveItem(at: tmp, to: indexURL)
            }
            storageError = false
        } catch {
            storageError = true
            throw error
        }
    }

    @discardableResult
    public func update<T>(_ change: (inout MinutesStateMachine) throws -> T) throws -> T {
        var next = index
        let value = try change(&next.machine)
        if next != index {
            try persist(next)
            index = next
        }
        return value
    }

    public func setDestination(_ destination: CaptureDestination, acceptingConsent: Bool = false) throws {
        var next = index
        if acceptingConsent && destination == .feishuMinutes { next.routing.minutesConsentAccepted = true }
        guard destination == .frankAI || next.routing.minutesConsentAccepted else { throw MinutesIssue.invalidTransition }
        next.routing.destination = destination
        try persist(next)
        index = next
    }

    public func setHandover(_ state: BLEHandoverState, frankRecording: Bool) -> Result<Void, BLEHandoverError> {
        if state == .releasedToOfficialApp && (frankRecording || machine.recording != nil) {
            return .failure(.recordingInProgress)
        }
        var next = index
        next.routing.bleHandover = state
        // Off-channel verification can finish while Bluetooth belongs to the official app.
        if state == .releasedToOfficialApp {
            for row in machine.recordings where row.isResumableDownload {
                do { try next.machine.resumeDownload(row.id) }
                catch { return .failure(.persistenceFailed) }
            }
        }
        do {
            try persist(next)
            index = next
            return .success(())
        } catch { return .failure(.persistenceFailed) }
    }

    /// The destination and Frank mode travel with the start packet through identity verification.
    /// Pause and stop use the persisted active row. A repeated start never changes its owner.
    @discardableResult
    public func route(_ event: BeanEvent, at: Date, outbox: OutboxStore, destination: CaptureDestination? = nil,
                      frankMode: BeanMode? = nil, gatewayKey: String? = nil) throws -> UUID? {
        guard routing.allowsConnection else { return nil }
        switch event {
        case .started(let fileId):
            guard fileId > 0, !machine.recordings.contains(where: { $0.fileId == fileId }),
                  !outbox.machine.commands.contains(where: { $0.fileId == fileId }) else { return nil }
            if (destination ?? routing.destination) == .feishuMinutes {
                guard routing.minutesConsentAccepted, let ref = outbox.machine.recorderIdentity?.recorderRef else {
                    throw MinutesIssue.invalidTransition
                }
                if let active = outbox.machine.recording {
                    try outbox.update { $0.recoverRecording(active.id, isRecording: false, finalizedFileID: nil) }
                }
                return try update { $0.handleStarted(fileId: fileId, recorderRef: ref, at: at, gatewayKey: gatewayKey) }
            }
            if machine.recording != nil { try update { $0.interruptRecording() } }
            return try outbox.update { machine in
                let preference = machine.mode
                defer { machine.mode = preference }
                if let frankMode { machine.mode = frankMode }
                return machine.handle(event, at: at)
            }
        case .paused, .stopped:
            if machine.recording != nil { return try update { $0.handle(event, at: at) } }
        default: return nil
        }
        return try outbox.update { $0.handle(event, at: at) }
    }

    public func enqueue(_ id: UUID, audio: VerifiedMinutesAudio) throws {
        let url = audioURL(id)
        guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == audio.totalBytes else {
            throw MinutesIssue.damagedAudio
        }
        try MinutesFiles.protect(url)
        try update { try $0.queue(id, audio: audio) }
        removePart(id)
    }

    public func accept(_ receipt: MinutesReceipt, for id: UUID, gatewayKey: String) throws {
        try update { try $0.receive(receipt, for: id, gatewayKey: gatewayKey) }
        if machine[id]?.needsLocalAudio == false { removeLocalFiles(id) }
    }

    public func cancel(_ id: UUID) throws {
        try update { try $0.requestCancel(id) }
        removeLocalFiles(id)
    }

    public func removePart(_ id: UUID) {
        remove(partURL(id))
        remove(partURL(id).appendingPathExtension("marks"))
    }

    public func removeLocalFiles(_ id: UUID) {
        removePart(id)
        remove(audioURL(id))
        cleanChunks(for: id)
    }

    public func cleanChunks(for id: UUID? = nil, keeping active: Set<String> = []) {
        do {
            for file in try FileManager.default.contentsOfDirectory(at: chunks, includingPropertiesForKeys: nil)
                where file.pathExtension == "bin" && !active.contains(file.lastPathComponent) {
                if let id, !file.lastPathComponent.hasPrefix(id.uuidString + "-") { continue }
                remove(file)
            }
        } catch { storageError = true }
    }

    public func removeChunk(_ id: UUID, index: Int) { remove(chunkTempURL(id, index: index)) }

    private func remove(_ url: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do { try fm.removeItem(at: url) } catch { storageError = true }
    }
}
