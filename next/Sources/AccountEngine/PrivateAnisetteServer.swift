// Continuum Next — AccountEngine: Private Anisette server connector.
// Ported from `qualification/phase4_installer/continuum_setup/private_anisette.py`.
//
// RULES:
// - Single configured private origin only (Mac loopback or RFC 1918 IPv4).
// - Never mixes private and public Anisette servers, and never falls back to public servers.
// - Validates Mac-backend Anisette headers before any sign-in attempt.

import Foundation

public struct PrivateAnisetteConfig: Codable, Equatable, Sendable {
    public let origin: URL
    public let pinnedCASHA256: String?
    public let requiresClientIdentity: Bool

    public init(
        origin: URL,
        pinnedCASHA256: String? = nil,
        requiresClientIdentity: Bool = false,
        allowLoopbackHTTP: Bool = false
    ) throws {
        guard let components = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              components.user == nil,
              components.password == nil,
              components.path.isEmpty,
              components.query == nil,
              components.fragment == nil,
              let host = components.host,
              let port = components.port,
              (1...65535).contains(port) else {
            throw AccountError.portalUnusable
        }

        let isLoopback = (host == "127.0.0.1")
        let isPrivateLAN = Self.isRFC1918IPv4(host)

        if isLoopback {
            guard scheme == "https" || (allowLoopbackHTTP && scheme == "http") else {
                throw AccountError.portalUnusable
            }
        } else if isPrivateLAN {
            guard scheme == "https",
                  let sha = pinnedCASHA256?.lowercased(),
                  sha.utf8.count == 64,
                  sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw AccountError.portalUnusable
            }
        } else {
            // Refuses DNS names and public IP addresses.
            throw AccountError.portalUnusable
        }

        self.origin = origin
        self.pinnedCASHA256 = pinnedCASHA256?.lowercased()
        self.requiresClientIdentity = requiresClientIdentity
    }

    static func isRFC1918IPv4(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap { UInt8($0) }
        guard octets.count == 4 else { return false }
        if octets[0] == 10 { return true }
        if octets[0] == 172, (16...31).contains(octets[1]) { return true }
        if octets[0] == 192, octets[1] == 168 { return true }
        return false
    }
}

/// Connects to the owner's single configured private Anisette server (`anisette-server-rs`
/// macOS backend on Mac loopback or pinned-CA/mTLS home LAN). Never falls back to public servers.
public actor PrivateAnisetteServer: AnisetteHeaderProvider {
    public static let requiredHeaderKeys: [String] = [
        "X-Apple-I-MD",
        "X-Apple-I-MD-M",
        "X-Apple-I-MD-RINFO",
        "X-Apple-I-Client-Time",
        "X-MMe-Client-Info",
    ]

    public let config: PrivateAnisetteConfig
    private let transport: any PortalHTTPTransport

    public init(config: PrivateAnisetteConfig, transport: any PortalHTTPTransport) {
        self.config = config
        self.transport = transport
    }

    public func headers(at now: Date) async throws -> [String: String] {
        let url = config.origin.appendingPathComponent("v1/get_headers")
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await transport.send(request)
        guard (200..<300).contains(response.statusCode),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AccountError.portalUnusable
        }

        var result: [String: String] = [:]
        for (key, value) in obj {
            if let text = value as? String, !text.isEmpty {
                result[key] = text
            }
        }
        if result["X-Apple-I-Client-Time"] == nil {
            result["X-Apple-I-Client-Time"] = ISO8601DateFormatter().string(from: now)
        }

        // Refuse incomplete or non-macOS-backend responses before any sign-in attempt.
        for required in Self.requiredHeaderKeys {
            guard let val = result[required], !val.isEmpty else {
                throw AccountError.portalUnusable
            }
        }
        if let clientInfo = result["X-MMe-Client-Info"],
           clientInfo.lowercased().contains("windows") {
            throw AccountError.portalUnusable
        }
        return result
    }
}
