import XCTest
@testable import ContinuumMacCore

// Pretend programs only: nothing here runs devicectl or reaches a device.
final class DeviceInventoryTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("cm-tests-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func program(_ body: String) throws -> URL {
        let url = folder.appendingPathComponent("tool-" + UUID().uuidString)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    // A pretend xcrun: writes `json` to the path after --json-output, then exits with `status`.
    private func xcrun(writing json: String?, status: Int = 0, before: String = "") throws -> URL {
        let write = json.map { "printf '%s' '\($0)' > \"$out\"" } ?? ":"
        return try program("""
        \(before)
        out=""; while [ $# -gt 0 ]; do if [ "$1" = "--json-output" ]; then out="$2"; fi; shift; done
        [ -n "$out" ] || exit 64
        \(write)
        exit \(status)
        """)
    }

    // MARK: BoundedProcess

    func testExitStatusAndOutputs() throws {
        let p = try program("printf out; printf err >&2; exit 3")
        XCTAssertEqual(BoundedProcess(executable: p, arguments: [], timeout: 5).run(),
                       .exited(status: 3, stdout: Data("out".utf8), stderr: Data("err".utf8), truncated: false))
    }

    func testArgumentsAreNotInterpreted() throws {
        let p = try program("printf '%s|' \"$@\"")
        let odd = ["a b", "$(echo no)", "; rm -rf x", "*"]
        guard case let .exited(0, out, _, _) = BoundedProcess(executable: p, arguments: odd, timeout: 5).run() else { return XCTFail() }
        XCTAssertEqual(String(decoding: out, as: UTF8.self), odd.joined(separator: "|") + "|")
    }

    func testOutputIsCappedAndTheProgramStillFinishes() throws {
        // Far more than a pipe holds: a reader that stopped draining would hang here.
        let p = try program("head -c 3000000 /dev/zero; head -c 3000000 /dev/zero >&2; exit 0")
        guard case let .exited(0, out, err, truncated) = BoundedProcess(executable: p, arguments: [], timeout: 20, limit: 1000).run()
        else { return XCTFail() }
        XCTAssertEqual(out.count, 1000)
        XCTAssertEqual(err.count, 1000)
        XCTAssertTrue(truncated)
    }

    func testTimeoutStopsTheProgram() throws {
        let p = try program("exec sleep 30")
        let start = Date()
        XCTAssertEqual(BoundedProcess(executable: p, arguments: [], timeout: 0.5).run(), .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    func testAProgramThatIgnoresTerminateIsKilled() throws {
        let p = try program("trap '' TERM; while :; do sleep 1; done")
        let start = Date()
        XCTAssertEqual(BoundedProcess(executable: p, arguments: [], timeout: 0.5).run(), .timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(start), 8)
    }

    func testMissingProgram() {
        XCTAssertEqual(BoundedProcess(executable: folder.appendingPathComponent("none"), arguments: [], timeout: 2).run(), .couldNotStart)
    }

    func testSignal() throws {
        let p = try program("kill -9 $$")
        XCTAssertEqual(BoundedProcess(executable: p, arguments: [], timeout: 5).run(), .signaled(9))
    }

    // MARK: DeviceInventory

    func testTheCommandIsFixed() {
        let args = DeviceInventory(timeout: 30).arguments(json: URL(fileURLWithPath: "/private/x/devices.json"))
        XCTAssertEqual(args, ["devicectl", "list", "devices", "--timeout", "30", "--quiet", "--omit-deprecated-fields-in-json",
                              "--json-output", "/private/x/devices.json"])
        for word in ["pair", "unpair", "install", "uninstall", "launch", "reboot", "erase", "copy"] {
            XCTAssertFalse(args.contains(word), word)
        }
    }

    func testAListReportsOnlyItsShape() throws {
        let json = #"{"info":{"jsonVersion":2,"outcome":"success"},"result":{"devices":[{"name":"Rey phone","identifier":"00008110-001A2B3C4D5E6F70"},{"name":"Other","identifier":"X"}]}}"#
        guard case let .formatNotQualified(shape) = DeviceInventory(xcrun: try xcrun(writing: json), timeout: 5).list() else { return XCTFail() }
        let text = shape.lines.joined(separator: "\n")
        XCTAssertTrue(text.contains(".result.devices: array [2]"))
        XCTAssertTrue(text.contains(".result.devices[].name: string"))
        XCTAssertTrue(text.contains(".info.jsonVersion: number"))
        for secret in ["Rey", "00008110", "success", "Other"] { XCTAssertFalse(text.contains(secret), secret) }
    }

    func testAnEmptyListIsStillAnAnswer() throws {
        guard case let .formatNotQualified(shape) = DeviceInventory(xcrun: try xcrun(writing: #"{"result":{"devices":[]}}"#), timeout: 5).list()
        else { return XCTFail() }
        XCTAssertTrue(shape.lines.contains(".result.devices: array [0]"))
    }

    func testNoAnswerIsNotAnEmptyList() throws {
        XCTAssertEqual(DeviceInventory(xcrun: try xcrun(writing: nil), timeout: 5).list(), .noResult)
    }

    func testAnErrorIsAnError() throws {
        XCTAssertEqual(DeviceInventory(xcrun: try xcrun(writing: #"{"error":"x"}"#, status: 1), timeout: 5).list(), .failed(status: 1))
    }

    func testMalformedJSON() throws {
        XCTAssertEqual(DeviceInventory(xcrun: try xcrun(writing: "{not json"), timeout: 5).list(), .unreadable)
    }

    func testTooLargeJSON() throws {
        let big = try program("""
        out=""; while [ $# -gt 0 ]; do if [ "$1" = "--json-output" ]; then out="$2"; fi; shift; done
        printf '[' > "$out"; yes '0,' | head -c 4999998 >> "$out"; printf '0]' >> "$out"
        """)
        XCTAssertEqual(DeviceInventory(xcrun: big, timeout: 10).list(), .unreadable)
        // The same, just under the limit, is read: the size alone refused it.
        let under = try program("""
        out=""; while [ $# -gt 0 ]; do if [ "$1" = "--json-output" ]; then out="$2"; fi; shift; done
        printf '[' > "$out"; yes '0,' | head -c 3999999 >> "$out"; printf '0]' >> "$out"
        """)
        guard case .formatNotQualified = DeviceInventory(xcrun: under, timeout: 10).list() else { return XCTFail() }
    }

    func testMissingTool() {
        XCTAssertEqual(DeviceInventory(xcrun: folder.appendingPathComponent("none"), timeout: 5).list(), .toolUnavailable)
    }

    func testTheJSONFolderIsPrivateAndRemoved() throws {
        let seen = folder.appendingPathComponent("seen")
        let tool = try xcrun(writing: "[]", before: """
        for a in "$@"; do p="$a"; done; d=$(dirname "$p"); stat -f %Lp "$d" > "\(seen.path)"; echo "$d" >> "\(seen.path)"
        """)
        _ = DeviceInventory(xcrun: tool, timeout: 5).list()
        let lines = try String(contentsOf: seen, encoding: .utf8).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "700")
        XCTAssertFalse(FileManager.default.fileExists(atPath: lines[1]))
    }

    // MARK: JSONShape

    func testIdentifierKeysAreHidden() {
        let shape = JSONShape(json: Data(#"{"devices":{"00008110001A2B3C":{"a":1},"5F1C2D3E-1111-2222-3333-444455556666":{"b":true},"ZQ81":{"c":null}}}"#.utf8))!
        let text = shape.lines.joined(separator: "\n")
        XCTAssertFalse(text.contains("00008110"))
        XCTAssertFalse(text.contains("5F1C2D3E"))
        XCTAssertTrue(text.contains(".devices.<key>.a: number"))
        XCTAssertTrue(text.contains(".devices.<key>.b: bool"))
        XCTAssertTrue(text.contains(".devices.<key>.c: null"))
        XCTAssertFalse(text.contains("ZQ81"))
    }

    func testOnlyFieldLikeKeysAreKept() {
        let keys = ["Rey's iPhone", "rey@example.com", "reys-mac.local", "XK7Q2P9ZRT", "R2D2", "iPhone 18 Pro", "café", "a b",
                    "ip_192_168_1_5", String(repeating: "a", count: 41)]
        let doc = "{" + keys.enumerated().map { "\"\($1)\":\($0)" }.joined(separator: ",") + "}"
        let text = JSONShape(json: Data(doc.utf8))!.lines.joined(separator: "\n")
        for k in keys { XCTAssertFalse(text.contains(k), k) }
        XCTAssertEqual(JSONShape(json: Data(doc.utf8))!.lines, [".: object", ".<key>: number"])
        let fields = JSONShape(json: Data(#"{"jsonVersion":1,"deviceProperties":{},"udid":"x","ipv4":"y","osVersionNumber":"z"}"#.utf8))!
        XCTAssertEqual(fields.lines, [".: object", ".deviceProperties: object", ".ipv4: string", ".jsonVersion: number",
                                      ".osVersionNumber: string", ".udid: string"])
    }

    func testAChildHoldingTheOutputDoesNotHoldTheCaller() throws {
        // The program exits at once; a child it leaves behind keeps stdout open for 20 seconds.
        let p = try program("sleep 20 & printf partial; exit 0")
        let start = Date()
        XCTAssertEqual(BoundedProcess(executable: p, arguments: [], timeout: 10).run(), .outputIncomplete(status: 0))
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
    }

    func testArrayElementsMerge() {
        let shape = JSONShape(json: Data(#"[{"a":1},{"a":"x","b":null}]"#.utf8))!
        XCTAssertEqual(shape.lines, [".: array [2]", "[]: object", "[].a: mixed", "[].b: null"])
    }

    func testDepthIsBounded() {
        let deep = String(repeating: "[", count: 100) + String(repeating: "]", count: 100)
        XCTAssertTrue(JSONShape(json: Data(deep.utf8))!.lines.contains { $0.hasSuffix("too deep") })
    }
}
