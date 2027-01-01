// From ChatGPT's mac/Sources/ContinuumMacCore/SigningPolicy.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e, unchanged.

import Foundation

// Conservative property-list equality: dictionaries are order-independent,
// arrays order-sensitive, and boolean true is NOT integer 1. A depth limit
// keeps malformed or unreasonable entitlement trees from recursing forever.
enum EntitlementPlist {
    static func read(_ bytes: Data) -> [String: Any]? {
        guard !bytes.isEmpty, bytes.count <= 1024 * 1024,
              let dictionary = (try? PropertyListSerialization.propertyList(from: bytes, format: nil)) as? [String: Any],
              equal(dictionary, dictionary) else { return nil }
        return dictionary
    }

    static func equal(_ a: Any, _ b: Any, depth: Int = 0) -> Bool {
        guard depth <= 32 else { return false }
        if let lhs = a as? [String: Any], let rhs = b as? [String: Any] {
            guard Set(lhs.keys) == Set(rhs.keys) else { return false }
            return lhs.allSatisfy { key, value in
                guard let other = rhs[key] else { return false }
                return equal(value, other, depth: depth + 1)
            }
        }
        if let lhs = a as? [Any], let rhs = b as? [Any] {
            return lhs.count == rhs.count && zip(lhs, rhs).allSatisfy { equal($0.0, $0.1, depth: depth + 1) }
        }
        if let lhs = a as? NSNumber, let rhs = b as? NSNumber {
            let leftBool = CFGetTypeID(lhs) == CFBooleanGetTypeID()
            let rightBool = CFGetTypeID(rhs) == CFBooleanGetTypeID()
            guard leftBool == rightBool else { return false }
            if leftBool { return lhs.boolValue == rhs.boolValue }
            // Refuse cross-type numeric equality, NaN and infinity.
            return String(cString: lhs.objCType) == String(cString: rhs.objCType) &&
                lhs.doubleValue.isFinite && rhs.doubleValue.isFinite && lhs.isEqual(to: rhs)
        }
        if let lhs = a as? String, let rhs = b as? String { return lhs == rhs }
        if let lhs = a as? Data, let rhs = b as? Data { return lhs == rhs }
        if let lhs = a as? Date, let rhs = b as? Date { return lhs == rhs }
        return false
    }
}
