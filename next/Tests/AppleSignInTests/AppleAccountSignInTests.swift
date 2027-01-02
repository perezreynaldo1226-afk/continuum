import AccountEngine
@testable import AppleSignIn
import CommonCrypto
import CryptoKit
import XCTest

/// A stand-in for Apple's sign-in service: it knows one account's password and plays Apple's side of every step.
final class FakeApple: PortalHTTPTransport, @unchecked Sendable {
    enum Factor { case none, devices, phone }
    let account = "owner@example.com", password = "correct horse"
    var factor: Factor
    var method = "s2k"
    var impostor = false          // answers with a wrong server proof
    var bagHost = "gsa.apple.com"
    var throttle = false
    let code = "123456"
    let salt = Array("0123456789abcdef".utf8)
    let iterations = 1000
    let sk = [UInt8](repeating: 7, count: 32)
    private(set) var requests = [URLRequest]()
    private(set) var proofs = 0
    private var codeAccepted = false
    private var pending: (b: BigUInt, bigB: BigUInt, v: BigUInt)?
    private let lock = NSLock()

    init(factor: Factor) { self.factor = factor }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock {
            requests.append(request)
            let url = request.url!
            func reply(_ body: Data, _ status: Int = 200) -> (Data, HTTPURLResponse) {
                (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            func plist(_ d: [String: Any]) -> Data { try! PropertyListSerialization.data(fromPropertyList: ["Response": d], format: .xml, options: 0) }
            if throttle { return reply(Data(), 429) }
            switch (request.httpMethod!, url.path) {
            case ("GET", "/grandslam/GsService2/lookup"):
                let base = "https://\(bagHost)"
                let bag = ["urls": ["gsService": base + "/grandslam/GsService2", "trustedDeviceSecondaryAuth": base + "/auth/verify/trusteddevice",
                                    "validateCode": base + "/grandslam/GsService2/validate"]]
                return reply(try! PropertyListSerialization.data(fromPropertyList: bag, format: .xml, options: 0))
            case ("POST", "/grandslam/GsService2"):
                let envelope = try! PropertyListSerialization.propertyList(from: request.httpBody!, format: nil) as! [String: Any]
                let r = envelope["Request"] as! [String: Any]
                switch r["o"] as! String {
                case "init": return reply(plist(start(r)))
                case "complete": return reply(plist(finish(r)))
                case "apptokens": return reply(plist(token(r)))
                default: return reply(Data(), 400)
                }
            case ("GET", "/auth"):
                return reply(try! JSONSerialization.data(withJSONObject: ["trustedPhoneNumbers": [["id": 3, "numberWithDialCode": "+1 (•••) •••-••12", "pushMode": "sms"]]]))
            case ("GET", "/auth/verify/trusteddevice"), ("PUT", "/auth/verify/phone"):
                return reply(Data())
            case ("GET", "/grandslam/GsService2/validate"):
                let right = request.value(forHTTPHeaderField: "security-code") == code
                codeAccepted = codeAccepted || right
                return reply(try! PropertyListSerialization.data(fromPropertyList: ["Status": ["ec": right ? 0 : -21669]], format: .xml, options: 0))
            case ("POST", "/auth/verify/phone/securitycode"):
                let body = try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                let right = (body["securityCode"] as! [String: Any])["code"] as? String == code
                codeAccepted = codeAccepted || right
                return reply(right ? Data() : try! JSONSerialization.data(withJSONObject: ["serviceErrors": [["code": "-21669"]]]), right ? 200 : 400)
            default:
                return reply(Data(), 404)
            }
        }
    }

    private func stretched() -> [UInt8] { try! StretchedPassword(password, method: method, salt: salt, iterations: iterations).value }

    private func start(_ r: [String: Any]) -> [String: Any] {
        guard r["u"] as? String == account else { return ["Status": ["ec": -20970]] }
        let n = SRPClient.n, g = SRPClient.g
        let v = g.power(SRPClient.x(salt: salt, password: stretched()), modulo: n)
        let k = BigUInt(bigEndian: SRPClient.hash(n.minimalBytes, SRPClient.pad(g)))
        let b = BigUInt(bigEndian: Array(SHA256.hash(data: Data("server secret \(proofs)".utf8))))
        let bigB = (k * v + g.power(b, modulo: n)) % n
        pending = (b, bigB, v)
        return ["s": Data(salt), "B": Data(bigB.minimalBytes), "i": iterations, "c": "round-\(proofs)", "sp": method, "Status": ["ec": 0]]
    }

    private func finish(_ r: [String: Any]) -> [String: Any] {
        proofs += 1
        let n = SRPClient.n, (b, bigB, v) = pending!
        let envelopeA = requests.compactMap { req -> Data? in
            guard let body = req.httpBody, let e = try? PropertyListSerialization.propertyList(from: body, format: nil) as? [String: Any],
                  let inner = e["Request"] as? [String: Any], inner["o"] as? String == "init" else { return nil }
            return inner["A2k"] as? Data
        }.last!
        let bigA = BigUInt(bigEndian: Array(envelopeA))
        let u = BigUInt(bigEndian: SRPClient.hash(SRPClient.pad(bigA), SRPClient.pad(bigB)))
        let s = ((bigA * v.power(u, modulo: n)) % n).power(b, modulo: n)
        let key = SRPClient.hash(s.minimalBytes)
        let hn = SRPClient.hash(n.minimalBytes), hg = SRPClient.hash(SRPClient.pad(SRPClient.g))
        let m1 = SRPClient.hash(zip(hn, hg).map { $0 ^ $1 }, SRPClient.hash(Array(account.utf8)), salt, bigA.minimalBytes, bigB.minimalBytes, key)
        guard Array(r["M1"] as! Data) == m1 else { return ["Status": ["ec": -22406, "em": "wrong password"]] }
        var m2 = SRPClient.hash(bigA.minimalBytes, m1, key)
        if impostor { m2[0] ^= 1 }
        let data: [String: Any] = ["adsid": "000123-10-abc", "GsIdmsToken": "idms-token", "sk": Data(sk), "c": Data([9, 9]), "fn": "Rey", "ln": "Owner"]
        let plain = try! PropertyListSerialization.data(fromPropertyList: data, format: .xml, options: 0)
        let spdKey = AppleKeys.mac(s.minimalBytes, Array("extra data key:".utf8))
        let iv = Array(AppleKeys.mac(s.minimalBytes, Array("extra data iv:".utf8)).prefix(16))
        var status: [String: Any] = ["ec": 0]
        if !codeAccepted {
            switch factor {
            case .none: break
            case .devices: status["au"] = "trustedDeviceSecondaryAuth"
            case .phone: status["au"] = "secondaryAuth"
            }
        }
        return ["M2": Data(m2), "spd": Data(Self.encryptCBC(key: spdKey, iv: iv, Array(plain))), "Status": status]
    }

    private func token(_ r: [String: Any]) -> [String: Any] {
        let expected = AppleKeys.mac(sk, Array("apptokens".utf8), Array("000123-10-abc".utf8), Array("com.apple.gs.xcode.auth".utf8))
        guard Array(r["checksum"] as! Data) == expected, r["t"] as? String == "idms-token" else { return ["Status": ["ec": -1]] }
        let token: [String: Any] = ["status-code": 200, "t": ["com.apple.gs.xcode.auth": ["token": "developer-token", "expiry": 1_800_000_000_000]]]
        let plain = try! PropertyListSerialization.data(fromPropertyList: token, format: .xml, options: 0)
        let nonce = [UInt8](repeating: 5, count: 16)
        let box = try! AES.GCM.seal(plain, using: SymmetricKey(data: sk), nonce: AES.GCM.Nonce(data: nonce), authenticating: Array("XYZ".utf8))
        return ["et": Data(Array("XYZ".utf8) + nonce + Array(box.ciphertext) + Array(box.tag)), "Status": ["ec": 0]]
    }

    static func encryptCBC(key: [UInt8], iv: [UInt8], _ plain: [UInt8]) -> [UInt8] {
        let pad = 16 - plain.count % 16
        let padded = plain + [UInt8](repeating: UInt8(pad), count: pad)
        var out = [UInt8](repeating: 0, count: padded.count)
        var moved = 0
        _ = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), 0, key, key.count, iv, padded, padded.count, &out, out.count, &moved)
        return out
    }
}

struct FakeServer: AnisetteHeaderProvider {
    func headers(at now: Date) async throws -> [String: String] {
        ["X-Apple-I-MD": "otp", "X-Apple-I-MD-M": "machine", "X-Mme-Device-Id": "DEVICE", "X-MMe-Client-Info": "<MacBookPro18,3> <macOS;15.0>",
         "X-Apple-I-MD-RINFO": "17106176", "X-Apple-I-Client-Time": "2027-01-01T00:00:00Z"]
    }
}

final class AppleAccountSignInTests: XCTestCase {
    func signIn(_ apple: FakeApple) -> AppleAccountSignIn { AppleAccountSignIn(transport: apple, server: FakeServer()) }
    let expected = AppleDeveloperSession(accountID: "000123-10-abc", token: "developer-token",
                                         expires: Date(timeIntervalSince1970: 1_800_000_000), name: "Rey Owner")

    func testWithoutASecondFactorItSignsInAndOnlyTalksToApple() async throws {
        let apple = FakeApple(factor: .none)
        let step = try await signIn(apple).begin(account: apple.account, password: apple.password)
        XCTAssertEqual(step, .signedIn(expected))
        XCTAssertTrue(apple.requests.allSatisfy { $0.url?.host == "gsa.apple.com" && $0.url?.scheme == "https" })
        for request in apple.requests {
            let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
            XCTAssertFalse(body.contains(apple.password), "the password itself is never sent")
        }
        let first = try XCTUnwrap(apple.requests.first { $0.httpMethod == "POST" })
        XCTAssertEqual(first.value(forHTTPHeaderField: "X-Apple-Client-App-Name"), "Continuum")
        XCTAssertTrue(String(decoding: first.httpBody!, as: UTF8.self).contains("DEVICE"), "the machine's headers are in cpd")
    }

    func testTheHexPasswordMethodWorksToo() async throws {
        let apple = FakeApple(factor: .none); apple.method = "s2k_fo"
        let step = try await signIn(apple).begin(account: apple.account, password: apple.password)
        XCTAssertEqual(step, .signedIn(expected))
    }

    func testACodeFromTrustedDevicesThenASecondProof() async throws {
        let apple = FakeApple(factor: .devices)
        let s = signIn(apple)
        let first = try await s.begin(account: apple.account, password: apple.password)
        XCTAssertEqual(first, .needsCode(.appleDevices, note: nil))
        let short = try await s.submit(code: "12")
        XCTAssertEqual(short, .needsCode(.appleDevices, note: "The code is 6 digits."))
        let wrong = try await s.submit(code: "000000")
        XCTAssertEqual(wrong, .needsCode(.appleDevices, note: SignInProblem.wrongCode.words))
        let done = try await s.submit(code: apple.code)
        XCTAssertEqual(done, .signedIn(expected))
        XCTAssertEqual(apple.proofs, 2, "Apple gets a second password proof after the code")
        do { _ = try await s.submit(code: apple.code); XCTFail("nothing is left waiting") } catch {
            XCTAssertEqual(error as? SignInProblem, .noSignInInProgress)
        }
    }

    func testACodeByTextToTheTrustedNumber() async throws {
        let apple = FakeApple(factor: .phone)
        let s = signIn(apple)
        let first = try await s.begin(account: apple.account, password: apple.password)
        XCTAssertEqual(first, .needsCode(.text(to: "+1 (•••) •••-••12"), note: nil))
        let done = try await s.submit(code: apple.code)
        XCTAssertEqual(done, .signedIn(expected))
    }

    func testTooManyWrongCodesEndTheAttempt() async throws {
        let apple = FakeApple(factor: .devices)
        let s = signIn(apple)
        _ = try await s.begin(account: apple.account, password: apple.password)
        for _ in 0..<4 { _ = try await s.submit(code: "000000") }
        do { _ = try await s.submit(code: "000000"); XCTFail() } catch { XCTAssertEqual(error as? SignInProblem, .wrongCode) }
        do { _ = try await s.submit(code: apple.code); XCTFail() } catch { XCTAssertEqual(error as? SignInProblem, .noSignInInProgress) }
    }

    func testRefusals() async throws {
        let apple = FakeApple(factor: .none)
        await assertProblem(.wrongPassword) { try await self.signIn(apple).begin(account: apple.account, password: "wrong") }
        await assertProblem(.unknownAccount) { try await self.signIn(apple).begin(account: "someone@example.com", password: "x") }
        let impostor = FakeApple(factor: .none); impostor.impostor = true
        await assertProblem(.notApple) { try await self.signIn(impostor).begin(account: impostor.account, password: impostor.password) }
        let elsewhere = FakeApple(factor: .none); elsewhere.bagHost = "gsa.example.com"
        await assertProblem(.appleChanged("no sign-in address")) { try await self.signIn(elsewhere).begin(account: elsewhere.account, password: elsewhere.password) }
        XCTAssertTrue(elsewhere.requests.allSatisfy { $0.url?.host == "gsa.apple.com" }, "an address outside Apple is never used")
        let busy = FakeApple(factor: .none); busy.throttle = true
        await assertProblem(.slowDown) { try await self.signIn(busy).begin(account: busy.account, password: busy.password) }
        XCTAssertEqual(busy.requests.count, 1, "a 429 is not retried")
    }

    func assertProblem(_ expected: SignInProblem, _ body: @escaping () async throws -> SignInStep, line: UInt = #line) async {
        do { _ = try await body(); XCTFail("no problem", line: line) } catch { XCTAssertEqual(error as? SignInProblem, expected, line: line) }
    }

    func testAppleHostsOnly() {
        XCTAssertTrue(AppleAccountSignIn.isApple(URL(string: "https://gsa.apple.com/auth")!))
        for bad in ["http://gsa.apple.com/a", "https://gsa.apple.com.evil.example/a", "https://user@gsa.apple.com/a", "https://gsa.apple.com:444/a"] {
            XCTAssertFalse(AppleAccountSignIn.isApple(URL(string: bad)!), bad)
        }
    }
}
