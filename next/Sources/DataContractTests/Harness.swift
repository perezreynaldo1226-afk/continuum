// The parts of qualification/phase4/UpdateContractTests.swift at 418dacb9c9dec6667afd6308ca5df4262f7fd30e that the
// backup and export tests use, unchanged except that bundles are named by path instead of by the old five roles.
// It is a program, not XCTest, because its crash tests run it again as a child and kill the child partway.
// Run: DataContractTests <empty work folder>; the XCTest DataEngineTests does this.

import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif
@testable import DataEngine

@main
struct UpdateContractTests {
    enum Failure: Error { case assertion(String) }
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static var work = URL(fileURLWithPath: "/")

    static func require(_ condition: @autoclosure () throws -> Bool, _ name: String) throws {
        guard try condition() else { throw Failure.assertion(name) }
    }
    static func rejects<E: Error & Equatable>(_ expected: E, _ name: String, _ body: () throws -> Void) throws {
        do { try body() } catch let error as E {
            guard error == expected else { throw Failure.assertion("\(name): \(error)") }
            return
        }
        throw Failure.assertion("\(name): accepted")
    }
    static func folder() throws -> URL {
        let url = work.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static let mine = "com.kdt.livecontainer.TEAM123456"
    static func bundles(_ host: String = mine, shared: Bool = false) -> [InstalledBundle] {
        let names = ["", "/Extensions/LaunchAppExtension.appex", "/PlugIns/LiveProcess.appex", "/PlugIns/ShareExtension.appex",
                     "/PlugIns/LiveWidgetExtension.appex"]
        let suffixes = ["", ".LaunchAppExtension", ".LiveProcess", ".ShareExtension", ".LiveWidget"]
        return zip(names, suffixes).map { path, suffix in
            InstalledBundle(path: String(path.dropFirst()), identifier: host + suffix, appGroups: ["group.one"],
                            usesHostProfile: shared && !path.isEmpty)
        }
    }
    static func identity(_ sequence: Int, _ bundles: [InstalledBundle] = bundles(), team: String = "TEAM123456", version: String? = nil, build: String? = nil) -> CopyIdentity {
        .init(sequence: sequence, version: version ?? (sequence == 12 ? "1.2.0" : "1.1.0"), build: build ?? (sequence == 12 ? "120" : "110"), team: team, bundles: bundles)
    }
    static func little(_ value: Int, _ width: Int) -> Data { Data((0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }

    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count == 5, arguments[1] == "restore-child" {
            return try restoreChild(URL(fileURLWithPath: arguments[2], isDirectory: true), action: arguments[3], killAt: Int(arguments[4])!)
        }
        work = URL(fileURLWithPath: arguments[1], isDirectory: true)
        try backups()
        try restores()
        try recoveries()
        try restarts()
        try losses()
        try exports()
        try cleanups()
        print("ALL DATA CONTRACT TESTS PASSED")
    }
}
