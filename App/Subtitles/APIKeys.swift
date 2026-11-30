import Foundation
import Security

/// Translation API keys, stored in the macOS login Keychain under Cascade's own service name.
enum APIKeys {
    private static let cascadeService = "io.github.parthiv2412.cascade.apikeys"

    private static func query(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func read(service: String, account: String) -> String? {
        var q = query(service: service, account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }
        return value
    }

    /// The saved key for a provider, if any.
    static func key(for provider: TranslationProvider) -> String? {
        read(service: cascadeService, account: provider.rawValue)
    }

    @discardableResult
    static func save(_ value: String, for provider: TranslationProvider) -> Bool {
        SecItemDelete(query(service: cascadeService, account: provider.rawValue) as CFDictionary)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        var add = query(service: cascadeService, account: provider.rawValue)
        add[kSecValueData as String] = Data(trimmed.utf8)
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func remove(_ provider: TranslationProvider) {
        SecItemDelete(query(service: cascadeService, account: provider.rawValue) as CFDictionary)
    }
}
