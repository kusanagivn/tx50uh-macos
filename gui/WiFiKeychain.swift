import Foundation
import Security

actor WiFiKeychain {
    static let shared = WiFiKeychain()
    private let service: String

    init(service: String = "local.tx50uh.wifi.network-password") {
        self.service = service
    }

    private func query(for account: String? = nil) -> [String: Any] {
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        if let account { attributes[kSecAttrAccount as String] = account }
        return attributes
    }

    func savedAccounts() throws -> [String] {
        var attributes = query()
        attributes[kSecMatchLimit as String] = kSecMatchLimitAll
        attributes[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        try check(status)
        return (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
    }

    func contains(_ account: String) throws -> Bool {
        var attributes = query(for: account)
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return false }
        try check(status)
        return true
    }

    func password(for account: String) throws -> String? {
        var attributes = query(for: account)
        attributes[kSecMatchLimit as String] = kSecMatchLimitOne
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            throw KeychainError(status: errSecDecode)
        }
        return value
    }

    func save(_ password: String, for account: String, networkName: String) throws {
        let match = query(for: account)
        let data = Data(password.utf8)
        var attributes = match
        attributes[kSecValueData as String] = data
        attributes[kSecAttrLabel as String] = "TX50UH Wi-Fi — \(networkName)"

        let status = SecItemAdd(attributes as CFDictionary, nil)
        if status == errSecDuplicateItem {
            try check(SecItemUpdate(match as CFDictionary, [kSecValueData as String: data] as CFDictionary))
        } else {
            try check(status)
        }
    }

    func forget(_ account: String) throws {
        let status = SecItemDelete(query(for: account) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private func check(_ status: OSStatus) throws {
        if status != errSecSuccess { throw KeychainError(status: status) }
    }

    struct KeychainError: LocalizedError {
        let status: OSStatus

        var errorDescription: String? {
            SecCopyErrorMessageString(status, nil) as String? ?? "Keychain (\(status))"
        }
    }
}
