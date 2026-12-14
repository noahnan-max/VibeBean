import Foundation
import FrankBeanCore
import Security

enum KeychainStore {
    private static var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.noah.frankbean.gateway",
         kSecAttrAccount as String: "pairing"]
    }

    static func load() throws -> Pairing? {
        var query = key
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let result = SecItemCopyMatching(query as CFDictionary, &item)
        if result == errSecItemNotFound { return nil }
        guard result == errSecSuccess, let data = item as? Data else { throw BeanIssue.pairing }
        return try JSONDecoder().decode(Pairing.self, from: data)
    }

    static func save(_ pairing: Pairing) throws {
        let values: [String: Any] = [
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            kSecValueData as String: try JSONEncoder().encode(pairing)
        ]
        var result = SecItemUpdate(key as CFDictionary, values as CFDictionary)
        if result == errSecItemNotFound {
            result = SecItemAdd(key.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard result == errSecSuccess else { throw BeanIssue.pairing }
    }
}
