#if os(macOS)
import AccountEngine
import AppleSignIn
import Foundation

/// Deliberately restricted trial transport: only the local v3 server and Apple's
/// exact HTTPS hosts; no redirects, cookies, credentials, caches or remote fallback.
public final class MacAccountTransport: NSObject, PortalHTTPTransport, URLSessionTaskDelegate, @unchecked Sendable {
    public let origin: URL
    private let session: URLSession

    public init(port: Int) throws {
        guard (1...65535).contains(port), let url = URL(string: "http://127.0.0.1:\(port)") else {
            throw AccountError.portalUnusable
        }
        origin = url
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        config.connectionProxyDictionary = [:]
        session = URLSession(configuration: config)
        super.init()
    }

    deinit { session.invalidateAndCancel() }

    public func allows(_ url: URL, channel: Bool = false) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              c.user == nil, c.password == nil, c.fragment == nil else { return false }
        if c.host == "127.0.0.1", c.port == origin.port, c.query == nil {
            return channel ? c.scheme == "ws" && c.percentEncodedPath == "/v3/provisioning_session" :
                c.scheme == "http" && ["/v3/client_info", "/v3/get_headers"].contains(c.percentEncodedPath)
        }
        return !channel && c.scheme == "https" && c.port == nil &&
            ["gsa.apple.com", "developerservices2.apple.com"].contains(c.host?.lowercased() ?? "")
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, allows(url) else { throw AccountError.portalUnusable }
        let (stream, response) = try await session.bytes(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse, http.url == url,
              !(300..<400).contains(http.statusCode) else { throw AccountError.portalUnusable }
        var data = Data()
        for try await byte in stream {
            guard data.count < 8 * 1024 * 1024 else { throw AccountError.tooLarge }
            data.append(byte)
        }
        return (data, http)
    }

    public func channel(_ url: URL) async throws -> any ProvisioningChannel {
        guard allows(url, channel: true) else { throw AccountError.portalUnusable }
        // WebSocket tasks have no per-task delegate at construction. Use a separate
        // session with this delegate so the redirect policy covers the handshake too.
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 60
        let socketSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        let task = socketSession.webSocketTask(with: url)
        task.maximumMessageSize = 1024 * 1024
        return MacAccountChannel(session: socketSession, task: task)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private final class MacAccountChannel: ProvisioningChannel, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session; self.task = task; task.resume()
    }
    func receive() async throws -> String {
        switch try await task.receive() {
        case .string(let text): return text
        case .data(let data): return String(decoding: data, as: UTF8.self)
        @unknown default: throw AccountError.portalUnusable
        }
    }
    func send(_ text: String) async throws { try await task.send(.string(text)) }
    func close() async { task.cancel(with: .normalClosure, reason: nil); session.invalidateAndCancel() }
}

public actor MacTrialMachineIdentity: MachineIdentityStorage {
    private var record: MachineIdentityRecord?
    public init() {}
    public func load() -> MachineIdentityRecord? { record }
    public func save(_ record: MachineIdentityRecord?) { self.record = record }
}
#endif
