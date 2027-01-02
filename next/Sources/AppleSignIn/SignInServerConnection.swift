// How the iPhone reaches the sign-in server and Apple. The server is trusted only through the authority pinned
// in its file, and is shown this iPhone's certificate when its front door asks. Apple is trusted as usual.
// Nothing else is reachable, and redirects are refused. The file and the machine identity live in the keychain,
// for this device only.

import AccountEngine
import Foundation
import Security

public enum SignInKeychain {
    static let service = "org.continuum.next.signin"
    static let keyTag = Data("org.continuum.next.signin.device-key".utf8)
    static let certificateLabel = "Continuum sign-in device"

    static func read(_ account: String) -> Data? {
        var found: CFTypeRef?
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                                      kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne, kSecUseDataProtectionKeychain: true]
        return SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess ? found as? Data : nil
    }

    static func write(_ account: String, _ data: Data?) throws {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account,
                                      kSecUseDataProtectionKeychain: true]
        SecItemDelete(query as CFDictionary)
        guard let data else { return }
        var add = query
        add[kSecValueData] = data
        add[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw SignInServerFile.Problem.key }
    }

    /// Saves the server file and puts its iPhone certificate and key where TLS can use them.
    public static func save(_ file: SignInServerFile, raw: Data) throws {
        let key = try file.privateKey()
        guard let certificate = SecCertificateCreateWithData(nil, file.deviceCertificate as CFData) else { throw SignInServerFile.Problem.certificate }
        SecItemDelete([kSecClass: kSecClassKey, kSecAttrApplicationTag: keyTag, kSecUseDataProtectionKeychain: true] as CFDictionary)
        SecItemDelete([kSecClass: kSecClassCertificate, kSecAttrLabel: certificateLabel, kSecUseDataProtectionKeychain: true] as CFDictionary)
        let keyStatus = SecItemAdd([kSecClass: kSecClassKey, kSecValueRef: key, kSecAttrApplicationTag: keyTag, kSecAttrIsPermanent: true,
                                    kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, kSecUseDataProtectionKeychain: true] as CFDictionary, nil)
        let certificateStatus = SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: certificate, kSecAttrLabel: certificateLabel,
                                            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, kSecUseDataProtectionKeychain: true] as CFDictionary, nil)
        guard keyStatus == errSecSuccess || keyStatus == errSecDuplicateItem, certificateStatus == errSecSuccess || certificateStatus == errSecDuplicateItem else {
            throw SignInServerFile.Problem.key
        }
        try write("server-file", raw)
        try write("machine-identity", nil)       // a new server means a new machine identity
    }

    public static func serverFile() -> SignInServerFile? { read("server-file").flatMap { try? SignInServerFile.read($0) } }

    /// This iPhone's certificate with its key, for the server's front door.
    static func identity(for file: SignInServerFile) -> SecIdentity? {
        var found: CFTypeRef?
        let query: [CFString: Any] = [kSecClass: kSecClassIdentity, kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitAll,
                                      kSecUseDataProtectionKeychain: true]
        guard SecItemCopyMatching(query as CFDictionary, &found) == errSecSuccess, let all = found as? [SecIdentity] else { return nil }
        return all.first { identity in
            var certificate: SecCertificate?
            return SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess && certificate.map { SecCertificateCopyData($0) as Data } == file.deviceCertificate
        }
    }
}

/// The machine identity, in the keychain.
public struct KeychainMachineIdentity: MachineIdentityStorage {
    public init() {}
    public func load() async -> MachineIdentityRecord? { SignInKeychain.read("machine-identity").flatMap { try? JSONDecoder().decode(MachineIdentityRecord.self, from: $0) } }
    public func save(_ record: MachineIdentityRecord?) async throws { try SignInKeychain.write("machine-identity", try record.map { try JSONEncoder().encode($0) }) }
}

public final class SignInServerConnection: NSObject, PortalHTTPTransport, URLSessionTaskDelegate, URLSessionWebSocketDelegate, @unchecked Sendable {
    static let appleHosts: Set<String> = ["gsa.apple.com", "developerservices2.apple.com"]
    private let file: SignInServerFile
    private let identity: SecIdentity?
    private var session: URLSession!

    public init(file: SignInServerFile) {
        self.file = file
        self.identity = SignInKeychain.identity(for: file)
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    }

    public var hasDeviceCertificate: Bool { identity != nil }

    func isServer(_ url: URL) -> Bool {
        url.host?.lowercased() == file.origin.host?.lowercased() && url.port == file.origin.port && (url.scheme == "https" || url.scheme == "wss")
    }

    func allowed(_ url: URL) -> Bool {
        isServer(url) || (url.scheme == "https" && Self.appleHosts.contains(url.host?.lowercased() ?? "") && url.port == nil && url.user == nil)
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url, allowed(url) else { throw AccountError.portalUnusable }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, let final = http.url, allowed(final) else { throw AccountError.portalUnusable }
        return (data, http)
    }

    /// The provisioning websocket, over this connection (so the same trust and certificate apply).
    public func channel(_ url: URL) async throws -> any ProvisioningChannel {
        guard isServer(url), url.scheme == "wss" else { throw AccountError.portalUnusable }
        return WebSocketChannel(session.webSocketTask(with: url))
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        let isServer = space.host.lowercased() == file.origin.host?.lowercased() && space.port == file.origin.port
        switch space.authenticationMethod {
        case NSURLAuthenticationMethodServerTrust where isServer:
            guard let trust = space.serverTrust, let authority = SecCertificateCreateWithData(nil, file.authority as CFData) else {
                return completionHandler(.cancelAuthenticationChallenge, nil)
            }
            SecTrustSetAnchorCertificates(trust, [authority] as CFArray)
            SecTrustSetAnchorCertificatesOnly(trust, true)
            SecTrustSetNetworkFetchAllowed(trust, false)
            guard SecTrustEvaluateWithError(trust, nil) else { return completionHandler(.cancelAuthenticationChallenge, nil) }
            completionHandler(.useCredential, URLCredential(trust: trust))
        case NSURLAuthenticationMethodClientCertificate where isServer:
            guard let identity else { return completionHandler(.cancelAuthenticationChallenge, nil) }
            completionHandler(.useCredential, URLCredential(identity: identity, certificates: nil, persistence: .forSession))
        case NSURLAuthenticationMethodServerTrust:
            completionHandler(.performDefaultHandling, nil)      // Apple: the system's usual trust
        default:
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
