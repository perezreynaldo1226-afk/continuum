import Foundation
import Security

// Compile alongside the CONTINUUM PRIVATE SERVER STORE section of the patched LiveContainer's
// LiveContainerSwiftUI/Utilities/ContinuumPrivateServerStore.swift and its ACCOUNT RULES (for ContinuumServerFile).
// The store's own switch and clean-up code, run against a keychain in memory where any call can be made to fail:
// nothing is deleted on a read that isn't a confirmed answer, and a setup in use is never removed.

/// Generic passwords by account, device certificates by label, keys by tag. Every call can be failed on purpose.
final class FakeKeychain {
    var passwords: [String: Data] = [:]
    var certificates: Set<String> = []
    var keys: Set<Data> = []
    var deletes: [String] = []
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
                guard let account = attributes[kSecAttrAccount as String] as? String else { return errSecParam }
                guard self.passwords[account] == nil else { return errSecDuplicateItem }
                self.passwords[account] = attributes[kSecValueData as String] as? Data
                return errSecSuccess
            },
            update: { [unowned self] query, changes in
                let account = query[kSecAttrAccount as String] as! String
                let value = changes[kSecValueData as String] as! Data
                if let status = self.failUpdate(value) { return status }
                guard self.passwords[account] != nil else { return errSecItemNotFound }
                self.passwords[account] = value
                return errSecSuccess
            },
            delete: { [unowned self] query in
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

        // A confirmed switch: the old record and its own certificate and key go; the new one is in use.
        (k, working, staged) = world()
        try! Store.commit(staged)
        precondition(Store.active() == .found(staged))
        precondition(Set(k.deletes) == ["device." + old, "certificate " + working.identityLabel, "key " + Store.tagPrefix + old])
        // With the working setup's identity reused: it is kept, only the old record goes.
        (k, working, staged) = world(reused: true)
        try! Store.commit(staged)
        precondition(k.deletes == ["device." + old] && k.certificates.contains(working.identityLabel))
        // First setup ever: the pointer is added.
        k = FakeKeychain(); staged = k.save(new); Store.keychain = k.keychain
        try! Store.commit(staged)
        precondition(Store.active() == .found(staged) && k.deletes.isEmpty)

        // The setup in use can't be read before the switch: nothing is switched or deleted, and it says so.
        for broken in ["pointer", "garbled", "record", "record-status", "malformed-pointer"] {
            (k, working, staged) = world()
            let before = k.passwords
            switch broken {
            case "pointer": k.failRead = { $0 == "active" ? errSecInteractionNotAllowed : nil }
            case "garbled": k.garbleRead = { $0 == "active" }
            case "record": k.passwords["device." + old] = Data("{".utf8)
            case "record-status": k.failRead = { $0 == "device." + old ? errSecInteractionNotAllowed : nil }
            default: k.passwords["active"] = Data("not-a-generation".utf8)
            }
            let changed = k.passwords
            let message = commitFails(k, staged)
            precondition(message.contains("can't tell") && message.contains("Nothing was deleted"), message)
            precondition(k.deletes.isEmpty && k.passwords == changed, broken)
            precondition(broken != "pointer" || k.passwords == before)
        }

        // The switch is refused: the pointer reads back as before, so only the staged setup goes.
        (k, working, staged) = world()
        k.failUpdate = { _ in errSecInteractionNotAllowed }
        _ = commitFails(k, staged)
        precondition(k.passwords["active"] == Data(old.utf8) && k.passwords["device." + old] != nil)
        precondition(Set(k.deletes) == ["device." + new, "certificate " + staged.identityLabel, "key " + Store.tagPrefix + new])
        // Refused, with the working identity reused: that identity is kept.
        (k, working, staged) = world(reused: true)
        k.failUpdate = { _ in errSecInteractionNotAllowed }
        _ = commitFails(k, staged)
        precondition(k.deletes == ["device." + new] && k.certificates.contains(working.identityLabel))

        // The switch took, but its read-back failed once: put back, read back, then only the staged setup goes.
        (k, working, staged) = world()
        var failures = 1
        k.failRead = { account in
            guard account == "active", k.passwords["active"] == Data(new.utf8), failures > 0 else { return nil }
            failures -= 1; return errSecInteractionNotAllowed
        }
        _ = commitFails(k, staged)
        precondition(Store.active() == .found(working))
        precondition(Set(k.deletes) == ["device." + new, "certificate " + staged.identityLabel, "key " + Store.tagPrefix + new])

        // After the switch the pointer never reads again: both kept, nothing deleted, reported as unknown.
        (k, working, staged) = world()
        var switched = false
        k.failUpdate = { value in if value == Data(new.utf8) { switched = true }; return nil }
        k.failRead = { account in account == "active" && switched ? errSecInteractionNotAllowed : nil }
        var message = commitFails(k, staged)
        precondition(message.contains("can't tell") && k.deletes.isEmpty && k.passwords["device." + old] != nil
                     && k.passwords["device." + new] != nil && k.certificates.count == 2)
        // The switch took but its record read back wrong, and putting the old pointer back is refused: both kept.
        (k, working, staged) = world()
        k.passwords["device." + new] = Data("{".utf8)
        k.failUpdate = { value in value == Data(old.utf8) ? errSecInteractionNotAllowed : nil }
        message = commitFails(k, staged)
        precondition(message.contains("can't tell") && k.deletes.isEmpty && k.certificates.count == 2)
        // The switch's record reads back wrong, and the pointer put back doesn't read back: both kept.
        (k, working, staged) = world()
        k.passwords["device." + new] = Data("{".utf8)
        switched = false
        k.failUpdate = { value in if value == Data(new.utf8) { switched = true }; return nil }
        k.garbleRead = { account in account == "active" && switched && k.passwords["active"] == Data(old.utf8) }
        message = commitFails(k, staged)
        precondition(message.contains("can't tell") && k.deletes.isEmpty && k.certificates.count == 2)
        // First setup ever, the switch doesn't read back and removing the new pointer is refused: kept, unknown.
        k = FakeKeychain(); staged = k.save(new); Store.keychain = k.keychain
        k.failRead = { account in account == "device." + new && k.passwords["active"] != nil ? errSecInteractionNotAllowed : nil }
        k.failDelete = { $0 == "active" ? errSecInteractionNotAllowed : nil }
        message = commitFails(k, staged)
        precondition(message.contains("can't tell") && k.deletes.isEmpty && k.passwords["device." + new] != nil)

        // Discard: only on a fresh read showing the setup isn't in use.
        (k, working, staged) = world()
        k.failRead = { $0 == "active" ? errSecInteractionNotAllowed : nil }
        Store.discard(staged)
        precondition(k.deletes.isEmpty)
        k.failRead = { _ in nil }; k.garbleRead = { $0 == "active" }
        Store.discard(working)
        precondition(k.deletes.isEmpty)
        k.garbleRead = { _ in false }
        Store.discard(working)  // in use
        precondition(k.deletes.isEmpty && Store.active() == .found(working))
        (k, working, staged) = world(reused: true)
        Store.discard(staged)  // not in use, but its identity is the working setup's
        precondition(k.deletes == ["device." + new] && k.certificates.contains(working.identityLabel) && Store.active() == .found(working))

        print("Private server store passed: nothing is deleted on a read that isn't a confirmed answer; a setup in use is never removed; an unconfirmed switch is put back or reported as unknown.")
    }
}
