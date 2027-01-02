// Keychain-backed persistence for `AppleDeveloperSession` so signed-in sessions can survive
// app restarts for automatic renewal without ever writing tokens to UserDefaults or plaintext files.

import AccountEngine
import ContinuumCore
import Foundation
#if canImport(Security)
import Security
#endif

public struct StoredAppleSession: Codable, Equatable, Sendable {
    public let account: AccountRef
    public let accountID: String
    public let token: String
    public let expires: Date?
    public let name: String

    public init(account: AccountRef, session: AppleDeveloperSession) {
        self.account = account
        self.accountID = session.accountID
        self.token = session.token
        self.expires = session.expires
        self.name = session.name
    }

    public var developerSession: AppleDeveloperSession {
        AppleDeveloperSession(accountID: accountID, token: token, expires: expires, name: name)
    }
}

public protocol AppleSessionStore: Sendable {
    func save(_ session: StoredAppleSession) async throws
    func load(accountEmail: String) async throws -> StoredAppleSession?
    func delete(accountEmail: String) async throws
}

public actor InMemoryAppleSessionStore: AppleSessionStore {
    private var storage: [String: StoredAppleSession] = [:]

    public init() {}

    public func save(_ session: StoredAppleSession) {
        storage[session.account.id.lowercased()] = session
    }

    public func load(accountEmail: String) -> StoredAppleSession? {
        storage[accountEmail.lowercased()]
    }

    public func delete(accountEmail: String) {
        storage[accountEmail.lowercased()] = nil
    }
}

#if canImport(Security)
public struct KeychainAppleSessionStore: AppleSessionStore {
    public let service: String

    public init(service: String = "org.continuum.next.apple-session") {
        self.service = service
    }

    public func save(_ session: StoredAppleSession) throws {
        let data = try JSONEncoder().encode(session)
        let accountKey = session.account.id.lowercased()
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountKey,
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        addQuery[kSecAttrSynchronizable as String] = kCFBooleanFalse as Any
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw AccountError.unreadable
        }
    }

    public func load(accountEmail: String) throws -> StoredAppleSession? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountEmail.lowercased(),
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
            kSecReturnData as String: kCFBooleanTrue as Any,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw AccountError.unreadable
        }
        return try JSONDecoder().decode(StoredAppleSession.self, from: data)
    }

    public func delete(accountEmail: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: accountEmail.lowercased(),
            kSecUseDataProtectionKeychain as String: kCFBooleanTrue as Any,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AccountError.unreadable
        }
    }
}
#endif
