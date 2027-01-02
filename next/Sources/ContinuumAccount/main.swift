// continuum-account: the first real test of Continuum's own Apple sign-in, on the Mac, run by the owner.
//
//   continuum-account profile --server http://127.0.0.1:6971 --account <Apple Account email>
//                             --identifier <installed App ID> --device <iPhone UDID> --out <new file>
//
// It signs in (the owner types SIGN IN, then the password, hidden, and a code if Apple sends one), then downloads
// the profile of an App ID that already exists, for an iPhone that's already registered. It never makes an App ID,
// a certificate or a device, and keeps no token: the session ends when the command does. Only the machine
// identity for the private server is kept (Application Support/Continuum, readable by this user only).

import AccountEngine
import AppleSignIn
import Darwin
import Foundation

func fail(_ words: String) -> Never { FileHandle.standardError.write(Data("continuum-account: \(words)\n".utf8)); exit(1) }

func describe(_ error: Error) -> String {
    switch error {
    case let p as SignInProblem: return p.words
    case let p as DeveloperServicesProblem: return p.words
    case let p as PrivateServerProblem: return p.words
    default: return "\(error)"
    }
}

/// Apple through AccountEngine's https-only transport; the private server only on http://127.0.0.1:<port>.
struct Router: PortalHTTPTransport {
    let apple = URLSessionPortalHTTPTransport(allowedHosts: ["gsa.apple.com", "developerservices2.apple.com"])
    let server: URL
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        guard let url = request.url else { throw AccountError.portalUnusable }
        if url.host == "127.0.0.1" {
            guard url.scheme == "http", url.port == server.port else { throw AccountError.portalUnusable }
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            guard let http = response as? HTTPURLResponse, http.url?.host == "127.0.0.1" else { throw AccountError.portalUnusable }
            return (data, http)
        }
        return try await apple.send(request)
    }
}

/// The machine identity in a file only this user can read.
actor FileStorage: MachineIdentityStorage {
    let file: URL
    init(_ file: URL) { self.file = file }
    func load() -> MachineIdentityRecord? { (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(MachineIdentityRecord.self, from: $0) } }
    func save(_ record: MachineIdentityRecord?) throws {
        guard let record else { try? FileManager.default.removeItem(at: file); return }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let temporary = file.appendingPathExtension("new")
        FileManager.default.createFile(atPath: temporary.path, contents: try JSONEncoder().encode(record), attributes: [.posixPermissions: 0o600])
        _ = try FileManager.default.replaceItemAt(file, withItemAt: temporary)
    }
}

var options = [String: String]()
var args = Array(CommandLine.arguments.dropFirst())
guard args.first == "profile" else { fail("usage: continuum-account profile --server URL --account EMAIL --identifier APPID --device UDID --out FILE") }
args.removeFirst()
while args.count >= 2, args[0].hasPrefix("--") { options[String(args[0].dropFirst(2))] = args[1]; args.removeFirst(2) }
guard args.isEmpty, let serverText = options["server"], let account = options["account"], let identifier = options["identifier"],
      let device = options["device"], let outPath = options["out"] else { fail("every option is needed once") }
guard let server = URL(string: serverText), server.scheme == "http", server.host == "127.0.0.1", server.port != nil, server.path.isEmpty else {
    fail("--server must be http://127.0.0.1:<port>, the private server on this Mac")
}
let out = URL(fileURLWithPath: outPath)
guard outPath.hasPrefix("/"), !FileManager.default.fileExists(atPath: out.path) else { fail("--out must be a new file, given as a full path") }

print("""
This signs in to \(account) through the private server on this Mac, then downloads the existing profile for
\(identifier) on the iPhone \(device.prefix(8))…, into \(out.path).
Nothing is made, changed or revoked on the Apple Account. Type SIGN IN to go on:
""", terminator: " ")
guard readLine() == "SIGN IN" else { fail("stopped; nothing was sent") }

var buffer = [CChar](repeating: 0, count: 256)
guard let typed = readpassphrase("Apple Account password (hidden): ", &buffer, buffer.count, RPP_REQUIRE_TTY) else { fail("no password") }
let password = String(cString: typed)
buffer.withUnsafeMutableBytes { _ = memset_s($0.baseAddress, $0.count, 0, $0.count) }

let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Continuum")
let transport = Router(server: server)
let anisette = PrivateSignInServer(origin: server, transport: transport, storage: FileStorage(support.appendingPathComponent("machine-identity.json")))

let done = DispatchSemaphore(value: 0)
Task {
    do {
        let signIn = AppleAccountSignIn(transport: transport, server: anisette)
        var step = try await signIn.begin(account: account, password: password)
        while case .needsCode(let delivery, let note) = step {
            if let note { print(note) }
            switch delivery {
            case .appleDevices: print("Enter the code shown on your Apple devices:", terminator: " ")
            case .text(let to): print("Enter the code texted to \(to):", terminator: " ")
            case .call(let to): print("Enter the code Apple reads out on \(to):", terminator: " ")
            }
            guard let code = readLine() else { await signIn.cancel(); fail("stopped") }
            step = try await signIn.submit(code: code)
        }
        guard case .signedIn(let session) = step else { fail("not signed in") }
        print("Signed in.")
        let services = AppleDeveloperServices(session: session, transport: transport, server: anisette)
        let teams = try await services.teams()
        guard teams.count == 1, let team = teams.first else { fail("this Apple Account has \(teams.count) teams; this test handles exactly one") }
        let fetched = try await services.profile(team: team.id, identifier: identifier, deviceUDID: device, consent: nil)
        FileManager.default.createFile(atPath: out.path, contents: fetched.file, attributes: [.posixPermissions: 0o600])
        let expiry = DateFormatter.localizedString(from: fetched.metadata.expiresAt, dateStyle: .medium, timeStyle: .short)
        print("Profile saved: \(fetched.metadata.uuid), \(fetched.metadata.deviceCount) device(s), \(fetched.metadata.certificateSerials.count) certificate(s), expires \(expiry).")
        exit(0)
    } catch {
        fail(describe(error))
    }
}
done.wait()
