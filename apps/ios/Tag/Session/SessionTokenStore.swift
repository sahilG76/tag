import Foundation
import Security

/// Keeps the signed-in session's bearer token.
nonisolated protocol SessionTokenStore: Sendable {
    /// The stored token, or `nil` when signed out.
    func read() -> String?
    /// Stores a token, replacing any earlier one.
    ///
    /// - Throws: ``KeychainError`` when the token can't be saved.
    func save(_ token: String) throws
    /// Forgets the token.
    func delete()
}

/// A Keychain failure, with the `OSStatus` it returned.
nonisolated struct KeychainError: Error, Equatable {
    let status: OSStatus
}

/// Keeps one API origin's bearer token in the Keychain, readable only on this device after its first unlock.
nonisolated struct KeychainTokenStore: SessionTokenStore {
    /// The Keychain service every session token is filed under.
    static let service = "com.sahbuilds.tag.session"

    /// The API origin the token belongs to, so a PR environment's session never goes to production.
    let origin: URL

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: origin.absoluteString,
        ]
    }

    func read() -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func save(_ token: String) throws {
        delete()
        var item = query
        item[kSecValueData as String] = Data(token.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    func delete() {
        SecItemDelete(query as CFDictionary)
    }
}
