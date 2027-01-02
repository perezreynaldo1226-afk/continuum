// Each hosted app's own keychain: one of Continuum's keychain access groups, "<team>.org.continuum.next.hosted.<n>".
// Continuum is signed with these groups; the runtime confines the app's keychain calls to its group, so it sees
// neither Continuum's items nor another hosted app's. A group is wiped when it's given out and when its app is
// removed with its data.

import ContinuumCore
import Foundation
import Security

/// The keychain steps the store takes when it gives out or takes back a slot (the system's, or a test's stand-in).
public protocol HostedKeychainAccess: Sendable {
    /// Empties the slot's group; false if Continuum can't use that group.
    func wipe(slot: Int) -> Bool
}

public struct SystemHostedKeychain: HostedKeychainAccess {
    public init() {}
    public func wipe(slot: Int) -> Bool { HostedKeychain.wipe(slot: slot) }
}

public enum HostedKeychain {
    /// How many hosted apps can have their own keychain at once; Continuum's signing lists this many groups.
    public static let slots = 16

    /// The groups Continuum's entitlements must list, for a team prefix.
    public static func groups(prefix: String) -> [String] { (1...slots).map { "\(prefix).org.continuum.next.hosted.\($0)" } }

    /// Continuum's own access-group prefix (its team, or SIMULATOR1-like values in the simulator), read from the
    /// group the system gives a new item by default.
    public static func prefix() -> String? {
        let probe: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "org.continuum.next.group-probe",
                                      kSecAttrAccount: UUID().uuidString, kSecValueData: Data(), kSecReturnAttributes: true]
        var result: CFTypeRef?
        guard SecItemAdd(probe as CFDictionary, &result) == errSecSuccess, let attributes = result as? [CFString: Any] else { return nil }
        SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "org.continuum.next.group-probe",
                       kSecAttrAccount: probe[kSecAttrAccount]!] as CFDictionary)
        guard let group = attributes[kSecAttrAccessGroup] as? String, let dot = group.firstIndex(of: "."), dot > group.startIndex else { return nil }
        return String(group[..<dot])
    }

    public static func group(slot: Int, prefix: String) -> String { "\(prefix).org.continuum.next.hosted.\(slot)" }

    static let classes = [kSecClassGenericPassword, kSecClassInternetPassword, kSecClassCertificate, kSecClassKey, kSecClassIdentity]

    /// Removes everything in the slot's group. True when the group is usable (Continuum is signed with it).
    @discardableResult
    public static func wipe(slot: Int) -> Bool {
        guard let prefix = prefix() else { return false }
        let group = group(slot: slot, prefix: prefix)
        for kind in classes {
            let status = SecItemDelete([kSecClass: kind, kSecAttrAccessGroup: group] as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { return false }
        }
        return usable(group)
    }

    /// Whether Continuum may use `group`: an item can be put there and taken out again.
    public static func usable(_ group: String) -> Bool {
        let account = UUID().uuidString
        let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "org.continuum.next.group-probe",
                                     kSecAttrAccount: account, kSecAttrAccessGroup: group, kSecValueData: Data()]
        guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return false }
        return SecItemDelete([kSecClass: kSecClassGenericPassword, kSecAttrService: "org.continuum.next.group-probe",
                              kSecAttrAccount: account, kSecAttrAccessGroup: group] as CFDictionary) == errSecSuccess
    }
}
