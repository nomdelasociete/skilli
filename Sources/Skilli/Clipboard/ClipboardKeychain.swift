import CryptoKit
import Foundation
import Security
import SkilliCore

/// Separate from the accounts whose keys can be replaced in Settings.
/// Never update or delete an existing key, even when encryption is off.
struct ClipboardKeychain: ClipboardKeyProvider {
    func key(createIfMissing: Bool) throws -> SymmetricKey {
        #if DEBUG || SKILLI_SELFTEST || SKILLI_TRACE
        let service = "com.nomdelasociete.Skilli.Clipboard.development"
        #else
        let service = "com.nomdelasociete.Skilli.Clipboard"
        #endif
        var item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "history-v1",
            kSecAttrSynchronizable as String: false
        ]
        var query = item
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        switch SecItemCopyMatching(query as CFDictionary, &result) {
        case errSecSuccess:
            guard let data = result as? Data, data.count == 32 else { throw ClipboardProtectionError.keyUnavailable }
            return SymmetricKey(data: data)
        case errSecItemNotFound:
            guard createIfMissing else { throw ClipboardProtectionError.keyMissing }
            let key = SymmetricKey(size: .bits256)
            item[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { throw ClipboardProtectionError.keyUnavailable }
            return key
        default:
            throw ClipboardProtectionError.keyUnavailable
        }
    }
}
