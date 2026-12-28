import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

@main
struct UpdateContractTests {
    enum Failure: Error { case assertion(String) }
    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let ios = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 1)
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

    // MARK: Release

    static let host = "com.kdt.livecontainer"
    static func manifestObject(_ change: (inout [String: Any]) -> Void = { _ in }) -> [String: Any] {
        var object: [String: Any] = [
            "schema": 1, "channel": "beta", "sequence": 12, "version": "1.2.0", "build": "120", "variant": "primary",
            "minimumOS": "15.0", "expiresAt": now.addingTimeInterval(86_400).timeIntervalSinceReferenceDate,
            "sources": ["livecontainer": String(repeating: "a", count: 40)],
            "artifact": ["size": 1, "sha256": String(repeating: "0", count: 64)],
            "bundles": [
                ["role": "host", "path": "", "identifier": host],
                ["role": "liveProcess", "path": "PlugIns/LiveProcess.appex", "identifier": host + ".LiveProcess"],
                ["role": "share", "path": "PlugIns/ShareExtension.appex", "identifier": host + ".ShareExtension"],
                ["role": "launchApp", "path": "Extensions/LaunchAppExtension.appex", "identifier": host + ".LaunchAppExtension"],
                ["role": "widget", "path": "PlugIns/LiveWidgetExtension.appex", "identifier": host + ".LiveWidget"]
            ]
        ]
        change(&object)
        return object
    }
    static let publisher = Curve25519.Signing.PrivateKey()
    static let owner = Curve25519.Signing.PrivateKey()
    static let root = UpdateRoot(keys: ["root": owner.publicKey.rawRepresentation])
    static var keys: PublisherKeys!
    static var trust: UpdateTrust { UpdateTrust(publishers: keys, channel: "beta") }

    static func listed(_ id: String, _ key: Curve25519.Signing.PrivateKey, channels: [String] = ["beta"],
                       from: TimeInterval = -60, until: TimeInterval = 60) -> [String: Any] {
        ["id": id, "publicKey": key.publicKey.rawRepresentation.base64EncodedString(), "channels": channels,
         "validFrom": now.addingTimeInterval(from).timeIntervalSinceReferenceDate,
         "validUntil": now.addingTimeInterval(until).timeIntervalSinceReferenceDate]
    }
    static func list(_ keys: [[String: Any]], epoch: Int = 1, floor: Int = 0, expires: TimeInterval = 60, schema: Int = 1) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "schema": schema, "epoch": epoch, "releaseFloor": floor, "keys": keys,
            "expiresAt": now.addingTimeInterval(expires).timeIntervalSinceReferenceDate
        ], options: .sortedKeys)
    }
    static func rooted(_ payload: Data, key: Curve25519.Signing.PrivateKey = owner, id: String = "root") throws -> Data {
        try signed(payload, key: key, id: id, context: UpdateRoot.context)
    }

    static func keyLists() throws {
        let next = Curve25519.Signing.PrivateKey(), payload = try JSONSerialization.data(withJSONObject: manifestObject())
        func verify(_ data: Data, after: AcceptedKeys? = nil, at time: Date = now) throws -> PublisherKeys {
            try root.verify(data, accepted: after, now: time)
        }
        func publish(_ keys: PublisherKeys, _ key: Curve25519.Signing.PrivateKey, _ id: String, at time: Date = now) throws -> VerifiedRelease {
            try UpdateTrust(publishers: keys, channel: "beta").verify(signed(payload, key: key, id: id), accepted: nil, os: ios, now: time)
        }

        // Rotation: old key, both for a while, then only the new one.
        let first = try verify(rooted(list([listed("a", publisher)])))
        let both = try verify(rooted(list([listed("a", publisher, until: 10), listed("b", next)], epoch: 2)), after: first.accepted)
        let last = try verify(rooted(list([listed("b", next)], epoch: 3)), after: both.accepted)
        _ = try publish(first, publisher, "a")
        _ = try publish(both, publisher, "a")
        _ = try publish(both, next, "b")
        _ = try publish(last, next, "b")
        try rejects(UpdateReleaseError.unknownKey, "key not announced yet") { _ = try publish(first, next, "b") }
        try rejects(UpdateReleaseError.unknownKey, "revoked key") { _ = try publish(last, publisher, "a") }
        try rejects(UpdateReleaseError.badSignature, "revoked key under the new name") { _ = try publish(last, publisher, "b") }
        try rejects(UpdateReleaseError.keyNotValid, "overlap is over") { _ = try publish(both, publisher, "a", at: now.addingTimeInterval(10)) }
        try rejects(UpdateReleaseError.rollback, "older list brings a revoked key back") {
            _ = try verify(rooted(list([listed("a", publisher)])), after: last.accepted)
        }
        try rejects(UpdateReleaseError.conflictingRelease, "same epoch, other keys") {
            _ = try verify(rooted(list([listed("a", publisher)], epoch: 3)), after: last.accepted)
        }
        _ = try verify(rooted(list([listed("b", next)], epoch: 3)), after: last.accepted)
        let stopped = try verify(rooted(list([], epoch: 4)), after: last.accepted)
        try rejects(UpdateReleaseError.unknownKey, "all keys revoked") { _ = try publish(stopped, next, "b") }

        // Only the root can change the list.
        let mine = try list([listed("a", next)], epoch: 9)
        try rejects(UpdateReleaseError.unknownKey, "list signed by a release key") { _ = try verify(rooted(mine, key: publisher, id: "a")) }
        try rejects(UpdateReleaseError.badSignature, "release key posing as the root") { _ = try verify(rooted(mine, key: publisher)) }
        try rejects(UpdateReleaseError.badSignature, "root signature made for a release") { _ = try verify(signed(mine, key: owner, id: "root")) }
        try rejects(UpdateReleaseError.malformed, "unsigned list") { _ = try verify(mine) }
        try rejects(UpdateReleaseError.unknownKey, "no root left") { _ = try UpdateRoot(keys: [:]).verify(rooted(mine), accepted: nil, now: now) }
        try rejects(UpdateReleaseError.unknownKey, "root does not sign releases") { _ = try publish(first, owner, "root") }

        try rejects(UpdateReleaseError.keysExpired, "expired list") { _ = try verify(rooted(list([listed("a", publisher)], expires: 0))) }
        try rejects(UpdateReleaseError.keysExpired, "list expires later") { _ = try publish(first, publisher, "a", at: now.addingTimeInterval(60)) }
        for (name, key) in [("other channel", listed("a", publisher, channels: ["stable"])), ("not valid yet", listed("a", publisher, from: 1))] {
            try rejects(UpdateReleaseError.keyNotValid, name) { _ = try publish(verify(rooted(list([key]))), publisher, "a") }
        }
        try rejects(UpdateReleaseError.unsupportedSchema, "newer list") { _ = try verify(rooted(list([], schema: 2))) }
        try rejects(UpdateReleaseError.tooLarge, "large list") { _ = try verify(Data(repeating: 0x20, count: UpdateRoot.maxBytes + 1)) }
        let many = (0..<9).map { listed("\($0)", Curve25519.Signing.PrivateKey()) }
        var short = listed("a", publisher)
        short["publicKey"] = Data([1]).base64EncodedString()
        let bad: [(String, Data)] = [
            ("epoch", try list([], epoch: 0)), ("epoch", try list([], floor: -1)), ("too many keys", try list(many)),
            ("repeated key name", try list([listed("a", publisher), listed("a", next)])),
            ("repeated key", try list([listed("a", publisher), listed("b", publisher)])),
            ("key", try list([short])), ("key", try list([listed("", publisher)])), ("key", try list([listed("a", publisher, channels: [])])),
            ("key dates", try list([listed("a", publisher, from: 60)])), ("root used as a release key", try list([listed("a", owner)]))
        ]
        for (what, data) in bad { try rejects(UpdateReleaseError.invalid(what), what) { _ = try verify(rooted(data)) } }
        let floor = try verify(rooted(list([listed("a", publisher)], floor: 13)))
        try rejects(UpdateReleaseError.rollback, "below the floor") { _ = try publish(floor, publisher, "a") }

        // The journal keeps the newest list across restarts.
        let place = try folder(), value = try plan()
        do {
            let journal = try UpdateJournal(folder: place)
            try rejects(UpdateJournalError.publisherNotAllowed, "no key list yet") { try journal.begin(value, confirmed: [], backup: backup) }
            try journal.adopt(first)
            try journal.begin(value, confirmed: [], backup: backup)
            try journal.stage { _ in }
            try journal.adopt(last)
        }
        let journal = try UpdateJournal(folder: place)
        var asked = false
        try rejects(UpdateJournalError.publisherNotAllowed, "revoked while preparing") { try journal.install(boot: "one") { _ in asked = true; return true } }
        try require(!asked && journal.next == .install, "installer not asked")
        try rejects(UpdateReleaseError.rollback, "older list after a restart") { try journal.adopt(first) }
        try journal.abandon()
        try rejects(UpdateJournalError.publisherNotAllowed, "revoked release") { try journal.begin(value, confirmed: [], backup: backup) }

        // A stolen key used the highest number. Its revocation frees the numbers again.
        let stolen = try UpdateJournal(folder: folder())
        try stolen.adopt(first)
        let huge = try plan(UpdateTrust(publishers: first, channel: "beta").verify(
            signed(JSONSerialization.data(withJSONObject: manifestObject { $0["sequence"] = Int.max }), id: "a"), accepted: nil, os: ios, now: now))
        try stolen.begin(huge, confirmed: [], backup: backup)
        try stolen.abandon()
        let fixed = try plan(publish(both, next, "b"))
        try stolen.adopt(both)
        try rejects(UpdateJournalError.staleRelease, "key still trusted") { try stolen.begin(fixed, confirmed: [], backup: backup) }
        try stolen.adopt(last)
        try stolen.begin(fixed, confirmed: [], backup: backup)
        try require(stolen.accepted?.sequence == 12, "updates continue after a revocation")

        // The same release signed again by the new key is still the same release.
        let again = try UpdateJournal(folder: folder())
        try again.adopt(both)
        try again.begin(plan(publish(both, publisher, "a")), confirmed: [], backup: backup)
        try again.abandon()
        try again.begin(plan(publish(both, next, "b")), confirmed: [], backup: backup)
        // A higher floor also stops a prepared update.
        try again.stage { _ in }
        try again.adopt(verify(rooted(list([listed("b", next)], epoch: 5, floor: 13))))
        try rejects(UpdateJournalError.publisherNotAllowed, "floor raised while preparing") { try again.install(boot: "one") { _ in true } }
        print("PASS: publisher keys")
    }

    static func signed(_ payload: Data, key: Curve25519.Signing.PrivateKey = publisher, id: String = "2027",
                       context: Data = UpdateTrust.context) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "keyID": id, "payload": payload.base64EncodedString(),
            "signature": key.signature(for: context + payload).base64EncodedString()
        ])
    }
    static func release(accepted: AcceptedRelease? = nil, _ change: (inout [String: Any]) -> Void = { _ in }) throws -> VerifiedRelease {
        let payload = try JSONSerialization.data(withJSONObject: manifestObject(change), options: .sortedKeys)
        return try trust.verify(signed(payload), accepted: accepted, os: ios, now: now)
    }

    static func releases() throws {
        let good = try release()
        try require(good.manifest.sequence == 12 && good.manifest.bundles.count == 5, "valid release")
        let payload = try JSONSerialization.data(withJSONObject: manifestObject(), options: .sortedKeys)
        func verify(_ data: Data, accepted: AcceptedRelease? = nil) throws {
            _ = try trust.verify(data, accepted: accepted, os: ios, now: now)
        }
        let other = Curve25519.Signing.PrivateKey()
        try rejects(UpdateReleaseError.unknownKey, "unknown key") { try verify(signed(payload, key: other, id: "2028")) }
        try rejects(UpdateReleaseError.badSignature, "wrong key") { try verify(signed(payload, key: other)) }
        try rejects(UpdateReleaseError.badSignature, "signature for another purpose") { try verify(signed(payload, context: Data())) }
        var changed = payload
        changed[changed.count / 2] ^= 1
        let swapped = try JSONSerialization.data(withJSONObject: [
            "keyID": "2027", "payload": changed.base64EncodedString(),
            "signature": publisher.signature(for: UpdateTrust.context + payload).base64EncodedString()
        ])
        try rejects(UpdateReleaseError.badSignature, "changed payload") { try verify(swapped) }
        try rejects(UpdateReleaseError.malformed, "not a release") { try verify(Data("{}".utf8)) }
        try rejects(UpdateReleaseError.malformed, "signed nonsense") { try verify(signed(Data("[]".utf8))) }
        try rejects(UpdateReleaseError.tooLarge, "too large") { try verify(Data(repeating: 0x20, count: UpdateTrust.maxBytes + 1)) }

        func same(_ error: UpdateReleaseError, _ name: String, _ change: (inout [String: Any]) -> Void) throws {
            try rejects(error, name) { _ = try release(change) }
        }
        try same(.unsupportedSchema, "newer schema") { $0["schema"] = 2 }
        try same(.wrongChannel, "channel") { $0["channel"] = "nightly" }
        try same(.expired, "expired") { $0["expiresAt"] = now.timeIntervalSinceReferenceDate }
        try same(.unsupportedOS, "newer iOS") { $0["minimumOS"] = "27.3.2" }
        _ = try release { $0["minimumOS"] = "27.3.1" }
        try rejects(UpdateReleaseError.rollback, "older release") { _ = try release(accepted: .init(sequence: 13, digest: "x", publisher: "x")) }
        try rejects(UpdateReleaseError.conflictingRelease, "same number, other content") { _ = try release(accepted: .init(sequence: 12, digest: "x", publisher: "x")) }
        _ = try release(accepted: good.accepted)
        _ = try release(accepted: .init(sequence: 11, digest: "x", publisher: "x"))

        func bundle(_ index: Int, _ key: String, _ value: String) -> (inout [String: Any]) -> Void {
            { object in
                var bundles = object["bundles"] as! [[String: Any]]
                bundles[index][key] = value
                object["bundles"] = bundles
            }
        }
        func drop(_ role: String) -> (inout [String: Any]) -> Void {
            { $0["bundles"] = ($0["bundles"] as! [[String: Any]]).filter { $0["role"] as! String != role } }
        }
        for (what, change) in [
            ("sequence", { $0["sequence"] = 0 }), ("version", { $0["version"] = "1..2" }), ("version", { $0["build"] = "1\u{660}" }),
            ("minimum OS", { $0["minimumOS"] = "" }), ("sources", { $0["sources"] = ["x": "main"] }), ("sources", { $0["sources"] = [:] }),
            ("artifact", { $0["artifact"] = ["size": 0, "sha256": String(repeating: "0", count: 64)] }),
            ("artifact", { $0["artifact"] = ["size": 1, "sha256": String(repeating: "A", count: 64)] }),
            ("repeated role", bundle(2, "role", "widget")), ("repeated path", bundle(2, "path", "PlugIns/LIVEPROCESS.appex")),
            ("repeated identifier", bundle(2, "identifier", host + ".liveprocess")), ("host", drop("host")), ("host", bundle(0, "path", "PlugIns/A.appex")),
            ("extension identifier", bundle(2, "identifier", "com.other.Share")), ("identifier", bundle(2, "identifier", host + "..Share")),
            ("extension path", bundle(2, "path", "PlugIns/../A.appex")), ("extension path", bundle(2, "path", "PlugIns/a:b.appex")),
            ("extension path", bundle(2, "path", "Frameworks/A.appex")), ("LiveProcess is missing", drop("liveProcess")),
            ("extra copy with extensions", { $0["variant"] = "secondary" })
        ] as [(String, (inout [String: Any]) -> Void)] {
            try same(.invalid(what), what, change)
        }
        print("PASS: signed release")
    }

    // MARK: Package

    struct Entry {
        var name: String
        var data = Data("x".utf8)
        var mode = 0o100644
        var flags = 0
        var method = 0
        var localName: String?
        var extra = Data()
        var declared: Int?
        var bytes: [UInt8]?
    }
    static func little(_ value: Int, _ width: Int) -> Data { Data((0..<width).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }) }
    static func joined(_ parts: [Data]) -> Data { parts.reduce(Data(), +) }
    static func zip(_ entries: [Entry], gap: Data = Data(), comment: Data = Data(), trailer: Bool = true) -> Data {
        var file = Data(), directory = Data()
        for entry in entries {
            let name = Data(entry.bytes ?? Array(entry.name.utf8)), local = entry.localName.map { Data($0.utf8) } ?? name
            let size = entry.declared ?? entry.data.count, streamed = entry.flags & 8 != 0
            let values: Data = joined([little(7, 4), little(entry.data.count, 4), little(size, 4)])
            let head: Data = joined([little(entry.flags, 2), little(entry.method, 2), little(0, 4)])
            directory += joined([little(0x0201_4B50, 4), little(3 << 8 | 20, 2), little(20, 2), head, values,
                                 little(name.count, 2), little(entry.extra.count, 2), little(0, 6),
                                 little(entry.mode << 16, 4), little(file.count, 4), name, entry.extra])
            file += joined([little(0x0403_4B50, 4), little(20, 2), head, streamed ? little(0, 12) : values,
                            little(local.count, 2), little(0, 2), local, entry.data])
            if streamed { file += (trailer ? little(0x0807_4B50, 4) : Data()) + values }
        }
        file += gap
        return joined([file, directory, little(0x0605_4B50, 4), little(0, 4), little(entries.count, 2), little(entries.count, 2),
                       little(directory.count, 4), little(file.count, 4), little(comment.count, 2), comment])
    }
    static let app = "Payload/LiveContainer.app/"
    static let layout = ["Info.plist", "Frameworks/SideStoreApp.framework/Info.plist", "PlugIns/LiveProcess.appex/Info.plist",
                         "PlugIns/ShareExtension.appex/Info.plist", "Extensions/LaunchAppExtension.appex/Info.plist",
                         "PlugIns/LiveWidgetExtension.appex/Info.plist"].map { Entry(name: app + $0) }

    static func inspect(_ data: Data, claimed: Data? = nil, file: URL? = nil, _ change: (inout [String: Any]) -> Void = { _ in }) throws -> (UpdatePackage, UpdateManifest) {
        let url = try file ?? folder().appendingPathComponent("a.ipa")
        if file == nil { try data.write(to: url) }
        let value = try release {
            $0["artifact"] = ["size": (claimed ?? data).count, "sha256": updateHex(SHA256.hash(data: claimed ?? data))]
            change(&$0)
        }
        return (try UpdatePackage.inspect(url, release: value), value.manifest)
    }
    static func info(_ path: String) -> UpdatePackage.BundleInfo {
        let bundle = (manifestObject()["bundles"] as! [[String: Any]]).first {
            let folder = $0["path"] as! String
            return path == (folder.isEmpty ? "Info.plist" : folder + "/Info.plist")
        }!
        return .init(identifier: bundle["identifier"] as! String, version: path == "Info.plist" ? "1.2.0" : "0.1", build: "120")
    }

    static func wrong(_ what: String, _ entries: [Entry], info read: @escaping (String) -> UpdatePackage.BundleInfo = { info($0) }) throws {
        try rejects(UpdatePackageError.wrongLayout(what), what) {
            let (package, manifest) = try inspect(zip(entries))
            try package.checkLayout(manifest, info: read)
        }
    }

    static func packages(real: [String]) throws {
        let (good, manifest) = try inspect(zip(layout))
        try good.checkLayout(manifest) { info($0) }
        for path in real {
            let url = URL(fileURLWithPath: path), data = try Data(contentsOf: url)
            let (package, manifest) = try inspect(data, file: url)
            try package.checkLayout(manifest) { info($0) }
            print("PASS: archive made by \(url.deletingPathExtension().lastPathComponent)")
        }
        for trailer in [true, false] {
            var streamed = layout
            for index in streamed.indices { streamed[index].flags = 8 }
            _ = try inspect(zip(streamed, trailer: trailer))
        }

        let data = zip(layout)
        var changed = data
        changed[40] ^= 1
        try rejects(UpdatePackageError.wrongHash, "changed file") { _ = try inspect(changed, claimed: data) }
        try rejects(UpdatePackageError.wrongSize, "longer file") { _ = try inspect(data + Data([0]), claimed: data) }
        let place = try folder(), file = place.appendingPathComponent("a.ipa"), link = place.appendingPathComponent("b.ipa")
        try data.write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        try rejects(UpdatePackageError.unreadable, "link") { _ = try inspect(data, file: link) }
        try FileManager.default.removeItem(at: link)
        try FileManager.default.linkItem(at: file, to: link)
        try rejects(UpdatePackageError.notRegularFile, "second name for the file") { _ = try inspect(data, file: file) }
        try FileManager.default.removeItem(at: file)
        try require(mkfifo(file.path, 0o600) == 0, "pipe created")
        try rejects(UpdatePackageError.notRegularFile, "pipe") { _ = try inspect(data, file: file) }

        func unsafe(_ what: String, _ entry: Entry) throws {
            try rejects(UpdatePackageError.unsafeEntry(what), entry.name) { _ = try inspect(zip(layout + [entry])) }
        }
        for name in ["../evil", "/evil", app + "../../evil", app + "a/./b", app + "a//b", app + "a\\b", app + "a\nb", app + "a:b"] {
            try unsafe("path", Entry(name: name))
        }
        try unsafe("path", Entry(name: app + "a\0b"))
        try unsafe("name", Entry(name: "not UTF-8", bytes: Array(app.utf8) + [0xFF]))
        try unsafe("repeated path", Entry(name: app + "Info.plist"))
        try unsafe("repeated path", Entry(name: app + "INFO.PLIST"))
        try rejects(UpdatePackageError.unsafeEntry("repeated path"), "accent forms") {
            _ = try inspect(zip(layout + [Entry(name: app + "\u{E9}"), Entry(name: app + "e\u{301}")]))
        }
        try unsafe("file used as a folder", Entry(name: app + "Info.plist/x"))
        try unsafe("file type", Entry(name: app + "link", mode: 0o120777))
        try unsafe("file type", Entry(name: app + "setuid", mode: 0o104755))
        try unsafe("file type", Entry(name: app + "folder", mode: 0o040755))

        func malformed(_ what: String, _ data: Data) throws {
            try rejects(UpdatePackageError.malformedArchive(what), what) { _ = try inspect(data) }
        }
        func with(_ entry: Entry) -> Data { zip(layout + [entry]) }
        try malformed("too short", Data([1]))
        try malformed("end record", Data(repeating: 0, count: 100))
        try malformed("end record", zip(layout, comment: Data("hidden".utf8)))
        try malformed("end record", data.dropLast(2) + little(5, 2))
        try malformed("entry count", zip([]))
        try malformed("entry flags", with(Entry(name: app + "locked", flags: 1)))
        try malformed("compression", with(Entry(name: app + "lzma", method: 14)))
        try malformed("compression", with(Entry(name: app + "size", declared: 5)))
        try malformed("expanded size", zip(layout + [Entry(name: app + "bomb1", method: 8, declared: 0xFFFF_FFFE), Entry(name: app + "bomb2", method: 8, declared: 0xFFFF_FFFE)]))
        try malformed("extra field", with(Entry(name: app + "name", extra: little(0x7075, 2) + little(0, 2))))
        try malformed("extra field", with(Entry(name: app + "wide", extra: little(1, 2) + little(0, 2))))
        try malformed("extra field", with(Entry(name: app + "long", extra: little(9, 2) + little(8, 2))))
        try malformed("folder with data", with(Entry(name: app + "folder/", mode: 0o040755)))
        try malformed("local header", with(Entry(name: app + "shown", localName: app + "other")))
        try malformed("unused bytes", zip(layout, gap: Data("hidden".utf8)))
        try malformed("directory bounds", Data("hidden".utf8) + data)
        var overlap = data
        // The second entry points at the first one's data.
        let mark = little(0x0201_4B50, 4)
        let first = data.range(of: mark)!
        let second = data.range(of: mark, in: first.upperBound..<data.count)!.lowerBound
        overlap.replaceSubrange((second + 42)..<(second + 46), with: little(0, 4))
        try malformed("entry position", overlap)

        try wrong("outside Payload", layout + [Entry(name: "readme")])
        try wrong("one app expected", layout + [Entry(name: "Payload/Other.app/Info.plist")])
        try wrong("one app expected", layout + [Entry(name: "Payload/readme")])
        try wrong("unlisted extension", layout + [Entry(name: app + "PlugIns/Extra.appex/Info.plist")])
        try wrong("unlisted extension", layout + [Entry(name: app + "Frameworks/A.framework/PlugIns/Extra.APPEX/x")])
        try wrong("unlisted extension", layout + [Entry(name: app + "Watch/Watch.app/Info.plist")])
        try wrong("missing bundle", layout.filter { !$0.name.contains("LiveProcess") })
        try wrong("signing store", layout.filter { !$0.name.contains("SideStoreApp") })
        try wrong("bundle identifier", layout) { path in
            path.contains("Share") ? .init(identifier: "com.other", version: "1.2.0", build: "120") : info(path)
        }
        try wrong("version", layout) { path in path == "Info.plist" ? .init(identifier: host, version: "1.1.0", build: "120") : info(path) }
        // An extra copy must not bring a signing store.
        try rejects(UpdatePackageError.wrongLayout("signing store"), "store in an extra copy") {
            let (package, manifest) = try inspect(zip(Array(layout.prefix(2)))) {
                $0["variant"] = "secondary"
                $0["bundles"] = Array(($0["bundles"] as! [[String: Any]]).prefix(1))
            }
            try package.checkLayout(manifest) { info($0) }
        }
        print("PASS: package")
    }

    // MARK: Plan

    static let mine = "com.kdt.livecontainer.TEAM123456"
    static func bundles(_ host: String = mine, shared: Bool = false) -> [InstalledBundle] {
        let names: [(String, UpdateRole)] = [("", .host), (".LaunchAppExtension", .launchApp), (".LiveProcess", .liveProcess),
                                             (".ShareExtension", .share), (".LiveWidget", .widget)]
        return names.map { name, role in
            InstalledBundle(role: role, identifier: host + name, appGroups: ["group.one"], usesHostProfile: shared && role != .host)
        }
    }
    static func copy(_ bundles: [InstalledBundle] = bundles(), variant: UpdateVariant = .primary, sequence: Int = 11, others: Set<String> = []) -> InstalledCopy {
        .init(variant: variant, team: "TEAM123456", certificateSerial: "0A", sequence: sequence, bundles: bundles, otherCopies: others)
    }
    static func signer(team: String = "TEAM123456", serial: String = "0A", key: Bool = true, expires: TimeInterval = 60) -> UpdateSigner {
        .init(team: team, certificateSerial: serial, hasPrivateKey: key, expiresAt: now.addingTimeInterval(expires))
    }
    static func portal(_ identifiers: [String] = bundles().map(\.identifier), remaining: Int? = 0, team: String = "TEAM123456",
                       age: TimeInterval = 1, complete: Bool = true) -> PortalSnapshot {
        .init(team: team, takenAt: now.addingTimeInterval(-age), isComplete: complete, identifiers: identifiers, remaining: remaining)
    }
    static func plan(_ value: VerifiedRelease? = nil, _ installed: InstalledCopy = copy(), _ signing: UpdateSigner = signer(),
                     _ account: PortalSnapshot = portal()) throws -> UpdatePlan {
        try UpdatePlan.make(release: value ?? release(), installed: installed, signer: signing, portal: account, now: now)
    }

    static func plans() throws {
        let ordinary = try plan()
        try require(ordinary.bundles == bundles() && ordinary.registrations.isEmpty && ordinary.confirmations.isEmpty, "same identity with no App IDs left")
        try require(plan(nil, copy(), signer(), portal(bundles().map { $0.identifier.uppercased() }, remaining: nil)).registrations.isEmpty, "identifiers ignore case")

        let shared = try plan(nil, copy(bundles(shared: true)), signer(), portal([mine]))
        try require(shared.bundles == bundles(shared: true) && shared.registrations.isEmpty, "shared profile stays shared")

        let oldLayout = bundles().filter { $0.role != .widget }
        let added = try plan(nil, copy(oldLayout), signer(), portal(oldLayout.map(\.identifier), remaining: 1))
        try require(added.registrations == [mine + ".LiveWidget"] && added.confirmations == [.adds(.widget), .registers(mine + ".LiveWidget")], "new extension asks first")
        try require(added.bundles.last?.appGroups == ["group.one"] && added.bundles.last?.usesHostProfile == false, "new extension joins the installed identity")

        func withoutWidget(_ object: inout [String: Any]) { object["bundles"] = Array((object["bundles"] as! [[String: Any]]).dropLast()) }
        try require(plan(release(withoutWidget)).confirmations == [.removes(.widget)], "removed extension asks first")
        let expired = try plan(nil, copy(), signer(), portal([mine], remaining: 10))
        try require(expired.registrations.count == 4 && expired.confirmations.count == 4, "missing App IDs are counted from the account")

        func refuses(_ reasons: Set<UpdateRefusal>, _ name: String, _ value: VerifiedRelease? = nil, _ installed: InstalledCopy = copy(),
                     _ signing: UpdateSigner = signer(), _ account: PortalSnapshot = portal()) throws {
            try rejects(UpdateRefusals(reasons: reasons), name) { _ = try plan(value, installed, signing, account) }
        }
        try refuses([.alreadyInstalled], "same release", nil, copy(sequence: 12))
        try refuses([.downgrade], "older release", nil, copy(sequence: 13))
        try refuses([.differentTeam, .portalUnusable], "other team", nil, copy(), signer(team: "OTHER"), portal(team: "OTHER"))
        try refuses([.differentCertificate], "other certificate", nil, copy(), signer(serial: "0B"))
        try refuses([.missingPrivateKey, .certificateExpired], "unusable certificate", nil, copy(), signer(key: false, expires: 0))
        try refuses([.notEnoughAppIDs(needed: 1, remaining: 0)], "no App ID left", nil, copy(oldLayout), signer(), portal(oldLayout.map(\.identifier)))
        try refuses([.capacityUnknown], "unknown App ID count", nil, copy(oldLayout), signer(), portal(oldLayout.map(\.identifier), remaining: nil))
        try refuses([.ambiguousPortal], "repeated account entry", nil, copy(), signer(), portal(bundles().map(\.identifier) + [mine.uppercased()]))
        for (name, account) in [("partial list", portal(complete: false)), ("old list", portal(age: 301)), ("list from the future", portal(age: -1))] {
            try refuses([.portalUnusable], name, nil, copy(), signer(), account)
        }
        try refuses([.incompleteRecord], "no installed app record", nil, copy([]))
        try refuses([.incompleteRecord], "repeated role", nil, copy(bundles() + [bundles()[1]]))

        // Extra copies.
        let second = "com.kdt.livecontainer2.TEAM123456", secondBundle = Array(bundles(second).prefix(1))
        let small = try release {
            $0["variant"] = "secondary"
            $0["bundles"] = Array(($0["bundles"] as! [[String: Any]]).prefix(1))
        }
        try require(plan(small, copy(secondBundle, variant: .secondary, others: [mine]), signer(), portal([mine, second])).bundles == secondBundle, "extra copy keeps its own identity")
        try refuses([.wrongVariant], "main release on an extra copy", nil, copy(variant: .secondary))
        try refuses([.identifierTaken(mine)], "extra copy over the main app", small, copy(Array(bundles().prefix(1)), variant: .secondary, others: [mine.uppercased()]))
        try refuses([.wrongVariant, .removesLiveProcess], "extra copy release on the main app", small)
        print("PASS: update plan")
    }

    // MARK: Journal

    static let backup = BackupReceipt(id: UUID(), verified: true)
    static func evidence(_ sequence: Int, boot: String, team: String = "TEAM123456", _ bundles: [InstalledBundle] = bundles(), ready: Bool = true) -> LaunchEvidence {
        .init(boot: boot, sequence: sequence, version: sequence == 12 ? "1.2.0" : "1.1.0", build: sequence == 12 ? "120" : "110",
              team: team, bundles: bundles, dataReady: ready)
    }
    static func started(_ place: URL, _ value: UpdatePlan? = nil) throws -> UpdateJournal {
        let journal = try UpdateJournal(folder: place), value = try value ?? plan()
        try journal.adopt(keys)
        try journal.begin(value, confirmed: value.confirmations, backup: backup)
        return journal
    }
    static func installing(_ place: URL) throws -> UpdateJournal {
        let journal = try started(place)
        try journal.stage { _ in }
        try journal.install(boot: "one") { _ in true }
        return journal
    }

    static func journals() throws {
        struct Lost: Error {}
        let oldLayout = bundles().filter { $0.role != .widget }
        let adding = try plan(nil, copy(oldLayout), signer(), portal(oldLayout.map(\.identifier), remaining: 1))
        do {
            let journal = try UpdateJournal(folder: folder())
            try journal.adopt(keys)
            try require(journal.next == .none && !journal.mayDeleteBackup, "nothing started")
            try rejects(UpdateJournalError.notConfirmed, "unconfirmed cost") { try journal.begin(adding, confirmed: [], backup: backup) }
            try rejects(UpdateJournalError.backupMissing, "unverified backup") {
                try journal.begin(adding, confirmed: adding.confirmations, backup: .init(id: UUID(), verified: false))
            }
            try rejects(UpdateJournalError.wrongStep, "install before staging") { try journal.install(boot: "one") { _ in true } }
        }

        // App ID: a lost answer is looked up, not asked again.
        do {
            let journal = try started(folder(), adding), widget = mine + ".LiveWidget"
            try rejects(UpdateJournalError.active, "second update") { try journal.begin(adding, confirmed: adding.confirmations, backup: backup) }
            try rejects(UpdateJournalError.wrongStep, "staging without the App ID") { try journal.stage { _ in } }
            var asked = 0
            do { try journal.register(at: now) { _ in asked += 1; throw Lost() } } catch is Lost {}
            try require(journal.next == .checkRegistration(widget), "answer unknown")
            try rejects(UpdateJournalError.wrongStep, "asking again") { try journal.register(at: now) { _ in asked += 1 } }
            try rejects(UpdateJournalError.wrongStep, "leaving it open") { try journal.abandon() }
            for account in [portal([widget], age: 0), portal([widget], team: "OTHER", age: -5), portal([widget], age: -5, complete: false)] {
                try rejects(UpdateJournalError.portalUnusable, "old, foreign or partial list") { try journal.checkRegistration(account) }
            }
            try journal.checkRegistration(portal([widget], age: -5))
            try require(journal.next == .stage && asked == 1, "found in the account")
        }

        // Staging fails: try again at once, no restart.
        do {
            let journal = try started(folder())
            var folders = Set<UUID>()
            do { try journal.stage { folders.insert($0); throw Lost() } } catch is Lost {}
            try require(journal.next == .stage, "failed upload can be repeated")
            try journal.stage { folders.insert($0) }
            try require(journal.next == .install && folders.count == 1, "same private folder")
            try rejects(UpdateJournalError.noBootSession, "unknown boot session") { try journal.install(boot: "") { _ in true } }
            try journal.abandon()
            try require(journal.next == .none && !journal.mayDeleteBackup, "abandoned before installing")
        }

        // Install: neither answer proves anything.
        for answer in [true, false, nil] {
            let journal = try started(folder())
            try journal.stage { _ in }
            var asked = 0
            do {
                try journal.install(boot: "one") { _ in
                    asked += 1
                    guard let answer else { throw Lost() }
                    return answer
                }
            } catch is Lost {}
            let name = "answer \(String(describing: answer))"
            try require(journal.next == .restartAndOpen && !journal.mayDeleteBackup, name)
            try rejects(UpdateJournalError.wrongStep, name + " again") { try journal.install(boot: "one") { _ in asked += 1; return true } }
            try rejects(UpdateJournalError.wrongStep, name + " abandoned") { try journal.abandon() }
            try journal.resolve(evidence(11, boot: "one"))
            try require(journal.next == .restartAndOpen && asked == 1, "old version before a restart proves nothing")
            try journal.resolve(evidence(11, boot: "two"))
            try require(journal.attempt?.phase == .notInstalled && !journal.mayDeleteBackup, "old version after a restart")
            let again = try plan()
            try journal.begin(again, confirmed: [], backup: backup)
            try require(journal.next == .stage, "a new attempt may start")
        }
        do {
            let journal = try installing(folder())
            try journal.resolve(evidence(12, boot: "one", bundles().reversed()))
            try require(journal.attempt?.phase == .updated && journal.mayDeleteBackup, "new version proved itself")
            try rejects(UpdateJournalError.wrongStep, "finished") { try journal.resolve(evidence(11, boot: "two")) }
        }
        let renamed = bundles("com.kdt.livecontainer.OTHER"), separate = bundles().map {
            InstalledBundle(role: $0.role, identifier: $0.identifier, appGroups: ["group.two"], usesHostProfile: false)
        }
        for (name, wrong) in [("other team", evidence(12, boot: "two", team: "OTHER")), ("other identifiers", evidence(12, boot: "two", renamed)),
                              ("other app group", evidence(12, boot: "two", separate)), ("missing extension", evidence(12, boot: "two", bundles().dropLast())),
                              ("data not ready", evidence(12, boot: "two", ready: false)), ("old version, data not ready", evidence(11, boot: "two", ready: false)),
                              ("unexpected version", evidence(10, boot: "two"))] {
            let journal = try installing(folder())
            try journal.resolve(wrong)
            try require(journal.next == .recover && !journal.mayDeleteBackup, name)
            try rejects(UpdateJournalError.active, name + ": new update") { try journal.begin(plan(), confirmed: [], backup: backup) }
            try journal.resolve(evidence(11, boot: "one"))
            try require(journal.next == .recover, name + ": same boot session")
            try journal.resolve(evidence(12, boot: "three"))
            try require(journal.mayDeleteBackup, name + ": repaired")
        }

        // An older signed release cannot follow a newer one.
        do {
            let journal = try installing(folder())
            try journal.resolve(evidence(12, boot: "two"))
            try require(journal.accepted?.sequence == 12, "newest release remembered")
            let older = try plan(release { $0["sequence"] = 11 }, copy(sequence: 10))
            try rejects(UpdateJournalError.staleRelease, "older release") { try journal.begin(older, confirmed: [], backup: backup) }
        }

        // Storage.
        let place = try folder(), file = place.appendingPathComponent("update.json")
        do {
            let journal = try installing(place)
            try rejects(UpdateJournalError.busy, "second owner") { _ = try UpdateJournal(folder: place) }
            _ = journal
        }
        try require(UpdateJournal(folder: place).next == .restartAndOpen, "remembered")
        let saved = try Data(contentsOf: file)
        for (name, data) in [("empty", Data()), ("cut short", saved.dropLast(9)), ("too large", Data(repeating: 0x20, count: UpdateJournal.maxBytes + 1)),
                             ("newer schema", Data(String(decoding: saved, as: UTF8.self).replacingOccurrences(of: "\"schema\":1", with: "\"schema\":2").utf8))] {
            try data.write(to: file)
            try rejects(UpdateJournalError.unreadable, name) { _ = try UpdateJournal(folder: place) }
        }
        try FileManager.default.removeItem(at: file)
        try require(mkfifo(file.path, 0o600) == 0, "pipe created")
        try rejects(UpdateJournalError.unreadable, "pipe") { _ = try UpdateJournal(folder: place) }

        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: place.appendingPathComponent("elsewhere"))
        try rejects(UpdateJournalError.unreadable, "link") { _ = try UpdateJournal(folder: place) }

        // Not written down, not done.
        let gone = try folder(), journal = try started(gone)
        try journal.stage { _ in }
        try FileManager.default.removeItem(at: gone)
        var asked = false
        try rejects(UpdateJournalError.unreadable, "journal cannot be saved") { try journal.install(boot: "one") { _ in asked = true; return true } }
        try require(!asked && journal.next == .install, "installer not asked")
        print("PASS: update journal")
    }

    // MARK: Killed process

    // The simulated account and device are lines in a file, so they survive
    // the process like the real ones would.
    static func child(_ place: URL, killAt point: String) throws {
        let effects = place.appendingPathComponent("effects")
        func happened() -> [String] { ((try? String(contentsOf: effects, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        func act(_ name: String, _ line: String) throws {
            if point == name + "-before" { kill(getpid(), SIGKILL) }
            try (happened() + [line]).joined(separator: "\n").write(to: effects, atomically: true, encoding: .utf8)
            if point == name + "-after" { kill(getpid(), SIGKILL) }
        }
        let journal = try UpdateJournal(folder: place)
        while true {
            switch journal.next {
            case .register: try journal.register(at: now) { try act("register", $0) }
            case .checkRegistration: try journal.checkRegistration(portal(happened(), age: -5))
            case .stage: try journal.stage { _ in try act("stage", "stage") }
            case .install: try journal.install(boot: "one") { _ in try act("install", "install"); return true }
            case .restartAndOpen, .recover, .none: return
            }
        }
    }

    static func killed() throws {
        let oldLayout = bundles().filter { $0.role != .widget }
        let adding = try plan(nil, copy(oldLayout), signer(), portal(oldLayout.map(\.identifier), remaining: 1))
        for point in ["register", "stage", "install"].flatMap({ [$0 + "-before", $0 + "-after"] }) {
            let place = try folder()
            _ = try started(place, adding)
            for (index, killAt) in [point, "never"].enumerated() {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
                process.arguments = ["child", place.path, killAt]
                try process.run()
                process.waitUntilExit()
                try require(index == 0 ? process.terminationReason == .uncaughtSignal : process.terminationStatus == 0, "\(point) \(killAt)")
            }
            let effects = try String(contentsOf: place.appendingPathComponent("effects"), encoding: .utf8).split(separator: "\n").map(String.init)
            let installs = effects.filter { $0 == "install" }.count
            try require(effects.filter { $0 == mine + ".LiveWidget" }.count == 1, "\(point): one App ID")
            try require(installs == (point == "install-before" ? 0 : 1), "\(point): installer asked at most once")
            let journal = try UpdateJournal(folder: place)
            try require(journal.next == .restartAndOpen, "\(point): waits for proof")
            try journal.resolve(evidence(installs == 1 ? 12 : 11, boot: "two"))
            try require(journal.attempt?.phase == (installs == 1 ? .updated : .notInstalled), "\(point): settled by the next launch")
            print("PASS: killed at \(point)")
        }
    }

    static func main() throws {
        let arguments = CommandLine.arguments
        if arguments.count == 4, arguments[1] == "child" { return try child(URL(fileURLWithPath: arguments[2]), killAt: arguments[3]) }
        if arguments.count == 5, arguments[1] == "restore-child" {
            return try restoreChild(URL(fileURLWithPath: arguments[2], isDirectory: true), action: arguments[3], killAt: Int(arguments[4])!)
        }
        work = URL(fileURLWithPath: arguments[1], isDirectory: true)
        keys = try root.verify(rooted(list([listed("2027", publisher)])), accepted: nil, now: now)
        try releases()
        try keyLists()
        try packages(real: Array(arguments.dropFirst(2)))
        try plans()
        try journals()
        try killed()
        try backups()
        try restores()
    }
}
