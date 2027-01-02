import ContainerEngine
import ContinuumCore
import ContinuumLifecycle
import ContinuumPackage
import CryptoKit
import Foundation
import SigningEngine
import XCTest

final class SigningEngineBundleAdapterTests: XCTestCase {
    private func makePlist(_ values: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
    }

    private func makeMinimalMachO() -> Data {
        var data = Data()
        for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 2, 0, 0, 0, 0] {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 {
                let mask = UInt32(bitPattern: -Int32(crc & 1))
                crc = (crc >> 1) ^ (0xEDB8_8320 & mask)
            }
        }
        return ~crc
    }

    private func makeStoredZip(_ entries: [(name: String, data: Data, mode: UInt32)]) -> Data {
        var out = Data()
        var directory = Data()
        func u16(_ v: Int, _ d: inout Data) {
            d.append(UInt8(v & 0xFF))
            d.append(UInt8((v >> 8) & 0xFF))
        }
        func u32(_ v: UInt32, _ d: inout Data) {
            for s in [0, 8, 16, 24] {
                d.append(UInt8((v >> UInt32(s)) & 0xFF))
            }
        }
        for entry in entries {
            let name = Data(entry.name.utf8)
            let crc = crc32(entry.data)
            let offset = UInt32(out.count)
            u32(0x0403_4B50, &out); u16(20, &out); u16(0, &out); u16(0, &out); u32(0, &out)
            u32(crc, &out); u32(UInt32(entry.data.count), &out); u32(UInt32(entry.data.count), &out)
            u16(name.count, &out); u16(0, &out); out.append(name); out.append(entry.data)

            u32(0x0201_4B50, &directory); u16(0x031E, &directory); u16(20, &directory); u16(0, &directory); u16(0, &directory)
            u32(0, &directory); u32(crc, &directory); u32(UInt32(entry.data.count), &directory); u32(UInt32(entry.data.count), &directory)
            u16(name.count, &directory); u16(0, &directory); u16(0, &directory); u16(0, &directory); u16(0, &directory)
            u32(entry.mode << 16, &directory); u32(offset, &directory); directory.append(name)
        }
        let start = UInt32(out.count)
        out.append(directory)
        u32(0x0605_4B50, &out); u16(0, &out); u16(0, &out); u16(entries.count, &out); u16(entries.count, &out)
        u32(UInt32(directory.count), &out); u32(start, &out); u16(0, &out)
        return out
    }

    private func makeSyntheticIPA(in dir: URL) throws -> URL {
        let info = try makePlist([
            "CFBundleIdentifier": "com.continuum.sentinel",
            "CFBundleExecutable": "Sentinel",
            "CFBundleShortVersionString": "1.0",
            "MinimumOSVersion": "16.0",
        ])
        let zip = makeStoredZip([
            ("Payload/Sentinel.app/Info.plist", info, 0o100644),
            ("Payload/Sentinel.app/Sentinel", makeMinimalMachO(), 0o100755),
        ])
        let url = dir.appendingPathComponent("sentinel.ipa")
        try zip.write(to: url)
        return url
    }

    func testRejectsMissingProfileMetadataBeforeSigning() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("adapter-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ipaURL = try makeSyntheticIPA(in: dir)
        let data = try Data(contentsOf: ipaURL)
        let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let identity = SigningIdentityRef(
            team: "TEAM000001",
            certificateSerial: "SERIAL01",
            expiresAt: Date().addingTimeInterval(86_400),
            keyReference: "key-ref"
        )
        let plan = InstallPlan(
            id: UUID(),
            app: UUID(),
            source: PackageDigest(size: data.count, sha256: hex),
            device: DeviceRecord.ID("device-1"),
            mode: .native,
            identity: identity,
            parts: [
                PlannedPart(
                    path: "",
                    originalIdentifier: "com.continuum.sentinel",
                    installedIdentifier: "com.continuum.sentinel.TEAM000001",
                    profile: nil
                )
            ],
            replacesExisting: false,
            transport: .usb
        )

        let adapter = SigningEngineBundleAdapter(
            workingDirectory: dir.appendingPathComponent("work", isDirectory: true),
            keyProvider: { _ in
                BundleSigner.Key(certificates: [Data([0x30, 0x00])], certificateName: "Test", team: "TEAM000001") { _ in
                    Data()
                }
            },
            profileProvider: { _ in
                throw EngineError(.signing, .profile, "unexpected profile decode")
            }
        )

        do {
            _ = try await adapter.sign(plan: plan, sourcePackage: ipaURL, identity: identity, profilesByPath: [:])
            XCTFail("Expected missing profile metadata error")
        } catch let error as EngineError {
            XCTAssertEqual(error.engine, .signing)
            XCTAssertEqual(error.kind, .profile)
        }
    }

    func testRejectsCorruptPackage() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("adapter-corrupt-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let corruptURL = dir.appendingPathComponent("corrupt.ipa")
        try Data("not-a-zip".utf8).write(to: corruptURL)
        let identity = SigningIdentityRef(
            team: "TEAM000001",
            certificateSerial: "SERIAL01",
            expiresAt: Date().addingTimeInterval(86_400),
            keyReference: "key-ref"
        )
        let plan = InstallPlan(
            id: UUID(),
            app: UUID(),
            source: PackageDigest(size: 9, sha256: String(repeating: "0", count: 64)),
            device: DeviceRecord.ID("device-1"),
            mode: .native,
            identity: identity,
            parts: [],
            replacesExisting: false,
            transport: .usb
        )
        let adapter = SigningEngineBundleAdapter(
            workingDirectory: dir.appendingPathComponent("work", isDirectory: true),
            keyProvider: { _ in
                BundleSigner.Key(certificates: [Data([0x30, 0x00])], certificateName: "Test", team: "TEAM000001") { _ in Data() }
            },
            profileProvider: { _ in
                throw EngineError(.signing, .profile, "unexpected profile decode")
            }
        )

        do {
            _ = try await adapter.sign(plan: plan, sourcePackage: corruptURL, identity: identity, profilesByPath: [:])
            XCTFail("Expected invalidPackage error")
        } catch let error as EngineError {
            XCTAssertEqual(error.engine, .container)
            XCTAssertEqual(error.kind, .invalidPackage)
        }
    }
}
