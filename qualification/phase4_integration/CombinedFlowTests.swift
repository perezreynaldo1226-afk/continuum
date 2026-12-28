import CryptoKit
import Foundation
#if canImport(Darwin)
import Darwin
#endif

// All parts together, as one app would use them: a first installation and an
// update that share the account, an encrypted export, the replacement of the
// certificate, and a restore. Everything outside is a file in a folder: the
// account, the installed app and its data. Nothing real is asked.
extension UpdateContractTests {
    struct LostAnswer: Error {}
    static let widget = mine + ".LiveWidget", secondApp = "com.example.second", team = "TEAM123456"

    // One run of the app. It only knows what is on disk, goes on from there, and
    // can be killed at any point.
    final class Device {
        let root: URL
        let killAt: Int
        private var count = 0
        init(_ root: URL, killAt: Int) { self.root = root; self.killAt = killAt }

        func file(_ name: String) -> URL { root.appendingPathComponent(name) }
        func lines(_ name: String) -> [String] { ((try? String(contentsOf: file(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        func write(_ name: String, _ lines: [String]) throws { try Data(lines.joined(separator: "\n").utf8).write(to: file(name), options: .atomic) }
        func add(_ name: String, _ line: String) throws { try write(name, lines(name) + [line]) }

        func point() {
            if count == killAt { kill(getpid(), SIGKILL) }
            count += 1
        }
        // Something outside happens. It can be stopped right before and after.
        func act(_ body: () throws -> Void) throws {
            point()
            try body()
            point()
        }

        // Always later than before, also in the next process.
        func time() throws -> Date {
            let next = (lines("clock").first.flatMap(Int.init) ?? 0) + 1
            try write("clock", ["\(next)"])
            return UpdateContractTests.now.addingTimeInterval(Double(next) / 100)
        }
        // What was asked for shows up late. There are two free places in all.
        func account() throws -> PortalSnapshot {
            let time = try time(), sent = lines("sent").map { $0.split(separator: " ") }
            let there = sent.filter { UpdateContractTests.now.addingTimeInterval(Double($0[1])! / 100 + 0.04) < time }.map { String($0[0]) }
            return PortalSnapshot(team: UpdateContractTests.team, takenAt: time, isComplete: true, identifiers: lines("account") + there, remaining: 2 - there.count)
        }
        func send(_ identifier: String) throws {
            try act { try add("sent", identifier + " " + lines("clock")[0]) }
            // The answer never arrives.
            throw LostAnswer()
        }
        // "sequence serial"
        var installed: (sequence: Int, serial: String) { let parts = lines("installed")[0].split(separator: " "); return (Int(parts[0])!, String(parts[1])) }
        var boot: String { "boot \(lines("boots").count)" }
        func identity() -> CopyIdentity { UpdateContractTests.identity(installed.sequence, installed.sequence == 11 ? UpdateContractTests.oldLayout : UpdateContractTests.bundles()) }

        func backUp(_ owner: CopyIdentity) throws -> URL {
            let new = file("backups/new-" + UUID().uuidString)
            let id = try UpdateBackup.create(UpdateContractTests.sources(root), in: new, owner: owner, now: time(), available: UpdateContractTests.plenty) { true }.id
            point()
            let url = file("backups/" + id.uuidString)
            try FileManager.default.moveItem(at: new, to: url)
            return url
        }

        // Returns false if it has to wait for the account.
        func run() throws -> Bool {
            typealias Tests = UpdateContractTests
            let ledger = try AccountLedger(folder: root)
            let trusted = UpdateRoot(keys: ["root": try Data(contentsOf: file("root"))])
            let journal = try UpdateJournal(folder: root, ledger: ledger, root: trusted, channel: "beta", os: Tests.ios)
            let restore = try UpdateRestore(folder: file("restore"), live: Tests.live(root)) { _ in self.point() }
            // Before any app opens.
            try restore.resume()
            let list = try trusted.verify(Data(contentsOf: file("list")), accepted: ledger.keys, now: time())
            if ledger.keys == nil { try journal.adopt(list) }
            let release = try UpdateTrust(publishers: list, channel: "beta").verify(Data(contentsOf: file("release")), accepted: nil, os: Tests.ios, now: time())

            // The first installation of another app begins, and needs one App ID.
            let other = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            if lines("second").isEmpty, !ledger.isOpen(secondApp, team) {
                let account = try account()
                if !account.contains(secondApp) {
                    try ledger.begin(.bootstrap, other, release.accepted, team: team, identifiers: [secondApp])
                    point()
                    do { _ = try ledger.register(secondApp, for: .bootstrap, other, team: team, wanted: [secondApp], at: time(), account, send) } catch is LostAnswer {}
                }
            }
            var looks = 0
            func look() throws -> Bool {
                looks += 1
                _ = try journal.checkRegistrations(account(), at: time())
                return looks < 30
            }

            while true {
                point()
                switch journal.next {
                case .register:
                    let account = try account()
                    do { try journal.register(at: time(), account) { try self.send($0) } } catch is LostAnswer {}
                case .checkRegistration: guard try look() else { return false }
                case .stage:
                    try journal.stage(at: time(), certificate: proof(journal)) { upload in try act { try add("uploads", upload.uuidString) } }
                case .install:
                    guard let attempt = journal.attempt else { throw Failure.assertion("attempt") }
                    try journal.install(boot: boot, at: time(), backup: file("backups/" + attempt.backup.id.uuidString), certificate: proof(journal)) { upload in
                        try act {
                            try add("installs", upload.uuidString)
                            try write("installed", ["\(attempt.plan.target.sequence) \(attempt.plan.certificateSerial)"])
                        }
                        return false // An error that proves nothing.
                    }
                case .restartAndOpen:
                    let serial = installed.serial, certificate = serial == "0A" ? current().identity : UpdateContractTests.certificate().identity
                    try journal.resolve(LaunchEvidence(boot: boot, identity: identity(), dataReady: true, certificate: certificate))
                    if journal.next == .restartAndOpen { try add("boots", "restarted") }
                case .recover: throw Failure.assertion("nothing here needs a recovery")
                case .none:
                    if installed.sequence == 11 {
                        try update(journal, ledger, release)
                    } else if installed.serial == "0A" {
                        try replaceCertificate(journal, release)
                    } else if lines("second").isEmpty {
                        if ledger.isOpen(secondApp, team) { guard try look() else { return false } } else {
                            try ledger.keepPlan(of: .bootstrap, only: nil)
                            try write("second", ["registered"])
                        }
                    } else if lines("exported").isEmpty {
                        try export()
                    } else if lines("restored").isEmpty {
                        try bringBack(restore)
                    } else { return true }
                }
            }
        }
        private func proof(_ journal: UpdateJournal) -> CertificateEvidence? { journal.attempt?.certificate == nil ? nil : UpdateContractTests.proof() }

        private func update(_ journal: UpdateJournal, _ ledger: AccountLedger, _ release: VerifiedRelease) throws {
            typealias Tests = UpdateContractTests
            // Another request may still be open, and an old look does not count.
            let account = try account(), time = try time(), old = identity()
            let installed = InstalledCopy(variant: .primary, identity: old, certificateSerial: "0A", otherCopies: [])
            let plan = try UpdatePlan.make(release: release, installed: installed, signer: Tests.signer(), portal: account, now: time)
            let estimate = AppIDBudgetEstimator.estimate(.init(variant: .primary, target: plan.target, previous: old, activeHostAppsOnDevice: 1, portal: account,
                                                               pendingRequests: ledger.reservations(besides: .update), now: time))
            switch estimate.status {
            case .ready(let count, _, _): try require(count == plan.registrations.count && count > 0, "the estimate is the plan")
            case .readyNoRegistrationsNeeded: try require(plan.registrations.isEmpty, "the estimate is the plan")
            default: throw Failure.assertion("estimate: \(estimate.status)")
            }
            let backup = try backUp(old)
            try write("before", [backup.lastPathComponent])
            try journal.begin(plan, release: release, at: self.time(), confirmed: plan.confirmations, backup: backup)
        }

        private func replaceCertificate(_ journal: UpdateJournal, _ release: VerifiedRelease) throws {
            typealias Tests = UpdateContractTests
            // The app was used since the update.
            if lines("used").isEmpty {
                try Data("made after the update".utf8).write(to: file("live/Data/A/Documents/save.db"))
                try write("used", ["yes"])
            }
            let installed = InstalledCopy(variant: .primary, identity: identity(), certificateSerial: "0A", otherCopies: [])
            let plan = try CertificatePlan.make(release: release, installed: installed, installedCertificate: Tests.current(), entitlements: Tests.grants(),
                                                certificate: Tests.certificate(), account: Tests.account(), portal: account(), now: time())
            try journal.begin(plan, release: release, at: time(), confirmed: plan.confirmations, backup: backUp(identity()))
        }

        private func export() throws {
            let target = file("export")
            if !FileManager.default.fileExists(atPath: target.path) {
                _ = try UpdateExport.create(file("backups/" + lines("before")[0]), to: target, password: password, confirmed: Set(UpdateExport.Confirmation.allCases),
                                            available: plenty, rounds: 600_000, derive: quick, step: { self.point() })
            }
            try write("exported", ["yes"])
        }

        // The user wants the data from before the update, from the export.
        private func bringBack(_ restore: UpdateRestore) throws {
            let copy = file("imported")
            if restore.phase == nil {
                if !FileManager.default.fileExists(atPath: copy.path) {
                    _ = try UpdateExport.open(file("export"), into: copy, password: password, available: plenty, derive: quick, step: { self.point() })
                }
                try restore.start(copy, current: identity(), available: plenty) { true }
            }
            try require(restore.phase == .replaced, "in place")
            try require(restore.finish() == .verified, "whole")
            point()
            try write("restored", ["yes"])
        }
    }

    static let oldLayout = bundles().filter { $0.role != .widget }

    static func device() throws -> URL {
        let place = try ready()
        for name in ["backups", "restore"] { try FileManager.default.createDirectory(at: place.appendingPathComponent(name), withIntermediateDirectories: false) }
        let device = Device(place, killAt: -1)
        try owner.publicKey.rawRepresentation.write(to: device.file("root"))
        try rooted(list([listed("2027", publisher)])).write(to: device.file("list"))
        try release().file.write(to: device.file("release"))
        try device.write("installed", ["11 0A"])
        try device.write("account", oldLayout.map(\.identifier))
        return place
    }

    static func flowChild(_ root: URL, killAt: Int) throws {
        guard try Device(root, killAt: killAt).run() else { exit(3) }
    }

    static func flows() throws {
        keys = try root.verify(rooted(list([listed("2027", publisher)])), accepted: nil, now: now)
        // nil: killed.
        func run(_ place: URL, _ killAt: Int) throws -> Int32? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            process.arguments = ["flow-child", place.path, "\(killAt)"]
            try process.run()
            process.waitUntilExit()
            if process.terminationReason == .uncaughtSignal, process.terminationStatus == SIGKILL { return nil }
            try require(process.terminationReason == .exit && [0, 3].contains(process.terminationStatus), "flow stopped at \(killAt)")
            return process.terminationStatus
        }
        func check(_ place: URL, _ before: [String: String], _ name: String) throws {
            let device = Device(place, killAt: -1), sent = device.lines("sent").map { String($0.split(separator: " ")[0]) }
            try require(sent.sorted() == [secondApp, widget].sorted(), name + ": each App ID is asked for once: \(sent)")
            try require(Set(device.lines("installs")).count == device.lines("installs").count && device.lines("installed") == ["12 0B"], name + ": installed")
            let ledger = try AccountLedger(folder: place)
            try require(ledger.openRequests.isEmpty && ledger.reservations(besides: .bootstrap).isEmpty && ledger.reservations(besides: .update).isEmpty, name + ": nothing open")
            try require(ledger.accepted?.sequence == 12, name + ": release remembered")
            var now = try picture(place)
            // A source that was missing comes back as an empty folder.
            now["Tweaks"] = nil
            try require(now == before, name + ": the data from before the update")
            // What was made after the update is not lost.
            let restore = try UpdateRestore(folder: device.file("restore"), live: live(place)), made = Data("made after the update".utf8)
            let kept = restore.setAside.contains { (try? Data(contentsOf: device.file("restore/aside/\($0)/Data/A/Documents/save.db"))) == made }
            try require(restore.phase == nil && kept && !restore.isIncomplete, name + ": newer data is kept")
        }

        var killAt = 0, waited = 0
        while true {
            let place = try device(), before = try picture(place), name = "stopped at \(killAt)"
            let first = try run(place, killAt)
            if first == 0 {
                try check(place, before, "not stopped")
                break
            }
            // Stopped again on the way, somewhere else each time.
            var last = try run(place, 5 + killAt % 7)
            if last == nil { last = try run(place, -1) }
            if last == 3 {
                // Stopped after it was written down and before it was sent. Nobody can
                // tell, so it waits, and it is never sent by itself.
                waited += 1
                let device = Device(place, killAt: -1), sent = device.lines("sent")
                try require(run(place, -1) == 3 && device.lines("sent") == sent, name + ": not sent again")
                let open = try AccountLedger(folder: place).openRequests.map(\.identifier).filter { name in !sent.contains { $0.hasPrefix(name + " ") } }
                try require(!open.isEmpty, name + ": the user can see what is open")
                // The user makes them in the account.
                for identifier in open { try device.add("sent", identifier + " " + device.lines("clock")[0]) }
                last = try run(place, -1)
                if last == 3 {
                    for identifier in try AccountLedger(folder: place).openRequests.map(\.identifier) where !device.lines("sent").contains(where: { $0.hasPrefix(identifier + " ") }) {
                        try device.add("sent", identifier + " " + device.lines("clock")[0])
                    }
                    last = try run(place, -1)
                }
            }
            try require(last == 0, name + ": finished")
            try check(place, before, name)
            try FileManager.default.removeItem(at: place)
            killAt += 1
        }
        try require(killAt > 40 && waited == 2, "stopped often enough: \(killAt), \(waited)")
        print("PASS: all parts together, stopped at each of \(killAt) points, \(waited) of them with a request that was never sent")

        // The estimate and the ledger agree about places another flow has planned.
        let ledger = try AccountLedger(folder: folder()), accepted = try release().accepted
        try ledger.begin(.bootstrap, UUID(), accepted, team: team, identifiers: [secondApp])
        for (remaining, fits) in [(1, false), (2, true)] {
            let account = portal(oldLayout.map(\.identifier), remaining: remaining), id = UUID()
            let estimate = AppIDBudgetEstimator.estimate(.init(variant: .primary, target: identity(12), previous: identity(11, oldLayout), activeHostAppsOnDevice: 1, portal: account,
                                                               pendingRequests: ledger.reservations(besides: .update), now: now))
            try ledger.begin(.update, id, accepted, team: team, identifiers: [widget])
            var sent = false
            do { _ = try ledger.register(widget, for: .update, id, team: team, wanted: [widget], at: now, account) { _ in sent = true } } catch UpdateJournalError.notEnoughAppIDs {}
            var isReady = false
            if case .ready = estimate.status { isReady = true }
            try require(sent == fits && isReady == fits, "\(remaining) places: ledger \(sent), estimate \(isReady)")
        }
        print("PASS: estimate and ledger agree")
    }
}
