import Foundation
import Security

/// Ключи API, по одному на службу. Хранятся только в Keychain этого телефона: не в проекте, не в настройках и не в резервной копии iCloud.
enum Keychain {
    private static func base(_ service: ChatService) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.mk.kadr." + service.company.lowercased(),
         kSecAttrAccount as String: "api-key"]
    }

    static func key(_ service: ChatService) -> String? {
        var query = base(service)
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ key: String, for service: ChatService) throws {
        delete(service)
        var item = base(service)
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw ChatError.message("Ключ не сохранён в Keychain, код \(status).") }
    }

    static func delete(_ service: ChatService) { SecItemDelete(base(service) as CFDictionary) }
}
