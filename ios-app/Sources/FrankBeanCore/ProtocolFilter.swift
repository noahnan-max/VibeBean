import OpenBeanKit

public enum BeanEvent: Equatable, Sendable {
    case started(fileId: UInt32)
    case stopped
    case paused
    case charging(recorder: Bool, chargingCase: Bool)
    case battery(recorder: Int?, chargingCase: Int?)
}

public enum ProtocolFilter {
    public static func finalizedFile(_ id: UInt32, in files: [RecordingFile]) -> RecordingFile? {
        // Older 1A/0E lists omit endTime. A reported zero means the file is still open.
        files.first { $0.id == id && $0.durationMs > 0 && $0.endTime != 0 }
    }

    public static func isFileDone(_ packet: Packet, for fileId: UInt32) -> Bool {
        // Link's assembler has already checked the frame length and checksum.
        guard packet.raw.count >= 19, packet.isSuccess, packet.type == 0x1a, packet.id == Rx.fileDone else { return false }
        return fileId > 0 && readU32(packet.raw, 14) == fileId
    }

    // Link has already assembled the packet. Validate again so callers can pass raw fixtures safely.
    public static func parse(_ raw: [UInt8]) -> BeanEvent? {
        guard raw.count >= 10, raw.starts(with: [0x09, 0xff, 0, 0]),
              readU16(raw, 7) == raw.count, Frame.checksum(raw.dropLast()) == raw.last else { return nil }
        let p = Packet(raw: raw)
        guard p.isSuccess else { return nil }
        switch (p.type, p.id) {
        case (0x1a, 0x06) where p.payload.count >= 4:
            let id = readU32(raw, 9)
            return id > 0 ? .started(fileId: id) : nil
        case (0x18, 0x82):
            switch p.payload.first {
            case 0: return .stopped
            case 2: return .paused
            default: return nil
            }
        case (0x01, 0x04) where p.payload.count >= 2:
            return .charging(recorder: raw[9] == 1, chargingCase: raw[10] == 1)
        case (0x01, 0x03):
            if case let .battery(bean, box) = DeviceEvent(packet: p) {
                return .battery(recorder: bean, chargingCase: box)
            }
            return nil
        default: return nil
        }
    }
}
