import Foundation
import OpenBeanKit

/// Only audio that passed the device and container checks can enter the outbox.
public struct VerifiedAudio: Sendable {
    public static let byteLimit = 10 * 1024 * 1024
    let data: Data
    let fileId: UInt32
    let durationMs: Int
    let sha256: String

    static func check(file: RecordingFile, headId: UInt32?, wireBytes: Int, firstSeq: UInt32?,
                      frames: Int, missingSeqs: Int, gotDone: Bool, decrypted: Bool) throws {
        guard file.id > 0, headId == file.id, gotDone, decrypted, missingSeqs == 0, firstSeq == 0,
              frames > 0, wireBytes == frames * 166, Int(file.durationMs) == frames * 20
        else { throw BeanIssue.incomplete }
    }

    static func checkContainer(_ data: Data) throws {
        guard data.count <= byteLimit else { throw BeanIssue.tooLarge }
        guard data.starts(with: Array("OggS".utf8) + [0, 2]), data.count >= 47,
              data.dropFirst(28).starts(with: "OpusHead".utf8) else { throw BeanIssue.damagedAudio }
    }

    init(file: RecordingFile, data: Data) throws {
        try Self.checkContainer(data)
        self.data = data
        fileId = file.id
        durationMs = Int(file.durationMs)
        sha256 = HMACSigner.sha256(data)
    }

    // FrameSpool uses OpenBeanKit's streaming OggOpusWriter. It normally permits filling
    // gaps. Prove an exact 0..<N range before muxing and reject any filler on readback.
    public static func wrap(file: RecordingFile, result: DownloadResult, spool: FrameSpool) throws -> VerifiedAudio {
        guard result.stop == .done, result.fileId == file.id, result.offset == 0,
              let head = result.head, head.errorCode == 0,
              result.check.verdict == .complete, result.received == spool.received,
              result.received.contiguousCount(from: 0) == spool.count,
              result.newFrames == spool.count, spool.writeError == nil else { throw BeanIssue.incomplete }
        try check(file: file, headId: head.fileId, wireBytes: Int(head.size), firstSeq: result.firstSliceSeq,
                  frames: spool.count, missingSeqs: result.check.missing, gotDone: result.gotDone,
                  decrypted: result.tocConsistency >= DownloadCheck.minTOCConsistency)
        let dest = spool.url.appendingPathExtension("ogg")
        defer { try? FileManager.default.removeItem(at: dest) }
        let written = try spool.writeOgg(to: dest, first: 0, count: spool.count)
        guard written.filled == 0, written.frames == spool.count else { throw BeanIssue.incomplete }
        guard let size = try dest.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= byteLimit
        else { throw BeanIssue.tooLarge }
        return try VerifiedAudio(file: file, data: Data(contentsOf: dest))
    }
}
