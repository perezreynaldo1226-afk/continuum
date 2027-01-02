// A small unsigned big integer: just what SRP-6a needs (bytes in and out, +, −, ×, mod, modular power).
// 32-bit limbs, least significant first, no leading zero limbs. Not constant time: Apple's sign-in already
// exposes these numbers' sizes, and the secret exponent is used once per sign-in.

struct BigUInt: Equatable, Comparable, CustomStringConvertible {
    private(set) var limbs: [UInt32]

    init() { limbs = [] }
    init(_ value: UInt64) {
        limbs = [UInt32(truncatingIfNeeded: value), UInt32(truncatingIfNeeded: value >> 32)]
        normalize()
    }
    private init(limbs: [UInt32]) { self.limbs = limbs; normalize() }

    /// Big-endian bytes, any leading zeros.
    init<C: Collection>(bigEndian bytes: C) where C.Element == UInt8 {
        var out = [UInt32](); out.reserveCapacity(bytes.count / 4 + 1)
        var limb: UInt32 = 0, shift: UInt32 = 0
        for byte in bytes.reversed() {
            limb |= UInt32(byte) << shift
            shift += 8
            if shift == 32 { out.append(limb); limb = 0; shift = 0 }
        }
        if shift > 0 { out.append(limb) }
        self.init(limbs: out)
    }

    /// Hexadecimal digits (no prefix).
    init?(hex: String) {
        var bytes = [UInt8]()
        var digits = Array(hex.utf8)
        if digits.count % 2 == 1 { digits.insert(UInt8(ascii: "0"), at: 0) }
        var i = 0
        while i < digits.count {
            guard let hi = Self.nibble(digits[i]), let lo = Self.nibble(digits[i + 1]) else { return nil }
            bytes.append(hi << 4 | lo); i += 2
        }
        self.init(bigEndian: bytes)
    }
    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 55
        case 97...102: return c - 87
        default: return nil
        }
    }

    var isZero: Bool { limbs.isEmpty }
    var bitWidth: Int { limbs.last.map { (limbs.count - 1) * 32 + (32 - $0.leadingZeroBitCount) } ?? 0 }

    /// Minimal big-endian bytes (one zero byte for zero), as Python's `to_bytes(max(1, …))`.
    var minimalBytes: [UInt8] {
        let count = max(1, (bitWidth + 7) / 8)
        return bytes(count: count)!
    }

    /// Big-endian bytes padded to `count`, or nil if it doesn't fit.
    func bytes(count: Int) -> [UInt8]? {
        guard (bitWidth + 7) / 8 <= count else { return nil }
        var out = [UInt8](repeating: 0, count: count)
        for (i, limb) in limbs.enumerated() {
            for j in 0..<4 {
                let index = count - 1 - (i * 4 + j)
                if index >= 0 { out[index] = UInt8(truncatingIfNeeded: limb >> (8 * UInt32(j))) }
            }
        }
        return out
    }

    var description: String { minimalBytes.map { String(format: "%02x", $0) }.joined() }

    private mutating func normalize() { while limbs.last == 0 { limbs.removeLast() } }

    static func < (a: BigUInt, b: BigUInt) -> Bool {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) where a.limbs[i] != b.limbs[i] {
            return a.limbs[i] < b.limbs[i]
        }
        return false
    }

    static func + (a: BigUInt, b: BigUInt) -> BigUInt {
        var out = [UInt32](repeating: 0, count: max(a.limbs.count, b.limbs.count) + 1)
        var carry: UInt64 = 0
        for i in 0..<out.count - 1 {
            let sum = UInt64(i < a.limbs.count ? a.limbs[i] : 0) + UInt64(i < b.limbs.count ? b.limbs[i] : 0) + carry
            out[i] = UInt32(truncatingIfNeeded: sum); carry = sum >> 32
        }
        out[out.count - 1] = UInt32(carry)
        return BigUInt(limbs: out)
    }

    /// a − b; requires a ≥ b.
    static func - (a: BigUInt, b: BigUInt) -> BigUInt {
        precondition(!(a < b), "BigUInt subtraction below zero")
        var out = a.limbs
        var borrow: Int64 = 0
        for i in 0..<out.count {
            var d = Int64(out[i]) - Int64(i < b.limbs.count ? b.limbs[i] : 0) - borrow
            if d < 0 { d += 1 << 32; borrow = 1 } else { borrow = 0 }
            out[i] = UInt32(d)
        }
        return BigUInt(limbs: out)
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return BigUInt() }
        var out = [UInt32](repeating: 0, count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let t = ai * UInt64(b.limbs[j]) + UInt64(out[i + j]) + carry
                out[i + j] = UInt32(truncatingIfNeeded: t); carry = t >> 32
            }
            var k = i + b.limbs.count
            while carry > 0 {
                let t = UInt64(out[k]) + carry
                out[k] = UInt32(truncatingIfNeeded: t); carry = t >> 32; k += 1
            }
        }
        return BigUInt(limbs: out)
    }

    /// a mod m (Knuth, The Art of Computer Programming vol. 2, 4.3.1, algorithm D; remainder only).
    static func % (a: BigUInt, m: BigUInt) -> BigUInt {
        precondition(!m.isZero, "BigUInt division by zero")
        if a < m { return a }
        if m.limbs.count == 1 {
            let d = UInt64(m.limbs[0]); var r: UInt64 = 0
            for limb in a.limbs.reversed() { r = ((r << 32) | UInt64(limb)) % d }
            return BigUInt(r)
        }
        let s = UInt32(m.limbs.last!.leadingZeroBitCount)
        let v = shiftLeft(m.limbs, s)
        var u = shiftLeft(a.limbs, s)
        if u.count == a.limbs.count { u.append(0) }
        if u.count < a.limbs.count + 1 { u.append(0) }
        let n = v.count, mCount = u.count - n - 1
        let base: UInt64 = 1 << 32
        let vTop = UInt64(v[n - 1]), vNext = UInt64(v[n - 2])
        for j in stride(from: mCount, through: 0, by: -1) {
            let top = (UInt64(u[j + n]) << 32) | UInt64(u[j + n - 1])
            var qhat = top / vTop
            var rhat = top % vTop
            while qhat >= base || qhat * vNext > ((rhat << 32) | UInt64(u[j + n - 2])) {
                qhat -= 1; rhat += vTop
                if rhat >= base { break }
            }
            // u[j...j+n] −= qhat × v
            var borrow: Int64 = 0, carry: UInt64 = 0
            for i in 0..<n {
                let p = qhat * UInt64(v[i]) + carry
                carry = p >> 32
                let t = Int64(u[i + j]) - borrow - Int64(p & 0xFFFF_FFFF)
                u[i + j] = UInt32(truncatingIfNeeded: t)
                borrow = t < 0 ? 1 : 0
            }
            let t = Int64(u[j + n]) - borrow - Int64(carry)
            u[j + n] = UInt32(truncatingIfNeeded: t)
            if t < 0 {
                // qhat was one too large: add v back.
                var c: UInt64 = 0
                for i in 0..<n {
                    let sum = UInt64(u[i + j]) + UInt64(v[i]) + c
                    u[i + j] = UInt32(truncatingIfNeeded: sum); c = sum >> 32
                }
                u[j + n] = UInt32(truncatingIfNeeded: UInt64(u[j + n]) + c)
            }
        }
        return BigUInt(limbs: shiftRight(Array(u[0..<n]), s))
    }

    private static func shiftLeft(_ x: [UInt32], _ s: UInt32) -> [UInt32] {
        if s == 0 { return x }
        var out = [UInt32](repeating: 0, count: x.count + 1)
        for i in 0..<x.count {
            out[i] |= x[i] << s
            out[i + 1] = x[i] >> (32 - s)
        }
        if out.last == 0 { out.removeLast() }
        return out
    }

    private static func shiftRight(_ x: [UInt32], _ s: UInt32) -> [UInt32] {
        if s == 0 { return x }
        var out = [UInt32](repeating: 0, count: x.count)
        for i in 0..<x.count {
            out[i] = x[i] >> s
            if i + 1 < x.count { out[i] |= x[i + 1] << (32 - s) }
        }
        return out
    }

    func bit(_ i: Int) -> Bool {
        let limb = i / 32
        return limb < limbs.count && (limbs[limb] >> UInt32(i % 32)) & 1 == 1
    }

    /// self^exponent mod m (left-to-right square and multiply).
    func power(_ exponent: BigUInt, modulo m: BigUInt) -> BigUInt {
        precondition(!m.isZero)
        var result = BigUInt(1) % m
        let base = self % m
        for i in stride(from: exponent.bitWidth - 1, through: 0, by: -1) {
            result = (result * result) % m
            if exponent.bit(i) { result = (result * base) % m }
        }
        return result
    }
}
