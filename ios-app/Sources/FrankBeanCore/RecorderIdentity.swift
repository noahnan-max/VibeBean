import Foundation

/// A scan result is a choice for the user, never a saved binding.
public struct RecorderCandidate: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let mac: String?
    public let rssi: Int

    public init(id: UUID, name: String, mac: String?, rssi: Int) {
        self.id = id
        self.name = name.isEmpty ? "录音豆" : name
        self.mac = mac
        self.rssi = rssi
    }

    public var addressLabel: String {
        if let mac, !mac.isEmpty { return "MAC " + mac }
        return "设备编号尾号 " + id.uuidString.suffix(4)
    }
}

/// 01/01 reports the case MAC, which is distinct from the advertised recorder MAC.
/// A direct CoreBluetooth reconnect does not necessarily include an advertisement.
public struct RecorderIdentity: Codable, Equatable, Sendable {
    public let id: UUID
    private let serialHash: String?
    private let caseMAC: String?
    private let advertisedMAC: String?

    public var recorderRef: String {
        serialHash ?? HMACSigner.sha256(Data((caseMAC ?? id.uuidString).lowercased().utf8))
    }

    public init(id: UUID, serial: String, caseMAC: String, advertisedMAC: String?) throws {
        let serial = serial.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let address = caseMAC.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !serial.isEmpty || !address.isEmpty else { throw BeanIssue.recorderMismatch }
        self.id = id
        self.serialHash = serial.isEmpty ? nil : HMACSigner.sha256(Data(serial.utf8))
        self.caseMAC = address.isEmpty ? nil : address
        self.advertisedMAC = advertisedMAC?.uppercased()
    }

    public func matches(_ other: Self) -> Bool {
        guard id == other.id else { return false }
        if let advertisedMAC, let observed = other.advertisedMAC, advertisedMAC != observed { return false }
        if let serialHash { return serialHash == other.serialHash }
        return caseMAC != nil && caseMAC == other.caseMAC
    }
}

extension CommandStateMachine {
    /// The legacy UUID may restrict the list, but cannot authorize first connection.
    public func connectionTarget(confirmedID: UUID? = nil) -> UUID? {
        if let recorderIdentity { return recorderIdentity.id == peripheralID ? peripheralID : nil }
        guard peripheralID == nil || confirmedID == peripheralID else { return nil }
        return confirmedID
    }
}
