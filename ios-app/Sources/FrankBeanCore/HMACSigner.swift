import CryptoKit
import Foundation

public enum HMACSigner {
    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    public static func signature(method: String, path: String, timestamp: String, nonce: String,
                                 deviceId: String, bodySha256: String, deviceSecret: String) -> String {
        let pathOnly = String(path.prefix { $0 != "?" && $0 != "#" })
        let canonical = [method.uppercased(), pathOnly, timestamp, nonce, deviceId, bodySha256]
            .joined(separator: "\n")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8),
                                                   using: SymmetricKey(data: Data(deviceSecret.utf8)))
        return hex(mac)
    }
}
