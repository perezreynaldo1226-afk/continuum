import Foundation
import Security

// Compile alongside the CONTINUUM PINNED SESSION section of the patched SideStore's
// SideStore/Continuum/ContinuumAccount.swift. Arguments: the fixture authority (PEM), then the ports of the local
// servers run_continuum_account_tests.py started: good (this authority, 127.0.0.1; it redirects on some paths),
// wrong-name (this authority, another name), other-authority (another authority, 127.0.0.1), direct (this authority,
// 127.0.0.1, asked for directly through the good server's session), and a closed one. The runner then checks that the
// places the redirects point to were never reached.
@main struct ContinuumPinnedSessionTests {
    static func main() async throws {
        let arguments = CommandLine.arguments
        let pem = try String(contentsOfFile: arguments[1], encoding: .utf8)
        let body = pem.components(separatedBy: "-----")[2].filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: body), let authority = SecCertificateCreateWithData(nil, der as CFData) else {
            preconditionFailure("fixture authority unreadable")
        }
        let (good, wrongName, otherAuthority, direct, closed) = (arguments[2], arguments[3], arguments[4], arguments[5], arguments[6])
        func origin(_ port: String) -> URL { ContinuumPinnedSession.origin("https://127.0.0.1:\(port)")! }
        let session = ContinuumPinnedSession.make(authority: authority, identity: nil, origin: origin(good))

        func status(_ path: String, method: String = "GET", in session: URLSession = session,
                    at url: URL? = nil) async -> Int? {
            var request = URLRequest(url: url ?? (try! ContinuumPinnedSession.endpoint(path, origin: origin(good))))
            request.httpMethod = method
            request.timeoutInterval = 10
            if method == "POST" { request.httpBody = Data(#"{"adi_pb":"fixture secret"}"#.utf8) }
            guard let (_, response) = try? await session.data(for: request) else { return nil }
            return (response as? HTTPURLResponse)?.statusCode
        }

        // The server itself, pinned to its own authority and name.
        let result1 = await status("/v3/client_info")
        precondition(result1 == 200, "the private server isn't reached")
        // Redirects are never followed: to plain http, to another port, or even within the same server.
        let result2 = await status("/v3/get_headers", method: "POST")
        precondition(result2 == 302, "a redirect to http was followed")
        let result3 = await status("/v3/to-other-port")
        precondition(result3 == 302, "a redirect to another port was followed")
        let result4 = await status("/v3/to-same-server")
        precondition(result4 == 302, "a redirect within the server was followed")
        // The provisioning socket's handshake is redirected: it fails, and nothing follows it.
        let socket = session.webSocketTask(with: try ContinuumPinnedSession.endpoint("/v3/provisioning_session", origin: origin(good), socket: true))
        socket.resume()
        let opened = try? await socket.receive()
        precondition(opened == nil, "the redirected socket opened")
        socket.cancel(with: .normalClosure, reason: nil)
        // Through this session, nothing but its own origin, even with the same authority.
        let other = await status("", at: URL(string: "https://127.0.0.1:\(direct)/v3/client_info")!)
        precondition(other == nil, "the session answered another origin")
        // Another name, another authority, or nothing there: refused, with nothing to fall back to.
        for (port, what) in [(wrongName, "another name"), (otherAuthority, "another authority"), (closed, "a closed port")] {
            let other = ContinuumPinnedSession.make(authority: authority, identity: nil, origin: origin(port))
            let url = try ContinuumPinnedSession.endpoint("/v3/client_info", origin: origin(port))
            let result5 = await status("", in: other, at: url)
            precondition(result5 == nil, "\(what) was accepted")
            other.invalidateAndCancel()
        }
        session.finishTasksAndInvalidate()

        // Only fixed /v3/ paths on the exact origin.
        let base = origin(good)
        let headers = try ContinuumPinnedSession.endpoint("/v3/get_headers", origin: base)
        precondition(headers.absoluteString == "https://127.0.0.1:\(good)/v3/get_headers")
        let provisioning = try ContinuumPinnedSession.endpoint("/v3/provisioning_session", origin: base, socket: true)
        precondition(provisioning.scheme == "wss")
        for bad in ["/", "/v1", "/v3/../x", "/v3/a?b=1", "/v3/a#f", "v3/a"] {
            precondition((try? ContinuumPinnedSession.endpoint(bad, origin: base)) == nil, bad)
        }
        precondition(ContinuumPinnedSession.sameOrigin(URL(string: "wss://127.0.0.1:\(good)/v3/x")!, base))
        for other in ["http://127.0.0.1:\(good)/", "https://127.0.0.1:1/", "https://127.0.0.2:\(good)/",
                      "https://u@127.0.0.1:\(good)/", "https://127.0.0.1/"] {
            precondition(!ContinuumPinnedSession.sameOrigin(URL(string: other)!, base), other)
        }
        print("Pinned session passed: only the private server, under its own authority and name; no redirect followed, nothing else reached.")
    }
}
