import Foundation
import Observation

/// A single writer serializes button, URLSession and user actions. Publish changes only after rename.
@MainActor @Observable
public final class OutboxStore {
    public private(set) var machine: CommandStateMachine
    public private(set) var storageError = false
    public let directory: URL
    private let indexURL: URL

    public init(directory: URL) throws {
        self.directory = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                             ofItemAtPath: directory.path)
        var root = directory
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try root.setResourceValues(flags)
        #endif
        let url = directory.appending(path: "outbox.json")
        let alternate = directory.appending(path: "index.json")
        indexURL = !fm.fileExists(atPath: url.path) && fm.fileExists(atPath: alternate.path) ? alternate : url
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])
        var state = CommandStateMachine()
        if fm.fileExists(atPath: indexURL.path) {
            // A temporarily locked file is not a corrupt index. Propagate read errors without moving audio.
            let data = try Data(contentsOf: indexURL)
            do {
                state = try JSONDecoder().decode(CommandStateMachine.self, from: data)
                guard Set(state.commands.map(\.id)).count == state.commands.count else { throw BeanIssue.conflict }
            } catch {
                try Self.quarantine(files, in: directory)
                throw error // Preserve the original index and fail closed.
            }
        }
        machine = state
        try update { $0.restore() }
        // A termination can happen between audio and index renames, or before post-ACK unlink.
        let live = Set(machine.commands.filter(\.needsAudio).map { audioURL($0.id).lastPathComponent })
        let resolved = Set(machine.commands.filter { $0.serverStatus != nil || $0.issue == .cancelled }
            .map { audioURL($0.id).lastPathComponent })
        try Self.quarantine(files.filter { !live.contains($0.lastPathComponent) && !resolved.contains($0.lastPathComponent) },
                            in: directory)
        for file in files {
            let name = file.lastPathComponent
            guard let prefix = name.split(separator: ".").first, UUID(uuidString: String(prefix)) != nil,
                  resolved.contains(name) || ["part", "marks", "tmp"].contains(file.pathExtension) else { continue }
            remove(file)
        }
    }

    private static func quarantine(_ files: [URL], in directory: URL) throws {
        let fm = FileManager.default
        let folder = directory.appending(path: "quarantine", directoryHint: .isDirectory)
        for file in files where file.pathExtension.lowercased() == "ogg" {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            var destination = folder.appending(path: file.lastPathComponent)
            if fm.fileExists(atPath: destination.path) {
                destination = folder.appending(path: UUID().uuidString + ".ogg")
            }
            try fm.moveItem(at: file, to: destination)
        }
    }

    public func audioURL(_ id: UUID) -> URL { directory.appending(path: id.uuidString + ".ogg") }

    private func write(_ data: Data, to url: URL) throws {
        do {
            #if os(iOS)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: url, options: .atomic)
            #endif
        } catch {
            storageError = true
            throw error
        }
    }

    private func remove(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) } catch { storageError = true }
    }

    @discardableResult
    public func update<T>(_ change: (inout CommandStateMachine) throws -> T) throws -> T {
        var next = machine
        let value = try change(&next)
        if next != machine {
            try write(JSONEncoder().encode(next), to: indexURL)
            machine = next
        }
        return value
    }

    public func enqueue(_ id: UUID, audio: VerifiedAudio) throws {
        guard let row = machine[id] else { throw BeanIssue.invalidTransition }
        if let hash = row.audioSha256 {
            guard hash == audio.sha256, row.fileId == audio.fileId else { throw BeanIssue.conflict }
            return
        }
        let url = audioURL(id)
        do {
            try update {
                try $0.queue(id, audio: audio)
                try write(audio.data, to: url)
            }
        } catch {
            remove(url)
            throw error
        }
    }

    public func checkedFile(_ id: UUID) throws -> URL {
        let url = audioURL(id)
        guard let row = machine[id], row.needsAudio,
              let body = try? Data(contentsOf: url, options: .mappedIfSafe),
              HMACSigner.sha256(body) == row.audioSha256 else { throw BeanIssue.damagedAudio }
        try VerifiedAudio.checkContainer(body)
        return url
    }

    public func accept(_ receipt: GatewayReceipt) throws {
        guard receipt.ok else { throw BeanIssue.invalidReceipt }
        try update { try $0.receive(receipt) }
        remove(audioURL(receipt.commandId))
    }

    public func cancelLocal(_ id: UUID) throws {
        try update { try $0.cancelLocal(id) }
        remove(audioURL(id))
    }
}
