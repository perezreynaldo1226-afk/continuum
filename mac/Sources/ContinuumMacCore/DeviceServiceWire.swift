import Foundation

// Low-level protocol candidate layered over an already authenticated, bounded
// session. This file never opens a socket, pairs, selects a device or accesses
// credentials. No production session-provider implementation is registered.
protocol DeviceServiceStream: AnyObject {
    func send(_ bytes: Data, until: Date) throws
    func receive(exactly length: Int, until: Date) throws -> Data
    func close()
}

enum MobileWireProblem: Error, Equatable {
    case invalidPath, malformed, refused, tooLarge, sessionChanged
}

private extension Data {
    mutating func wireLE64(_ value: UInt64) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
    func wireReadLE64(_ offset: Int) -> UInt64 {
        UInt64(u32(offset)) | UInt64(u32(offset + 4)) << 32
    }
    mutating func wireBE32(_ value: UInt32) {
        Swift.withUnsafeBytes(of: value.bigEndian) { append(contentsOf: $0) }
    }
    func wireReadBE32() -> UInt32 {
        guard count == 4 else { return 0 }
        return reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
    }
}

// Opaque only; callers cannot supply arbitrary filesystem paths or traverse
// out of the narrowly scoped staging namespace.
enum DeviceStagePath {
    static let directory = "/PublicStaging"
    static func name(_ receipt: StageReceipt) throws -> String {
        let token = receipt.token
        guard token.utf8.count == 32, token.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw MobileWireProblem.invalidPath
        }
        return "continuum-trial-" + token + ".ipa"
    }
    static func path(_ receipt: StageReceipt) throws -> String { directory + "/" + (try name(receipt)) }
}

// Minimal AFC framing based on BariStore's pinned device/services.py and the
// AFC protocol. Only the operations necessary for the disposable stage/read
// rehearsal are present. No delete, rename, arbitrary file access or profile
// install. A malformed status/packet cannot count as a successful transfer.
final class AFCStageWire {
    static let magic = Data("CFA6LPAA".utf8)
    static let maxPacket = 1_048_576 + 128
    private let stream: any DeviceServiceStream
    private var packet: UInt64 = 0
    private let until: Date

    init(stream: any DeviceServiceStream, until: Date) {
        self.stream = stream
        self.until = until
    }
    deinit { stream.close() }

    private func request(_ opcode: UInt64, args: Data, data: Data = Data(),
                         expecting: UInt64, maximum: Int) throws -> Data {
        guard packet < UInt64.max, maximum >= 0, maximum <= Self.maxPacket - 40,
              args.count + data.count <= Self.maxPacket - 40 else { throw MobileWireProblem.tooLarge }
        let sequence = packet
        packet += 1
        var frame = Self.magic
        let header = 40 + args.count
        frame.wireLE64(UInt64(header + data.count)); frame.wireLE64(UInt64(header))
        frame.wireLE64(sequence); frame.wireLE64(opcode)
        frame.append(args); frame.append(data)
        try stream.send(frame, until: until)
        let response = Data(try stream.receive(exactly: 40, until: until))
        guard response.count == 40, response.prefix(8) == Self.magic,
              response.wireReadLE64(24) == sequence,
              let total = Int(exactly: response.wireReadLE64(8)),
              let head = Int(exactly: response.wireReadLE64(16)),
              total >= 40, total <= Self.maxPacket, head >= 40, head <= total
        else { throw MobileWireProblem.malformed }
        let type = response.wireReadLE64(32)
        // Bounds before allocation/read. A status word is eight bytes.
        guard total - 40 <= (type == 1 ? 8 : maximum) else { throw MobileWireProblem.tooLarge }
        let body = total == 40 ? Data() : Data(try stream.receive(exactly: total - 40, until: until))
        guard body.count == total - 40 else { throw MobileWireProblem.malformed }
        if type == 1 {
            guard body.count == 8 else { throw MobileWireProblem.malformed }
            guard body.wireReadLE64(0) == 0 else { throw MobileWireProblem.refused }
            // Some AFC implementations signal EOF for a read with success status.
            guard expecting == 1 || (opcode == 0x0F && expecting == 2) else { throw MobileWireProblem.malformed }
            return Data()
        }
        guard type == expecting else { throw MobileWireProblem.malformed }
        return body
    }

    private func address(_ path: String) -> Data { Data(path.utf8) + Data([0]) }

    func names() throws -> Set<String> {
        let body = try request(3, args: address(DeviceStagePath.directory), expecting: 2, maximum: 256 * 1024)
        guard body.isEmpty || body.last == 0, let list = String(data: body, encoding: .utf8) else {
            throw MobileWireProblem.malformed
        }
        let names = list.split(separator: "\0").map(String.init)
        guard names.count <= 4096, Set(names).count == names.count else { throw MobileWireProblem.malformed }
        return Set(names)
    }

    private func open(_ receipt: StageReceipt, mode: UInt64) throws -> UInt64 {
        var args = Data()
        args.wireLE64(mode)
        args.append(address(try DeviceStagePath.path(receipt)))
        let answer = try request(0x0D, args: args, expecting: 0x0E, maximum: 8)
        guard answer.count == 8 else { throw MobileWireProblem.malformed }
        return answer.wireReadLE64(0)
    }

    private func close(_ handle: UInt64) throws {
        var args = Data(); args.wireLE64(handle)
        _ = try request(0x14, args: args, expecting: 1, maximum: 0)
    }

    // Provider must already exclusively reserve the stage receipt. AFC mode 3
    // truncates existing files; the directory check alone is not atomic.
    func upload(_ bytes: Data, receipt: StageReceipt) throws {
        guard !bytes.isEmpty, bytes.count <= SigningRehearsal.largest else { throw MobileWireProblem.tooLarge }
        let existing = try names()
        let name = try DeviceStagePath.name(receipt)
        guard !existing.contains(name) else { throw MobileWireProblem.refused }
        let handle = try open(receipt, mode: 3)
        var offset = 0
        do {
            while offset < bytes.count {
                let end = min(bytes.count, offset + 1024 * 1024)
                var args = Data(); args.wireLE64(handle)
                _ = try request(0x10, args: args, data: bytes.subdata(in: offset..<end), expecting: 1, maximum: 0)
                offset = end
            }
            try close(handle)
        } catch {
            // Never resume or repeat a failed write. Closing the connection
            // disposes its handle; leave staged bytes for reviewed cleanup.
            throw error
        }
    }

    func readBack(_ receipt: StageReceipt, maximum: Int) throws -> Data {
        guard maximum >= 0, maximum <= SigningRehearsal.largest else { throw MobileWireProblem.tooLarge }
        let handle = try open(receipt, mode: 1)
        var bytes = Data()
        while bytes.count <= maximum {
            let wanted = min(256 * 1024, maximum + 1 - bytes.count)
            var args = Data(); args.wireLE64(handle); args.wireLE64(UInt64(wanted))
            let next = try request(0x0F, args: args, expecting: 2, maximum: wanted)
            if next.isEmpty { break }
            bytes.append(next)
        }
        guard bytes.count <= maximum else { throw MobileWireProblem.tooLarge }
        try close(handle)
        return bytes
    }
}

enum InstallProxyWire {
    static let maxMessage = 1024 * 1024

    static func frame(_ dictionary: [String: Any]) throws -> Data {
        let payload = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .xml, options: 0)
        guard !payload.isEmpty, payload.count <= maxMessage else { throw MobileWireProblem.tooLarge }
        var bytes = Data(); bytes.wireBE32(UInt32(payload.count)); bytes.append(payload)
        return bytes
    }

    // Called only under the fixture provider's atomic dispatch permit AFTER
    // the durable journal record. Any error after a write is attempted is
    // uncertain, even if the device sent an error instead of Complete.
    static func submit(_ receipt: StageReceipt, stream: any DeviceServiceStream, until: Date) -> SubmitResult {
        defer { stream.close() }
        let request: Data
        do { request = try frame(["Command": "Install", "ClientOptions": ["PackageType": "Developer"],
                                  "PackagePath": DeviceStagePath.path(receipt)]) }
        catch { return .refused("invalid staging receipt; nothing sent") }
        do {
            try stream.send(request, until: until)
            for _ in 0..<256 {
                let header = Data(try stream.receive(exactly: 4, until: until))
                let length = Int(header.wireReadBE32())
                guard header.count == 4, length > 0, length <= maxMessage else { return .unknown("malformed reply") }
                let body = try stream.receive(exactly: length, until: until)
                guard body.count == length,
                      let reply = (try? PropertyListSerialization.propertyList(from: body, format: nil)) as? [String: Any]
                else { return .unknown("malformed reply") }
                if reply["Error"] != nil { return .unknown("device reported an error after request") }
                if reply["Status"] as? String == "Complete" { return .accepted }
            }
            return .unknown("reply limit reached")
        } catch { return .unknown("request outcome uncertain") }
    }
}

// Requires an already qualified session and a real exclusive/atomic dispatch
// primitive; the fixture implementation provides these only in memory. AFC
// and installation_proxy on their own do NOT satisfy the latter requirement.
// The app does not instantiate this type with a live provider.
protocol DeviceWireSessionProvider: RouteObservationProviding {
    func reserve(_ receipt: StageReceipt) throws
    func openAFC(on binding: TransportBinding) throws -> any DeviceServiceStream
    // nil previousFingerprint requires verified absence, never a blind overwrite.
    // Ordinary updates without a reviewed previous fingerprint cannot use
    // this path to replace an installed app.
    func withDispatchPermit(_ receipt: StageReceipt, expectedSHA256: String, previousFingerprint: String?,
                            _ send: (any DeviceServiceStream) -> SubmitResult) -> SubmitResult
    func readInstalled(appIdentifier: String, on binding: TransportBinding) -> InstalledCodeEvidence?
}

final class WireBoundChannel: BoundDeviceChannel, Sendable {
    private let provider: any DeviceWireSessionProvider
    init(provider: any DeviceWireSessionProvider) { self.provider = provider }
    func observeRoute(for plan: InstallPlan) -> RouteObservation? { provider.observeRoute(for: plan) }

    func upload(_ bytes: Data, on binding: TransportBinding) throws -> StageReceipt {
        let receipt = StageReceipt(binding: binding, token: UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())
        try provider.reserve(receipt)
        let afc = AFCStageWire(stream: try provider.openAFC(on: binding), until: Date().addingTimeInterval(120))
        try afc.upload(bytes, receipt: receipt)
        return receipt
    }
    func readBack(_ receipt: StageReceipt, on binding: TransportBinding, maximum: Int) throws -> Data {
        guard receipt.binding == binding else { throw MobileWireProblem.sessionChanged }
        let afc = AFCStageWire(stream: try provider.openAFC(on: binding), until: Date().addingTimeInterval(120))
        return try afc.readBack(receipt, maximum: maximum)
    }
    func dispatch(_ receipt: StageReceipt, on binding: TransportBinding, expectedSHA256: String,
                  expectedPreviousFingerprint: String?) -> SubmitResult {
        guard receipt.binding == binding else { return .refused("wrong session; nothing sent") }
        return provider.withDispatchPermit(receipt, expectedSHA256: expectedSHA256, previousFingerprint: expectedPreviousFingerprint) {
            InstallProxyWire.submit(receipt, stream: $0, until: Date().addingTimeInterval(300))
        }
    }
    func installed(appIdentifier: String, on binding: TransportBinding) -> InstalledCodeEvidence? {
        provider.readInstalled(appIdentifier: appIdentifier, on: binding)
    }
}
