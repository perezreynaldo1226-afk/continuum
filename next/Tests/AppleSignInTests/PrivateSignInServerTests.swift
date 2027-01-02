import AccountEngine
@testable import AppleSignIn
import XCTest

actor MemoryStorage: MachineIdentityStorage {
    var record: MachineIdentityRecord?
    var saves = 0
    init(_ record: MachineIdentityRecord? = nil) { self.record = record }
    func load() -> MachineIdentityRecord? { record }
    func save(_ r: MachineIdentityRecord?) throws { record = r; saves += 1 }
}

/// The private server and Apple's provisioning addresses, as one fake.
final class FakePrivateServer: PortalHTTPTransport, @unchecked Sendable {
    var clientInfo = "<MacBookPro18,3> <Mac OS X;15.0;24A335> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
    var forgetOnce = false
    private(set) var log = [String]()
    private(set) var provisioned = Set<String>()
    private let lock = NSLock()

    func record(_ s: String) { lock.lock(); log.append(s); lock.unlock() }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        func reply(_ data: Data, _ status: Int = 200) -> (Data, HTTPURLResponse) { (data, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!) }
        func json(_ d: [String: Any]) -> (Data, HTTPURLResponse) { reply(try! JSONSerialization.data(withJSONObject: d)) }
        func plist(_ d: [String: Any]) -> (Data, HTTPURLResponse) { reply(try! PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0)) }
        record("\(request.httpMethod ?? "GET") \(url.host ?? "")\(url.path)")
        switch (url.host, url.path) {
        case ("127.0.0.1", "/v3/client_info"): return json(["client_info": clientInfo, "user_agent": "akd/1.0"])
        case ("127.0.0.1", "/v3/get_headers"):
            let body = try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            lock.lock(); let known = provisioned.contains(body["adi_pb"]!); let forget = forgetOnce; forgetOnce = false; lock.unlock()
            if forget || !known { return json(["result": "GetHeadersError", "message": "ADI error -45061"]) }
            return json(["result": "Headers", "X-Apple-I-MD": "otp-\(body["identifier"]!.prefix(4))", "X-Apple-I-MD-M": "machine", "X-Apple-I-MD-RINFO": "17106176"])
        case ("gsa.apple.com", "/grandslam/GsService2/lookup"):
            return plist(["urls": ["midStartProvisioning": "https://gsa.apple.com/grandslam/MidService/startMachineProvisioning",
                                   "midFinishProvisioning": "https://gsa.apple.com/grandslam/MidService/finishMachineProvisioning"]])
        case ("gsa.apple.com", "/grandslam/MidService/startMachineProvisioning"):
            XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Apple-I-MD-LU"))
            return plist(["Response": ["spim": "SPIM", "Status": ["ec": 0]]])
        case ("gsa.apple.com", "/grandslam/MidService/finishMachineProvisioning"):
            let body = try PropertyListSerialization.propertyList(from: request.httpBody!, format: nil) as! [String: Any]
            XCTAssertEqual((body["Request"] as? [String: Any])?["cpim"] as? String, "CPIM")
            return plist(["Response": ["ptm": "PTM", "tk": "TK", "Status": ["ec": 0]]])
        default: return reply(Data(), 404)
        }
    }

    /// The server's side of the provisioning websocket.
    final class Channel: ProvisioningChannel, @unchecked Sendable {
        let server: FakePrivateServer
        var step = 0
        var sent = [[String: String]]()
        init(_ server: FakePrivateServer) { self.server = server }
        func receive() async throws -> String {
            let next: [String: Any]
            switch step {
            case 0: next = ["result": "GiveIdentifier"]
            case 1: next = ["result": "GiveStartProvisioningData"]
            case 2: next = ["result": "GiveEndProvisioningData", "cpim": "CPIM"]
            default:
                XCTAssertEqual(sent.map { $0.keys.sorted() }, [["identifier"], ["spim"], ["ptm", "tk"]])
                XCTAssertEqual(sent[1]["spim"], "SPIM"); XCTAssertEqual(sent[2]["tk"], "TK")
                let blob = "adi-\(sent[0]["identifier"]!)"
                server.lock.lock(); server.provisioned.insert(Data(blob.utf8).base64EncodedString()); server.lock.unlock()
                next = ["result": "ProvisioningSuccess", "adi_pb": Data(blob.utf8).base64EncodedString()]
            }
            step += 1
            return String(decoding: try JSONSerialization.data(withJSONObject: next), as: UTF8.self)
        }
        func send(_ text: String) async throws { sent.append(try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: String]) }
        func close() async {}
    }
}

final class PrivateSignInServerTests: XCTestCase {
    let origin = URL(string: "http://127.0.0.1:6971")!

    func server(_ fake: FakePrivateServer, _ storage: MemoryStorage, opened: @escaping @Sendable (URL) -> Void = { _ in }) -> PrivateSignInServer {
        PrivateSignInServer(origin: origin, transport: fake, storage: storage) { url in opened(url); return FakePrivateServer.Channel(fake) }
    }

    func testTheFirstUseProvisionsOnceAndTheIdentityIsKept() async throws {
        let fake = FakePrivateServer(), storage = MemoryStorage()
        let sockets = Counter()
        let s = server(fake, storage) { url in XCTAssertEqual(url.absoluteString, "ws://127.0.0.1:6971/v3/provisioning_session"); sockets.add() }
        let first = try await s.headers(at: Date())
        let stored = await storage.record
        let record = try XCTUnwrap(stored)
        XCTAssertNotNil(record.adiPB)
        XCTAssertEqual(first["X-Mme-Device-Id"], record.deviceID)
        XCTAssertEqual(first["X-MMe-Client-Info"], fake.clientInfo)
        XCTAssertNoThrow(try MachineIdentity(first), "everything the sign-in needs is there")
        _ = try await s.headers(at: Date())
        XCTAssertEqual(sockets.value, 1, "provisioned once")
        // A new launch with the stored identity doesn't provision again.
        let again = server(fake, storage) { _ in sockets.add() }
        _ = try await again.headers(at: Date())
        XCTAssertEqual(sockets.value, 1)
    }

    func testAForgottenIdentityIsReplacedOnce() async throws {
        let fake = FakePrivateServer(), storage = MemoryStorage()
        let s = server(fake, storage)
        let before = try await s.headers(at: Date())
        fake.forgetOnce = true
        let after = try await s.headers(at: Date())
        XCTAssertNotEqual(before["X-Mme-Device-Id"], after["X-Mme-Device-Id"])
    }

    func testOnlyTheMacLibraryIsAcceptedAndNothingReachesApple() async throws {
        let fake = FakePrivateServer(); fake.clientInfo = "<PC> <Windows;6.2(0,0);9200> <com.apple.AuthKit/1 (com.apple.iCloud/7.21)>"
        do { _ = try await server(fake, MemoryStorage()).headers(at: Date()); XCTFail() }
        catch { XCTAssertEqual(error as? PrivateServerProblem, .notMacBackend) }
        XCTAssertFalse(fake.log.contains { $0.contains("gsa.apple.com") })
    }

    func testIdentityValues() {
        let r = MachineIdentityRecord(identifier: Data((0..<16).map(UInt8.init)), adiPB: nil)
        XCTAssertEqual(r.deviceID, "00010203-0405-0607-0809-0A0B0C0D0E0F")
        XCTAssertEqual(r.localUser.count, 64)
        XCTAssertNotEqual(MachineIdentityRecord.new().identifier, MachineIdentityRecord.new().identifier)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock(); private var n = 0
    func add() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
