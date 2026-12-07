import Foundation
import Security

protocol VaultStorage {
    func save<T: Encodable>(_ value: T, key: String) throws
    func load<T: Decodable>(_ type: T.Type, key: String) -> T?
    func delete(key: String)
}

final class KeychainStore: VaultStorage {
    static let shared = KeychainStore()
    private let service = "com.shuttleseat.ios.vault"

    private init() {}

    func save<T: Encodable>(_ value: T, key: String) throws {
        let data = try JSONEncoder().encode(value)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        let updateFields: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateFields as CFDictionary)
        if updateStatus == errSecSuccess { return }
        if updateStatus != errSecItemNotFound {
            throw NSError(domain: "KeychainStore", code: Int(updateStatus), userInfo: [NSLocalizedDescriptionKey: "Keychain 更新失败 (\(updateStatus))"])
        }
        var attributes = query
        attributes[kSecValueData as String] = data
        attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let addStatus = SecItemAdd(attributes as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(query as CFDictionary, updateFields as CFDictionary)
            if retryStatus == errSecSuccess { return }
            throw NSError(domain: "KeychainStore", code: Int(retryStatus), userInfo: [NSLocalizedDescriptionKey: "Keychain 更新失败 (\(retryStatus))"])
        }
        guard addStatus == errSecSuccess else {
            throw NSError(domain: "KeychainStore", code: Int(addStatus), userInfo: [NSLocalizedDescriptionKey: "Keychain 保存失败 (\(addStatus))"])
        }
    }

    func load<T: Decodable>(_ type: T.Type, key: String) -> T? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    func delete(key: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
        SecItemDelete(query as CFDictionary)
    }
}
