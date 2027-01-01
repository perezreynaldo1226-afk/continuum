import Foundation
import Security

// Compile alongside the CONTINUUM PRIVATE SERVER STORE section of the patched LiveContainer's
// LiveContainerSwiftUI/Utilities/ContinuumPrivateServerStore.swift and its ACCOUNT RULES (for ContinuumServerFile).
// The store's own switch code, run against a keychain in memory where any call can be made to fail: nothing saved is
// ever removed, nothing is switched unless the setup in use reads back whole, and an unconfirmed switch is put back
// or reported as unknown.

/// Generic passwords by account, device certificates by label, keys by tag. Every call can be failed on purpose.
final class FakeKeychain {
    var passwords: [String: Data] = [:]
    var certificates: Set<String> = []
    var keys: Set<Data> = []
    var deletes: [String] = []
    var writes = 0
    var failRead: (String) -> OSStatus? = { _ in nil }   // account → status to return instead
    var failUpdate: (Data) -> OSStatus? = { _ in nil }   // new pointer value → status
    var failDelete: (String) -> OSStatus? = { _ in nil }
    var garbleRead: (String) -> Bool = { _ in false }     // account → answer with something that isn't data

    var keychain: ContinuumKeychain {
        ContinuumKeychain(
            copy: { [unowned self] query in
                if query[kSecClass as String] as! CFString == kSecClassCertificate {
                    return (errSecSuccess, self.certificates.map { [kSecAttrLabel as String: $0] } as CFArray)
                }
                if let account = query[kSecAttrAccount as String] as? String {
                    if let status = self.failRead(account) { return (status, nil) }
                    if self.garbleRead(account) { return (errSecSuccess, "not data" as CFString) }
                    guard let data = self.passwords[account] else { return (errSecItemNotFound, nil) }
                    return (errSecSuccess, data as CFData)
                }
                if let status = self.failRead("*") { return (status, nil) }
                return (errSecSuccess, self.passwords.keys.map { [kSecAttrAccount as String: $0] } as CFArray)
            },
            add: { [unowned self] attributes in
                self.writes += 1
                guard let account = attributes[kSecAttrAccount as String] as? String else { return errSecParam }
                guard self.passwords[account] == nil else { return errSecDuplicateItem }
                self.passwords[account] = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { [unowned self] query, changes in
                self.writes += 1
                let account = query[kSecAttrAccount as String] as! String
                let value = changes[kSecValueData as String] as! Data
                if let status = self.failUpdate(value) { return status }
                guard self.passwords[account] != nil else { return errSecItemNotFound }
                self.passwords[account] = value
                return errSecSuccess
            },
            delete: { [unowned self] query in
                self.writes += 1
                let what: String
                if let account = query[kSecAttrAccount as String] as? String { what = account }
                else if let label = query[kSecAttrLabel as String] as? String { what = "certificate " + label }
                else { what = "key " + String(decoding: query[kSecAttrApplicationTag as String] as! Data, as: UTF8.self) }
                if let status = self.failDelete(what) { return status }
                self.deletes.append(what)
                if let account = query[kSecAttrAccount as String] as? String {
                    return self.passwords.removeValue(forKey: account) == nil ? errSecItemNotFound : errSecSuccess
                }
                if let label = query[kSecAttrLabel as String] as? String {
                    return self.certificates.remove(label) == nil ? errSecItemNotFound : errSecSuccess
                }
                return self.keys.remove(query[kSecAttrApplicationTag as String] as! Data) == nil ? errSecItemNotFound : errSecSuccess
            })
    }

    /// A saved setup: its record, and its own device certificate and key unless it reuses another's label.
    @discardableResult
    func save(_ generation: String, identityOf owner: String? = nil, record: Data? = nil) -> ContinuumPrivateServerStore.Setup {
        let label = ContinuumPrivateServerStore.labelPrefix + (owner ?? generation)
        if owner == nil {
            certificates.insert(label)
            keys.insert(Data((ContinuumPrivateServerStore.tagPrefix + generation).utf8))
        }
        passwords["device." + generation] = record ?? (try! JSONSerialization.data(withJSONObject: [
            "schema": 2, "origin": "https://192.168.50.10:8443", "ca": "CA", "ca_sha256": String(repeating: "a", count: 64),
            "identity": label]))
        return ContinuumPrivateServerStore.Setup(generation: generation, origin: URL(string: "https://192.168.50.10:8443")!,
                                                 authoritySHA256: String(repeating: "a", count: 64), identityLabel: label)
    }

    func point(_ generation: String) { passwords["active"] = Data(generation.utf8) }
}

typealias Store = ContinuumPrivateServerStore

@main struct ContinuumPrivateServerStoreTests {
    static let old = "11111111-1111-4111-8111-111111111111"
    static let new = "22222222-2222-4222-8222-222222222222"

    /// A keychain with the working setup `old` in use and `new` staged beside it.
    static func world(reused: Bool = false) -> (FakeKeychain, Store.Setup, Store.Setup) {
        let k = FakeKeychain()
        let working = k.save(old)
        let staged = k.save(new, identityOf: reused ? old : nil)
        k.point(old)
        Store.keychain = k.keychain
        return (k, working, staged)
    }

    static func commitFails(_ k: FakeKeychain, _ staged: Store.Setup) -> String {
        do { try Store.commit(staged); preconditionFailure("the switch should have failed") }
        catch { return error.localizedDescription }
    }

    static func main() {
        // Reads: found, absent only on errSecItemNotFound, anything else unknown.
        var (k, working, staged) = world()
        precondition(Store.active() == .found(working))
        k.failRead = { $0 == "active" ? errSecInteractionNotAllowed : nil }
        precondition(Store.active() == .unknown("status \(errSecInteractionNotAllowed)") && Store.pointer() != .absent)
        k.failRead = { _ in nil }; k.garbleRead = { $0 == "active" }
        precondition(Store.pointer() == .unknown("not data"))
        k.garbleRead = { _ in false }; k.passwords["active"] = Data("../device".utf8)
        precondition(Store.pointer() == .unknown("pointer not readable"))
        k.point(old); k.passwords["device." + old] = Data("{".utf8)
        precondition(Store.active() == .unknown("record not readable"))
        k.passwords.removeValue(forKey: "device." + old)
        precondition(Store.active() == .unknown("record missing"))
        k.passwords.removeValue(forKey: "active")
        precondition(Store.active() == .absent && Store.origin() == nil)

        // Replacement: only the pointer changes. The old record, its certificate and key all stay.
        func kept(_ k: FakeKeychain) -> Bool {
            k.deletes.isEmpty && k.passwords["device." + old] != nil && k.passwords["device." + new] != nil && k.keys.count == k.certificates.count
        }
        (k, working, staged) = world()
        let certificates = k.certificates
        try! Store.commit(staged)
        precondition(Store.active() == .found(staged) && kept(k) && k.certificates == certificates && k.writes == 1)
        // With the working setup's identity reused.
        (k, working, staged) = world(reused: true)
        try! Store.commit(staged)
        precondition(Store.active() == .found(staged) && kept(k) && k.certificates.contains(working.identityLabel))
        // First setup ever: the pointer is added.
        k = FakeKeychain(); staged = k.save(new); Store.keychain = k.keychain
        try! Store.commit(staged)
        precondition(Store.active() == .found(staged) && k.deletes.isEmpty && k.writes == 1)

        // The setup in use doesn't read back whole, or the new one doesn't: nothing is written at all.
        for broken in ["pointer", "garbled", "malformed-pointer", "record", "record-status", "record-missing", "new-record", "new-missing"] {
            (k, working, staged) = world()
            switch broken {
            case "pointer": k.failRead = { $0 == "active" ? errSecInteractionNotAllowed : nil }
            case "garbled": k.garbleRead = { $0 == "active" }
            case "malformed-pointer": k.passwords["active"] = Data("not-a-generation".utf8)
            case "record": k.passwords["device." + old] = Data("{".utf8)
            case "record-status": k.failRead = { $0 == "device." + old ? errSecInteractionNotAllowed : nil }
            case "record-missing": k.passwords.removeValue(forKey: "device." + old)
            case "new-record": k.passwords["device." + new] = Data("{".utf8)
            default: k.passwords.removeValue(forKey: "device." + new)
            }
            let before = k.passwords
            let message = commitFails(k, staged)
            precondition(k.writes == 0 && k.passwords == before && k.deletes.isEmpty, broken)
            precondition(broken.hasPrefix("new") ? message.contains("didn't read back whole")
                         : message.contains("can't tell") && message.contains("Nothing saved was removed"), message)
        }

        // The switch is refused: the pointer reads back as before; nothing removed.
        (k, working, staged) = world()
        k.failUpdate = { _ in errSecInteractionNotAllowed }
        var message = commitFails(k, staged)
        precondition(message.contains("refused") && Store.active() == .found(working) && kept(k))

        // The switch took, but its read-back failed once: put back and read back; nothing removed.
        (k, working, staged) = world()
        var failures = 1
        k.failRead = { account in
            guard account == "active", k.passwords["active"] == Data(new.utf8), failures > 0 else { return nil }
            failures -= 1; return errSecInteractionNotAllowed
        }
        message = commitFails(k, staged)
        precondition(message.contains("previous setup is in use") && Store.active() == .found(working) && kept(k))

        // After the switch the pointer never reads again: the old pointer is written back, but can't be confirmed.
        (k, working, staged) = world()
        var switched = false
        k.failUpdate = { value in if value == Data(new.utf8) { switched = true }; return nil }
        k.failRead = { account in account == "active" && switched ? errSecInteractionNotAllowed : nil }
        message = commitFails(k, staged)
        precondition(message.contains("can't tell") && kept(k))
        // Putting the old pointer back is refused: unknown; nothing removed.
        (k, working, staged) = world()
        k.garbleRead = { account in account == "device." + new && k.passwords["active"] == Data(new.utf8) }
        k.failUpdate = { value in value == Data(old.utf8) ? errSecInteractionNotAllowed : nil }
        message = commitFails(k, staged)
        precondition(message.contains("can't tell") && kept(k) && k.passwords["active"] == Data(new.utf8))

        // First setup ever, the switch doesn't read back: the pointer it wrote is removed, and only that.
        k = FakeKeychain(); staged = k.save(new); Store.keychain = k.keychain
        k.garbleRead = { account in account == "device." + new && k.passwords["active"] != nil }
        message = commitFails(k, staged)
        precondition(message.contains("previous setup is in use") && k.deletes == ["active"] && Store.pointer() == .absent
                     && k.passwords["device." + new] != nil && k.certificates.count == 1)
        // ... but a pointer that can't be read is never removed: unknown.
        k = FakeKeychain(); staged = k.save(new); Store.keychain = k.keychain
        k.failRead = { account in account == "active" && k.passwords["active"] != nil ? errSecInteractionNotAllowed : nil }
        message = commitFails(k, staged)
        precondition(message.contains("can't tell") && k.deletes.isEmpty && k.passwords["active"] != nil)
        // ... and a removal that is refused: unknown.
        k = FakeKeychain(); staged = k.save(new); Store.keychain = k.keychain
        k.garbleRead = { account in account == "device." + new && k.passwords["active"] != nil }
        k.failDelete = { $0 == "active" ? errSecInteractionNotAllowed : nil }
        message = commitFails(k, staged)
        precondition(message.contains("can't tell") && k.deletes.isEmpty && k.passwords["device." + new] != nil)

        print("Private server store passed: nothing saved is removed; nothing is switched unless both setups read back whole; an unconfirmed switch is put back or reported as unknown.")
    }
}
