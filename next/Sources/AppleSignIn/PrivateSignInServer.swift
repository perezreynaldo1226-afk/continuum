// Continuum's client for the owner's private sign-in server (anisette-server-rs, macOS backend, v3 protocol).
//
// The server keeps nothing. Continuum owns a machine identity: 16 random bytes, and after a one-time provisioning
// with Apple, the server's "adi_pb" blob. Provisioning runs over the server's websocket; Continuum relays two
// messages between the server and Apple's provisioning addresses. After that, each request for headers sends
// the identity and gets fresh one-time codes back. The identity is stored through `MachineIdentityStorage`
// (the keychain in the apps), and nothing else about the account is sent to the server.

import AccountEngine
import CryptoKit
import Foundation

public struct MachineIdentityRecord: Codable, Equatable, Sendable {
    public let identifier: Data       // 16 random bytes
    public var adiPB: Data?

    public static func new() -> MachineIdentityRecord {
        var bytes = [UInt8](repeating: 0, count: 16)
        precondition(SecRandomCopyBytes(kSecRandomDefault, 16, &bytes) == errSecSuccess)
        return MachineIdentityRecord(identifier: Data(bytes), adiPB: nil)
    }

    /// The device ID Apple sees: the identifier read as a UUID.
    public var deviceID: String {
        let b = [UInt8](identifier)
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15])).uuidString
    }

    /// The local-user value sent while provisioning: SHA-256 of the identifier, in hex.
    public var localUser: String { SHA256.hash(data: identifier).map { String(format: "%02X", $0) }.joined() }
}

public protocol MachineIdentityStorage: Sendable {
    func load() async -> MachineIdentityRecord?
    func save(_ record: MachineIdentityRecord?) async throws
}

/// One provisioning conversation with the server: text messages each way.
public protocol ProvisioningChannel: Sendable {
    func receive() async throws -> String
    func send(_ text: String) async throws
    func close() async
}

public enum PrivateServerProblem: Error, Equatable, Sendable {
    case unreachable
    case notMacBackend
    case provisioningFailed(String)
    case refused(String)

    public var words: String {
        switch self {
        case .unreachable: return "The private sign-in server isn't answering. Check that it's running."
        case .notMacBackend: return "The private sign-in server isn't using Apple's macOS library, which Apple requires."
        case .provisioningFailed(let what): return "Setting up with Apple through the private server failed (\(what))."
        case .refused(let what): return "The private sign-in server refused (\(what))."
        }
    }
}

public actor PrivateSignInServer: AnisetteHeaderProvider {
    private let origin: URL
    private let transport: any PortalHTTPTransport      // to the server and to Apple
    private let storage: any MachineIdentityStorage
    private let openChannel: @Sendable (URL) async throws -> any ProvisioningChannel
    private var clientInfo: String?
    private var record: MachineIdentityRecord?

    /// `origin`: the server, for example http://127.0.0.1:6971 on the Mac itself.
    public init(origin: URL, transport: any PortalHTTPTransport, storage: any MachineIdentityStorage,
                openChannel: @escaping @Sendable (URL) async throws -> any ProvisioningChannel = WebSocketChannel.open) {
        self.origin = origin; self.transport = transport; self.storage = storage; self.openChannel = openChannel
    }

    private func json(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> [String: Any] {
        var request = URLRequest(url: origin.appendingPathComponent(path), timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await transport.send(request) } catch { throw PrivateServerProblem.unreachable }
        guard (200..<300).contains(response.statusCode), let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw PrivateServerProblem.refused("HTTP \(response.statusCode)")
        }
        return reply
    }

    private func info() async throws -> String {
        if let clientInfo { return clientInfo }
        let reply = try await json("GET", "v3/client_info")
        guard let info = reply["client_info"] as? String, !info.isEmpty else { throw PrivateServerProblem.refused("no client info") }
        // Apple refuses the other libraries' identities (the old Setup saw -80046 with the Windows one).
        guard info.contains("Mac OS X") || info.contains("macOS") else { throw PrivateServerProblem.notMacBackend }
        clientInfo = info
        return info
    }

    public func headers(at now: Date) async throws -> [String: String] {
        let info = try await info()
        var record = await currentRecord()
        for attempt in 0..<2 {
            if record.adiPB == nil { record = try await provision(record, clientInfo: info) }
            let reply = try await json("POST", "v3/get_headers", ["identifier": record.identifier.base64EncodedString(),
                                                                  "adi_pb": record.adiPB!.base64EncodedString()])
            if reply["result"] as? String == "Headers", let md = reply["X-Apple-I-MD"] as? String, !md.isEmpty,
               let machine = reply["X-Apple-I-MD-M"] as? String, !machine.isEmpty {
                return ["X-Apple-I-MD": md, "X-Apple-I-MD-M": machine, "X-Apple-I-MD-RINFO": reply["X-Apple-I-MD-RINFO"] as? String ?? "17106176",
                        "X-Mme-Device-Id": record.deviceID, "X-MMe-Client-Info": info,
                        "X-Apple-I-Client-Time": ISO8601DateFormatter().string(from: now)]
            }
            let message = reply["message"] as? String ?? "no headers"
            // -45061: Apple no longer knows this identity; a new one is made once.
            guard attempt == 0, message.contains("-45061") else { throw PrivateServerProblem.refused(message) }
            record = MachineIdentityRecord.new()
            try await storage.save(nil)
        }
        throw PrivateServerProblem.refused("no headers")
    }

    private func currentRecord() async -> MachineIdentityRecord {
        if let record { return record }
        let loaded = await storage.load() ?? MachineIdentityRecord.new()
        record = loaded
        return loaded
    }

    /// The one-time setup with Apple, relayed between the server's websocket and Apple's provisioning addresses.
    private func provision(_ start: MachineIdentityRecord, clientInfo: String) async throws -> MachineIdentityRecord {
        let urls = try await provisioningURLs(clientInfo: clientInfo)
        var socket = URLComponents(url: origin.appendingPathComponent("v3/provisioning_session"), resolvingAgainstBaseURL: false)!
        socket.scheme = origin.scheme == "https" ? "wss" : "ws"
        let channel: any ProvisioningChannel
        do { channel = try await openChannel(socket.url!) } catch { throw PrivateServerProblem.unreachable }
        let appleHeaders = ["X-Apple-I-MD-LU": start.localUser, "X-Mme-Device-Id": start.deviceID]
        defer { Task { await channel.close() } }
        for _ in 0..<8 {
            let text: String
            do { text = try await channel.receive() } catch { throw PrivateServerProblem.provisioningFailed("the server closed the session") }
            guard let message = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                throw PrivateServerProblem.provisioningFailed("an unreadable message")
            }
            let reply: [String: Any]
            switch message["result"] as? String {
            case "GiveIdentifier":
                reply = ["identifier": start.identifier.base64EncodedString()]
            case "GiveStartProvisioningData":
                let answer = try await askApple(urls.start, [:], clientInfo: clientInfo, extra: appleHeaders)
                reply = ["spim": answer["spim"] as? String ?? ""]
            case "GiveEndProvisioningData":
                let answer = try await askApple(urls.finish, ["cpim": message["cpim"] as? String ?? ""], clientInfo: clientInfo, extra: appleHeaders)
                reply = ["ptm": answer["ptm"] as? String ?? "", "tk": answer["tk"] as? String ?? ""]
            case "ProvisioningSuccess":
                guard let text = message["adi_pb"] as? String, let blob = Data(base64Encoded: text), !blob.isEmpty else {
                    throw PrivateServerProblem.provisioningFailed("no identity from the server")
                }
                var done = start
                done.adiPB = blob
                try await storage.save(done)
                record = done
                return done
            default:
                throw PrivateServerProblem.provisioningFailed(message["message"] as? String ?? (message["result"] as? String ?? "unknown"))
            }
            do { try await channel.send(String(decoding: try JSONSerialization.data(withJSONObject: reply), as: UTF8.self)) }
            catch { throw PrivateServerProblem.provisioningFailed("the server closed the session") }
        }
        throw PrivateServerProblem.provisioningFailed("too many steps")
    }

    private func provisioningURLs(clientInfo: String) async throws -> (start: URL, finish: URL) {
        var request = URLRequest(url: URL(string: "https://gsa.apple.com/grandslam/GsService2/lookup")!, timeoutInterval: 30)
        request.setValue(clientInfo, forHTTPHeaderField: "X-Mme-Client-Info")
        request.setValue("text/x-xml-plist", forHTTPHeaderField: "Accept")
        request.setValue(SignInIdentity().userAgent, forHTTPHeaderField: "User-Agent")
        let (data, _): (Data, HTTPURLResponse)
        do { (data, _) = try await transport.send(request) } catch { throw SignInProblem.appleUnavailable }
        guard let urls = AppleWire.dictionary(data)?["urls"] as? [String: Any],
              let start = (urls["midStartProvisioning"] as? String).flatMap(URL.init(string:)),
              let finish = (urls["midFinishProvisioning"] as? String).flatMap(URL.init(string:)),
              AppleAccountSignIn.isApple(start), AppleAccountSignIn.isApple(finish) else {
            throw SignInProblem.appleChanged("no provisioning addresses")
        }
        return (start, finish)
    }

    private func askApple(_ url: URL, _ request: [String: Any], clientInfo: String, extra: [String: String]) async throws -> [String: Any] {
        var r = URLRequest(url: url, timeoutInterval: 30)
        r.httpMethod = "POST"
        r.httpBody = try PropertyListSerialization.data(fromPropertyList: ["Header": [String: Any](), "Request": request], format: .xml, options: 0)
        let headers = ["Content-Type": "text/x-xml-plist", "Accept": "text/x-xml-plist", "X-Mme-Client-Info": clientInfo,
                       "User-Agent": SignInIdentity().userAgent, "X-Xcode-Version": "14.2 (14C18)", "X-Apple-App-Info": "com.apple.gs.xcode.auth"]
        headers.merging(extra) { $1 }.forEach { r.setValue($0.value, forHTTPHeaderField: $0.key) }
        let (data, response): (Data, HTTPURLResponse)
        do { (data, response) = try await transport.send(r) } catch { throw SignInProblem.appleUnavailable }
        guard (200..<300).contains(response.statusCode), let answer = AppleWire.answer(data) else {
            throw PrivateServerProblem.provisioningFailed("Apple answered HTTP \(response.statusCode)")
        }
        if let problem = AppleWire.problem(answer) { throw problem }
        return answer
    }
}

/// The real channel: URLSession's websocket.
public final class WebSocketChannel: ProvisioningChannel, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    public init(_ task: URLSessionWebSocketTask) { self.task = task; task.resume() }

    public static func open(_ url: URL) async throws -> any ProvisioningChannel {
        WebSocketChannel(URLSession(configuration: .ephemeral).webSocketTask(with: url))
    }

    public func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: throw PrivateServerProblem.provisioningFailed("an unknown message")
        }
    }

    public func send(_ text: String) async throws { try await task.send(.string(text)) }
    public func close() async { task.cancel(with: .normalClosure, reason: nil) }
}
