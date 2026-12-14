import CryptoKit
import Foundation
import OpenBeanKit

enum MinutesFiles {
    static let reserve = 200 * 1024 * 1024

    static func available(at directory: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: directory.path)
        return (attributes?[.systemFreeSize] as? NSNumber)?.intValue ?? 0
    }

    static func checkSpace(_ required: Int, available: Int) throws {
        guard required >= 0, available >= reserve, required <= available - reserve else {
            throw MinutesIssue.insufficientLocalStorage
        }
    }

    static func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath: url.path)
        var item = url
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try item.setResourceValues(flags)
        #endif
    }

    static func create(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path), !fm.createFile(atPath: url.path, contents: nil) {
            throw MinutesIssue.insufficientLocalStorage
        }
        try protect(url)
    }
}

public struct VerifiedMinutesAudio: Sendable {
    public let fileId: UInt32
    public let durationMs: Int
    public let totalBytes: Int
    public let chunkSize: Int
    public let chunkCount: Int
    public let sha256: String
    public let marksMs: [Int]

    public static let defaultChunkSize = 2 * 1024 * 1024
    private static let bufferSize = 256 * 1024

    public static func wrapToDisk(file: RecordingFile, result: DownloadResult, spool: FrameSpool,
                                  destinationURL: URL, chunkSize: Int = defaultChunkSize,
                                  availableBytes: Int? = nil) throws -> Self {
        let duration = Int(file.durationMs)
        let frames = duration / 20
        guard file.id > 0, result.fileId == file.id, spool.writeError == nil, spool.received == result.received,
              frames > 0, duration == frames * 20, spool.count == frames,
              spool.received.contiguousCount(from: 0) == frames,
              result.check.verdict == .complete || result.gotDone,
              result.head.map({ $0.errorCode == 0 && $0.fileId == file.id }) ?? true else {
            throw MinutesIssue.incomplete
        }
        guard spool.tocConsistency >= DownloadCheck.minTOCConsistency else { throw MinutesIssue.damagedAudio }
        guard (1...defaultChunkSize).contains(chunkSize), destinationURL != spool.url else {
            throw MinutesIssue.invalidTransition
        }
        try MinutesFiles.checkSpace(frames * 170, available: availableBytes ??
            MinutesFiles.available(at: destinationURL.deletingLastPathComponent()))
        try Task.checkCancellation()
        let written = try spool.writeOgg(to: destinationURL, first: 0, count: frames)
        do {
            try MinutesFiles.protect(destinationURL)
            guard written.frames == frames, written.filled == 0 else { throw MinutesIssue.incomplete }
            let input = try FileHandle(forReadingFrom: destinationURL)
            defer { try? input.close() }
            let audio = try stream(input, to: nil, count: nil)
            var marks = [Int]()
            for seq in spool.marks {
                let ms = min(Int(seq) * 20, duration)
                if marks.last != ms { marks.append(ms) }
                if marks.count == 2_000 { break }
            }
            return Self(fileId: file.id, durationMs: duration, totalBytes: audio.byteCount,
                        chunkSize: chunkSize, chunkCount: 1 + (audio.byteCount - 1) / chunkSize,
                        sha256: audio.sha256, marksMs: marks)
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }

    public static func extractChunk(from url: URL, index: Int, chunkSize: Int, totalBytes: Int,
                                    to tempURL: URL) throws -> (byteCount: Int, sha256: String) {
        guard totalBytes > 0, (1...defaultChunkSize).contains(chunkSize), index >= 0,
              index <= (totalBytes - 1) / chunkSize, url != tempURL else { throw MinutesIssue.invalidTransition }
        let offset = index * chunkSize
        let length = min(chunkSize, totalBytes - offset)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        guard try input.seekToEnd() == UInt64(totalBytes) else { throw MinutesIssue.damagedAudio }
        try input.seek(toOffset: UInt64(offset))
        let folder = tempURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try MinutesFiles.protect(folder)
        try MinutesFiles.checkSpace(length, available: MinutesFiles.available(at: folder))
        do {
            try MinutesFiles.create(tempURL)
            let output = try FileHandle(forWritingTo: tempURL)
            defer { try? output.close() }
            try output.truncate(atOffset: 0)
            return try stream(input, to: output, count: length)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
    }

    // Drain autoreleased FileHandle buffers inside each iteration, including on long background transfers.
    private static func stream(_ input: FileHandle, to output: FileHandle?, count: Int?) throws
        -> (byteCount: Int, sha256: String) {
        var hash = SHA256()
        var bytes = 0
        while bytes < (count ?? Int.max) {
            try Task.checkCancellation()
            let length = min(bufferSize, (count ?? Int.max) - bytes)
            let read = try autoreleasepool { () throws -> Int in
                guard let data = try input.read(upToCount: length), !data.isEmpty else { return 0 }
                if output == nil, bytes == 0 {
                    guard data.count >= 47, data.starts(with: [79, 103, 103, 83, 0, 2]),
                          data.dropFirst(28).starts(with: "OpusHead".utf8) else { throw MinutesIssue.damagedAudio }
                }
                hash.update(data: data)
                try output?.write(contentsOf: data)
                return data.count
            }
            if read == 0 { break }
            bytes += read
        }
        guard bytes > 0, count == nil || count == bytes else { throw MinutesIssue.damagedAudio }
        return (bytes, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}
