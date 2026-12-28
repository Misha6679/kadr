import Foundation
import Security

/// Ключ Anthropic API. Хранится только в Keychain этого телефона: не в проекте, не в настройках и не в резервной копии iCloud.
enum Keychain {
    private static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.mk.kadr.anthropic",
        kSecAttrAccount as String: "api-key"
    ]

    static var key: String? {
        var query = base
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String) throws {
        SecItemDelete(base as CFDictionary)
        var item = base
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw ClaudeError.message("Ключ не сохранён в Keychain, код \(status).") }
    }

    static func delete() { SecItemDelete(base as CFDictionary) }
}
