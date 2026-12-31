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

/// One text value in the Keychain group the app and its share extension both read.
nonisolated struct SharedKeychainItem {
    /// The group both targets are entitled to, with the signing team's prefix the build puts in `Info.plist`.
    static let group = Bundle.main.object(forInfoDictionaryKey: "TagSessionKeychainGroup") as? String

    let service: String
    let account: String

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    /// The stored value, or `nil` when there is none.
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

    /// Stores a value, replacing any earlier one. It is readable only on this device after its first unlock.
    ///
    /// - Throws: ``KeychainError`` when the value can't be saved.
    func save(_ value: String) throws {
        delete()
        var item = query
        item[kSecAttrAccessGroup as String] = Self.group
        item[kSecValueData as String] = Data(value.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }

    /// Deletes the value.
    func delete() {
        SecItemDelete(query as CFDictionary)
    }

    /// Moves a service's values that older builds kept for the app alone into the shared group.
    ///
    /// A value that can't be moved stays where it is, where the app still reads it.
    ///
    /// - Parameter service: The Keychain service the values are filed under.
    static func shareExisting(service: String) {
        guard let group else { return }
        let lookup: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]]
        else { return }
        for item in items {
            guard let account = item[kSecAttrAccount as String] as? String,
                  let currentGroup = item[kSecAttrAccessGroup as String] as? String,
                  currentGroup != group
            else { continue }
            var target = SharedKeychainItem(service: service, account: account).query
            target[kSecAttrAccessGroup as String] = group
            SecItemDelete(target as CFDictionary)
            target[kSecAttrAccessGroup as String] = currentGroup
            SecItemUpdate(target as CFDictionary, [kSecAttrAccessGroup as String: group] as CFDictionary)
        }
    }
}

/// Keeps one API origin's bearer token in the Keychain, where the share extension can read it too.
nonisolated struct KeychainTokenStore: SessionTokenStore {
    /// The Keychain service every session token is filed under.
    static let service = "com.sahbuilds.tag.session"

    /// The API origin the token belongs to, so a PR environment's session never goes to production.
    let origin: URL

    private var item: SharedKeychainItem {
        SharedKeychainItem(service: Self.service, account: origin.absoluteString)
    }

    func read() -> String? {
        item.read()
    }

    func save(_ token: String) throws {
        try item.save(token)
    }

    func delete() {
        item.delete()
    }

    /// Lets the share extension read the sessions older builds kept for the app alone, so nobody has to sign in again.
    static func shareExistingSessions() {
        SharedKeychainItem.shareExisting(service: service)
    }
}
