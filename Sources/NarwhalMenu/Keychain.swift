import Foundation
import Security

protocol SecretStore {
    func read() throws -> String?
    func write(_ key: String) throws
    func delete() throws
}

struct Keychain: SecretStore {
    var account = "api.fuckip.me"
    var label = "独角鲸云"
    enum Issue: Error { case unavailable }
    private var selector: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "local.narwhalmenu.api",
         kSecAttrAccount as String: account]
    }

    func read() throws -> String? {
        var query = selector
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var ref: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &ref)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = ref as? Data,
              let value = String(data: data, encoding: .utf8) else { throw Issue.unavailable }
        return value
    }

    func write(_ key: String) throws {
        let values: [String: Any] = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(selector as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            var insert = selector.merging(values) { _, new in new }
            insert[kSecAttrLabel as String] = "WhaleDock · " + label
            insert[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            status = SecItemAdd(insert as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Issue.unavailable }
    }

    func delete() throws {
        let status = SecItemDelete(selector as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw Issue.unavailable }
    }
}
