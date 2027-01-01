import ContinuumCore
import XCTest
@testable import SigningEngine

final class SigningEngineTests: XCTestCase {
    func report(_ parts: [(PackageReport.Part.Kind, String, String)]) -> PackageReport {
        PackageReport(digest: PackageDigest(size: 1, sha256: String(repeating: "0", count: 64)), appFolder: "A.app", name: "A",
                      parts: parts.map { .init(kind: $0.0, path: $0.1, identifier: $0.2, executable: "x", version: "1", minimumOS: "16.0",
                                               architectures: ["arm64"], encrypted: false, signed: false, entitlementKeys: []) },
                      notes: [])
    }

    let continuumLike: [(PackageReport.Part.Kind, String, String)] = [
        (.app, "", "com.kdt.livecontainer"),
        (.appExtension, "PlugIns/LiveProcess.appex", "com.kdt.livecontainer.LiveProcess"),
        (.appExtension, "PlugIns/ShareExtension.appex", "com.kdt.livecontainer.ShareExtension"),
        (.framework, "Frameworks/SideStoreApp.framework", "com.SideStore.SideStore"),
    ]

    func testNewPartsFollowTheInstalledScheme() throws {
        let plan = try SigningEngine().plan(report(continuumLike), team: "ABCDE12345", existing: [:])
        XCTAssertEqual(plan.map(\.installedIdentifier), ["com.kdt.livecontainer.ABCDE12345",
                                                         "com.kdt.livecontainer.ABCDE12345.LiveProcess",
                                                         "com.kdt.livecontainer.ABCDE12345.ShareExtension"])
        XCTAssertEqual(plan.map(\.path), ["", "PlugIns/LiveProcess.appex", "PlugIns/ShareExtension.appex"])  // frameworks aren't provisioned
    }

    func testExistingIdentifiersAreKeptSoDataStays() throws {
        let existing = ["com.kdt.livecontainer": "com.kdt.livecontainer.ZZZZZ00000",
                        "com.kdt.livecontainer.LiveProcess": "com.kdt.livecontainer.ZZZZZ00000.LiveProcess"]
        let plan = try SigningEngine().plan(report(continuumLike), team: "ZZZZZ00000", existing: existing)
        XCTAssertEqual(plan.map(\.installedIdentifier), ["com.kdt.livecontainer.ZZZZZ00000",
                                                         "com.kdt.livecontainer.ZZZZZ00000.LiveProcess",
                                                         "com.kdt.livecontainer.ZZZZZ00000.ShareExtension"])
    }

    func testPlansThatCantBeRightAreRefused() {
        let engine = SigningEngine()
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "short", existing: [:]))
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "abcde12345", existing: [:]))
        // An extension not named under its app.
        XCTAssertThrowsError(try engine.plan(report([(.app, "", "a.b"), (.appExtension, "PlugIns/X.appex", "c.d.x")]), team: "ABCDE12345", existing: [:]))
        // An existing identifier outside the app's.
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "ABCDE12345",
                                             existing: ["com.kdt.livecontainer.LiveProcess": "com.other.thing"]))
        // Two parts mapped onto one identifier.
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "ABCDE12345",
                                             existing: ["com.kdt.livecontainer.LiveProcess": "com.kdt.livecontainer.ABCDE12345.ShareExtension"]))
        XCTAssertThrowsError(try engine.plan(report(continuumLike), team: "ABCDE12345",
                                             existing: ["com.kdt.livecontainer": "com.kdt.livecontainer.ABCDE12345.bad..name"]))
    }
}
