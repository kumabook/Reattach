//
//  NoiseKeyStore.swift
//  Reattach
//

import Foundation
import Security

/// Keeps each relay device's Noise private key in the Keychain, out of the
/// server list in UserDefaults. Keys stay on this device and are not backed up,
/// so a restored device pairs again.
enum NoiseKeyStore {
    private static let service = "tokyo.kumabook.tmux.reattach.noise"

    @discardableResult
    static func save(_ key: Data, for deviceID: String) -> Bool {
        let query = baseQuery(deviceID)
        let attributes: [CFString: Any] = [
            kSecValueData: key,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            return SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }

    static func load(for deviceID: String) -> Data? {
        var query = baseQuery(deviceID)
        query[kSecReturnData] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }

    static func delete(for deviceID: String) {
        SecItemDelete(baseQuery(deviceID) as CFDictionary)
    }

    private static func baseQuery(_ deviceID: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: deviceID]
    }
}
