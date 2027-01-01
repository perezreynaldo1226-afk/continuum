import Foundation
import XCTest
@testable import ContinuumPackage

final class ResourceSealTests: XCTestCase {
    /// Apple-signed iPhone app bundles in Xcode: our seal of each is Apple's CodeResources byte for byte.
    func testApplesSealsRebuildByteForByte() throws {
        let developer = "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/Library/"
        let agents = (["Xcode/Agents/XCPreviewAgent.app", "Frameworks/XCTest.framework", "Frameworks/XCUIAutomation.framework",
                       "Frameworks/StoreKitTest.framework", "Frameworks/Testing.framework"].map { URL(fileURLWithPath: developer + $0) }
                      + [URL(fileURLWithPath: "/Applications/Xcode.app/Contents/Developer/Platforms/iPhoneSimulator.platform/Developer/Library/Xcode/Agents/XCPreviewAgent.app")])
            .filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent("_CodeSignature/CodeResources").path) }
        guard !agents.isEmpty else { throw XCTSkip("no Xcode iPhone app bundle to compare with") }
        for app in agents {
            let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: app.appendingPathComponent("Info.plist")), format: nil) as! [String: Any]
            let ours = try ResourceSeal.build(bundle: app, executable: info["CFBundleExecutable"] as! String)
            XCTAssertEqual(String(decoding: ours, as: UTF8.self),
                           String(decoding: try Data(contentsOf: app.appendingPathComponent("_CodeSignature/CodeResources")), as: UTF8.self), app.path)
        }
    }

    func testWhatIsSealedAndHow() throws {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("seal-\(UUID().uuidString).app")
        defer { try? FileManager.default.removeItem(at: app) }
        let manager = FileManager.default
        for folder in ["en.lproj", "Frameworks/F.framework", "_CodeSignature"] {
            try manager.createDirectory(at: app.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for (name, text) in ["Info.plist": "i", "App": "program", "asset.png": "png", "en.lproj/Localizable.strings": "s",
                             "en.lproj/locversion.plist": "v", ".DS_Store": "d", "Frameworks/F.framework/F": "f", "_CodeSignature/CodeResources": "old"] {
            try Data(text.utf8).write(to: app.appendingPathComponent(name))
        }
        let seal = try ResourceSeal.build(bundle: app, executable: "App",
                                          nested: ["Frameworks/F.framework": .init(cdhash: Data(count: 20), requirement: "cdhash H\"00\"")])
        let root = try PropertyListSerialization.propertyList(from: seal, format: nil) as! [String: [String: Any]]
        XCTAssertEqual(Set(root["files"]!.keys), ["Info.plist", "asset.png", "en.lproj/Localizable.strings", ".DS_Store"])
        XCTAssertEqual(Set(root["files2"]!.keys), ["asset.png", "en.lproj/Localizable.strings", "Frameworks/F.framework"])
        XCTAssertEqual((root["files2"]!["en.lproj/Localizable.strings"] as? [String: Any])?["optional"] as? Bool, true)
        XCTAssertNotNil((root["files2"]!["Frameworks/F.framework"] as? [String: Any])?["cdhash"])
        try manager.createSymbolicLink(at: app.appendingPathComponent("link"), withDestinationURL: app.appendingPathComponent("asset.png"))
        XCTAssertThrowsError(try ResourceSeal.build(bundle: app, executable: "App"))
    }
}
