#if os(macOS)
import CoreFoundation
import CryptoKit
import Darwin
import Foundation
import ContinuumCore

// Host-daemon discovery only. An advertised route is not pairing, an
// authenticated device connection, an installable channel, or a trust verdict.
public struct USBMuxPresence: Equatable, Sendable {
    public let reference: String
    public let usbCount: Int
    public let wirelessCount: Int
}

public enum USBMuxOutcome: Equatable, Sendable {
    case unavailable, timedOut, malformed
    case observed([USBMuxPresence])
}

enum USBMuxProblem: Error, Equatable { case unavailable, timedOut, malformed }

enum USBMuxWire {
    static let maxPacket = 1024 * 1024
    static let headerSize = 16

    // Original minimal read-only implementation of the documented plist USBMux
    // framing. No Connect, Pair, ReadPairRecord, Listen, or service request.
    static func request(tag: UInt32) throws -> Data {
        let payload = try PropertyListSerialization.data(fromPropertyList: [
            "MessageType": "ListDevices", "ClientVersionString": "Continuum-Mac", "ProgName": "ContinuumMac", "kLibUSBMuxVersion": 3
        ], format: .xml, options: 0)
        return frame(payload: payload, tag: tag)
    }

    static func frame(payload: Data, tag: UInt32) -> Data {
        var header = Data()
        for n in [UInt32(payload.count + headerSize), 1, 8, tag] {
            withUnsafeBytes(of: n.littleEndian) { header.append(contentsOf: $0) }
        }
        header.append(payload)
        return header
    }

    private static func readLE32(_ data: Data, _ offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return UInt32(data[i]) | (UInt32(data[i + 1]) << 8) | (UInt32(data[i + 2]) << 16) | (UInt32(data[i + 3]) << 24)
    }

    static func payloadLength(header: Data, tag: UInt32) throws -> Int {
        guard header.count == headerSize, readLE32(header, 4) == 1, readLE32(header, 8) == 8, readLE32(header, 12) == tag,
              readLE32(header, 0) > headerSize, readLE32(header, 0) <= maxPacket else { throw USBMuxProblem.malformed }
        return Int(readLE32(header, 0)) - headerSize
    }

    static func decode(payload: Data, salt: String) throws -> [USBMuxPresence] {
        guard !payload.isEmpty, payload.count <= maxPacket - headerSize,
              let dict = (try? PropertyListSerialization.propertyList(from: payload, format: nil)) as? [String: Any],
              let devices = dict["DeviceList"] as? [[String: Any]], devices.count <= 128 else {
            throw USBMuxProblem.malformed
        }
        var counts: [String: (Int, Int)] = [:]
        var muxHandles: Set<UInt32> = []
        for row in devices {
            guard row["MessageType"] as? String == "Attached",
                  let properties = row["Properties"] as? [String: Any],
                  let serial = properties["SerialNumber"] as? String,
                  let normalized = canonical(serial),
                  let connection = properties["ConnectionType"] as? String, ["USB", "Network"].contains(connection),
                  let handle = number(properties["DeviceID"]), handle > 0,
                  number(row["DeviceID"]) == handle,
                  muxHandles.insert(handle).inserted else { throw USBMuxProblem.malformed }
            // Session-scoped pseudonym; never expose UDID, names, IPs or mux
            // handle values. Correlate only within the same open Mac window.
            let opaque = SHA256.hash(data: Data((salt + ":" + normalized).utf8)).map { String(format: "%02x", $0) }.joined()
            var value = counts[opaque] ?? (0, 0)
            if connection == "USB" { value.0 += 1 } else { value.1 += 1 }
            counts[opaque] = value
        }
        return counts.keys.sorted().compactMap { key in
            counts[key].map { USBMuxPresence(reference: key, usbCount: $0.0, wirelessCount: $0.1) }
        }
    }

    private static func canonical(_ udid: String) -> String? {
        let value = udid.lowercased()
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        let compact: String
        if parts.count == 2, parts[0].count == 8, parts[1].count == 16 { compact = parts.joined() }
        else if parts.count == 1, [24, 40].contains(value.count) { compact = value }
        else { return nil }
        guard compact.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return compact
    }

    private static func number(_ value: Any?) -> UInt32? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue.rounded(.towardZero) == n.doubleValue,
              n.doubleValue >= 0, n.doubleValue <= Double(UInt32.max) else { return nil }
        return n.uint32Value
    }
}

/// A conservative supervised wireless-test gate: no USB attachment may be
/// advertised by the local mux daemon. This does not lock Xcode's transport.
public enum WirelessTrialGate {
    public static func cableFree(_ observation: USBMuxOutcome) -> Bool {
        guard case .observed(let devices) = observation else { return false }
        return devices.allSatisfy { $0.usbCount == 0 }
    }

    public static func requireCableFree() throws {
        guard cableFree(USBMuxProbe().list()) else {
            throw EngineError(.connect, .transport, "Disconnect all iOS USB cables and obtain a fresh USBMux observation before the wireless trial.")
        }
    }
}

public struct USBMuxProbe: Sendable {
    private let salt: String
    public init() { salt = UUID().uuidString + UUID().uuidString }

    // Fixed local system socket, bounded operation, no network address or
    // user-supplied endpoint. Never called automatically by the Mac UI.
    public func list() -> USBMuxOutcome {
        do {
            let tag = UInt32.random(in: 1...UInt32.max)
            let channel = try LocalMuxSocket()
            let request = try USBMuxWire.request(tag: tag)
            try channel.sendAll(request)
            let header = try channel.readExactly(USBMuxWire.headerSize)
            let count = try USBMuxWire.payloadLength(header: header, tag: tag)
            let payload = try channel.readExactly(count)
            return .observed(try USBMuxWire.decode(payload: payload, salt: salt))
        } catch USBMuxProblem.timedOut { return .timedOut }
        catch USBMuxProblem.unavailable { return .unavailable }
        catch { return .malformed }
    }
}

private final class LocalMuxSocket {
    private var fd: Int32
    private let until: UInt64
    init() throws {
        fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        until = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        guard fd >= 0 else { throw USBMuxProblem.unavailable }
        do {
            guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                throw USBMuxProblem.unavailable
            }
            var one: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                throw USBMuxProblem.unavailable
            }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let path = Array("/var/run/usbmuxd".utf8CString)
            guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw USBMuxProblem.unavailable }
            withUnsafeMutableBytes(of: &address.sun_path) { raw in
                for (i, value) in path.enumerated() { raw[i] = UInt8(bitPattern: value) }
            }
            let length = socklen_t(MemoryLayout<sockaddr_un>.size)
            address.sun_len = UInt8(length)
            let code = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
            }
            if code != 0 {
                guard errno == EINPROGRESS || errno == EAGAIN else { throw USBMuxProblem.unavailable }
                try wait(Int16(POLLOUT))
                var result: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &result, &size) == 0, result == 0 else {
                    throw USBMuxProblem.unavailable
                }
            }
        } catch {
            Darwin.close(fd)
            fd = -1
            throw error
        }
    }
    deinit { if fd >= 0 { Darwin.close(fd) } }

    private func wait(_ events: Int16) throws {
        while true {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < until else { throw USBMuxProblem.timedOut }
            let ms = Int32(max(1, (until - now + 999_999) / 1_000_000))
            var p = pollfd(fd: fd, events: events, revents: 0)
            let count = Darwin.poll(&p, 1, ms)
            if count == 0 { throw USBMuxProblem.timedOut }
            if count < 0 {
                if errno == EINTR { continue }
                throw USBMuxProblem.unavailable
            }
            if p.revents & events != 0 { return }
            throw USBMuxProblem.unavailable
        }
    }

    func sendAll(_ bytes: Data) throws {
        var written = 0
        while written < bytes.count {
            try wait(Int16(POLLOUT))
            let n = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.send(fd, base.advanced(by: written), bytes.count - written, 0)
            }
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            guard n > 0 else { throw USBMuxProblem.unavailable }
            written += n
        }
    }

    func readExactly(_ count: Int) throws -> Data {
        guard count > 0, count <= USBMuxWire.maxPacket else { throw USBMuxProblem.malformed }
        var output = Data()
        while output.count < count {
            try wait(Int16(POLLIN))
            var block = Data(count: min(64 * 1024, count - output.count))
            let capacity = block.count
            let n = block.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base, capacity, 0)
            }
            if n < 0, errno == EINTR || errno == EAGAIN { continue }
            guard n > 0, n <= capacity else { throw USBMuxProblem.malformed }
            output.append(block.prefix(n))
        }
        return output
    }
}

#endif
