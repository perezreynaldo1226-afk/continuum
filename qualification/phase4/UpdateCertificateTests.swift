import Foundation

extension UpdateContractTests {
    static let newPrint = "new fingerprint"
    static func certificate(team: String = "TEAM123456", serial: String = "0B", print: String = newPrint, from: TimeInterval = -60, until: TimeInterval = 60,
                            key: String? = "key") -> SigningCertificate {
        .init(team: team, serial: serial, fingerprint: print, validFrom: now.addingTimeInterval(from), expiresAt: now.addingTimeInterval(until),
              publicKey: "key", privateKeyMatch: key)
    }
    static func account(_ serials: [String] = ["0B"], team: String = "TEAM123456", age: TimeInterval = 1, complete: Bool = true) -> CertificateSnapshot {
        .init(team: team, takenAt: now.addingTimeInterval(-age), isComplete: complete, serials: serials)
    }
    static func grants(_ bundles: [InstalledBundle] = bundles()) -> [String: Set<String>] {
        Dictionary(uniqueKeysWithValues: bundles.map { ($0.identifier, ["keychain-access-groups=TEAM123456.*", "id=" + $0.identifier]) })
    }
    static func profile(_ bundle: InstalledBundle, team: String = "TEAM123456", certificates: Set<String> = ["other", newPrint], device: Bool = true,
                        until: TimeInterval = 60, groups: Set<String> = ["group.one"], entitlements: Set<String>? = nil) -> ProfileEvidence {
        .init(team: team, identifier: bundle.identifier, certificates: certificates, hasThisDevice: device, expiresAt: now.addingTimeInterval(until),
              appGroups: groups, entitlements: entitlements ?? grants([bundle])[bundle.identifier]!.union(["get-task-allow=true"]))
    }
    static func current(_ serial: String = "0A", print: String = "old fingerprint", team: String = "TEAM123456", expires: TimeInterval = 0) -> InstalledCertificate {
        .init(identity: .init(team: team, serial: serial, fingerprint: print), expiresAt: now.addingTimeInterval(expires))
    }
    static func signed(_ bundle: InstalledBundle, by certificate: CertificateIdentity = certificate().identity, groups: Set<String> = ["group.one"],
                       entitlements: Set<String>? = nil) -> SignedBundle {
        .init(identifier: bundle.identifier, certificate: certificate, appGroups: groups, entitlements: entitlements ?? grants([bundle])[bundle.identifier]!)
    }
    static func proof(_ certificate: SigningCertificate = certificate(), _ account: CertificateSnapshot = account(), _ profiles: [ProfileEvidence]? = nil,
                      signed: [SignedBundle]? = nil, installed: InstalledCertificate? = current()) -> CertificateEvidence {
        .init(installed: installed, certificate: certificate, account: account, profiles: profiles ?? bundles().map { profile($0) }, signed: signed ?? bundles().map { Self.signed($0) })
    }
    // The release that is installed already, unless told otherwise.
    static func replacement(_ value: VerifiedRelease? = nil, _ installed: InstalledCopy = copy(sequence: 12), old: InstalledCertificate? = current(),
                            _ entitlements: [String: Set<String>] = grants(), _ certificate: SigningCertificate = certificate(),
                            _ account: CertificateSnapshot = account(), _ portal: PortalSnapshot = portal()) throws -> CertificatePlan {
        try CertificatePlan.make(release: value ?? release(), installed: installed, installedCertificate: old, entitlements: entitlements,
                                 certificate: certificate, account: account, portal: portal, now: now)
    }

    static func certificates() throws {
        let same = try replacement()
        try require(same.update.previous == same.update.target && same.update.target == identity(12), "nothing but the certificate changes")
        try require(same.update.registrations.isEmpty && same.update.certificateSerial == "0B" && same.old == current(), "no App IDs, with none left")
        try require(same.confirmations == [.replaces(old: "0A", new: "0B"), .signsAppsAgain], "asks first")
        let newer = try replacement(nil, copy())
        try require(newer.update.previous == identity(11) && newer.update.target == identity(12) && newer.update.target.bundles == bundles(), "together with a newer release")
        try require(replacement(nil, copy(sequence: 12, others: ["com.other"])).confirmations.contains(.leaves("com.other")), "names the copy that keeps the old one")
        let shared = bundles(shared: true)
        try require(replacement(nil, copy(shared, sequence: 12), grants(), certificate(), account(), portal([mine])).update.target.bundles == shared, "shared profile stays shared")

        func refuses(_ reasons: Set<CertificateRefusal>, _ name: String, _ body: () throws -> CertificatePlan) throws {
            try rejects(CertificateRefusals(reasons: reasons), name) { _ = try body() }
        }
        // Within the last week as well, if the user asks for it.
        let week: TimeInterval = 7 * 24 * 60 * 60, later = certificate(until: week + 60)
        for (name, expires, asks) in [("just expired", 0, false), ("still valid", 1, true), ("exactly a week", week, true)] as [(String, TimeInterval, Bool)] {
            let value = try replacement(old: current(expires: expires), grants(), later)
            try require(value.confirmations.contains(.beforeExpiry) == asks && value.update.registrations.isEmpty && value.update.target == identity(12), name)
        }
        try refuses([.tooEarly], "more than a week") { try replacement(old: current(expires: week + 1), grants(), later) }
        for until in [30, 29] as [TimeInterval] { try refuses([.expiresSooner], "no longer than the old one") { try replacement(old: current(expires: 30), grants(), certificate(until: until)) } }
        for (name, value) in [("nothing", nil), ("no fingerprint", current(print: "")), ("no team", current(team: "")), ("no serial", current(""))] {
            try refuses([.installedUnknown], "installed certificate: " + name) { try replacement(old: value) }
        }
        try refuses([.incompleteRecord], "another one is installed") { try replacement(old: current("0C")) }
        try refuses([.incompleteRecord], "installed by another team") { try replacement(old: current(team: "OTHER")) }
        try refuses([.sameCertificate], "same certificate, other serial") { try replacement(old: current(print: newPrint)) }
        let signedByNew = InstalledCopy(variant: .primary, identity: identity(12), certificateSerial: "0B", otherCopies: [])
        try refuses([.sameCertificate], "the very same certificate is only for a repair") { try replacement(nil, signedByNew, old: current("0B", print: newPrint)) }
        try refuses([.sameCertificate], "same certificate") { try replacement(nil, copy(sequence: 12), grants(), certificate(serial: "0A"), account(["0A"])) }
        try refuses([.differentTeam], "other team") { try replacement(nil, copy(sequence: 12), grants(), certificate(team: "OTHER")) }
        try refuses([.differentTeam, .accountUnusable, .update(.portalUnusable)], "other account") {
            try replacement(nil, copy(sequence: 12), grants(), certificate(team: "OTHER"), account(team: "OTHER"), portal(team: "OTHER"))
        }
        try refuses([.missingPrivateKey], "no private key") { try replacement(nil, copy(sequence: 12), grants(), certificate(key: nil)) }
        try refuses([.missingPrivateKey], "key of another certificate") { try replacement(nil, copy(sequence: 12), grants(), certificate(key: "other")) }
        try refuses([.notValidNow], "new one expired") { try replacement(nil, copy(sequence: 12), grants(), certificate(until: 0)) }
        try refuses([.notValidNow], "new one not valid yet") { try replacement(nil, copy(sequence: 12), grants(), certificate(from: 1)) }
        try refuses([.notListed], "revoked") { try replacement(nil, copy(sequence: 12), grants(), certificate(), account(["0A"])) }
        try refuses([.notListed], "listed twice") { try replacement(nil, copy(sequence: 12), grants(), certificate(), account(["0B", "0B"])) }
        for (name, list) in [("old list", account(age: 301)), ("list from the future", account(age: -1)), ("partial list", account(complete: false))] {
            try refuses([.accountUnusable], name) { try replacement(nil, copy(sequence: 12), grants(), certificate(), list) }
        }
        try refuses([.needsAppID(mine + ".LiveWidget")], "an App ID is gone, even with places left") {
            try replacement(nil, copy(sequence: 12), grants(), certificate(), account(), portal(bundles().dropLast().map(\.identifier), remaining: 9))
        }
        try refuses([.update(.downgrade)], "older release") { try replacement(nil, copy(sequence: 13)) }
        let part = Array(bundles().dropLast())
        try refuses([.changesBundles], "another extension") { try replacement(nil, copy(part, sequence: 12), grants(part)) }
        try refuses([.noVerifiedEntitlements(mine)], "unknown entitlements") { try replacement(nil, copy(sequence: 12), grants().merging([mine: []]) { $1 }) }
        try refuses([.noVerifiedEntitlements(mine + ".LiveWidget")], "unknown entitlements of an extension with the profile of the app") {
            try replacement(nil, copy(shared, sequence: 12), grants().filter { $0.key != mine + ".LiveWidget" }, certificate(), account(), portal([mine]))
        }
        let odd = InstalledCopy(variant: .primary, identity: identity(12, version: "1.2.1"), certificateSerial: "0A", otherCopies: [])
        try refuses([.incompleteRecord], "same number, other version") { try replacement(nil, odd) }
        // The ordinary update stays strict.
        try rejects(UpdateRefusals(reasons: [.differentCertificate]), "ordinary update") { _ = try plan(nil, copy(), signer(serial: "0B")) }

        // Right before each step.
        for isSigned in [false, true] { try same.check(proof(), at: now, isSigned: isSigned) }
        try same.check(proof(signed: []), at: now, isSigned: false)
        func stops(_ reasons: Set<CertificateRefusal>, _ name: String, _ evidence: CertificateEvidence) throws {
            try rejects(CertificateRefusals(reasons: reasons), name) { try same.check(evidence, at: now, isSigned: false) }
        }
        try stops([.differentCertificate], "same serial, other certificate", proof(certificate(print: "x")))
        try stops([.notListed], "revoked meanwhile", proof(certificate(), account([])))
        for value in [nil, current("0C"), current(print: "x"), current(expires: 1)] { try stops([.installedUnknown], "installed app has changed", proof(installed: value)) }
        let host = bundles()[0], rest = bundles().dropFirst().map { profile($0) }
        try require(host.identifier == mine, "host first")
        for (problem, profiles) in [
            (.missing, []), (.repeated, [profile(host), profile(host)]), (.team, [profile(host, team: "OTHER")]), (.certificate, [profile(host, certificates: ["old"])]),
            (.device, [profile(host, device: false)]), (.expired, [profile(host, until: 0)]), (.appGroups, [profile(host, groups: [])]),
            (.appGroups, [profile(host, groups: ["group.one", "group.two"])]), (.entitlements, [profile(host, entitlements: ["id=" + mine])])
        ] as [(CertificateRefusal.Problem, [ProfileEvidence])] {
            try stops([.profile(mine, problem)], "profile: \(problem)", proof(certificate(), account(), profiles + rest))
        }
        let wild = ProfileEvidence(team: "TEAM123456", identifier: "*", certificates: [newPrint], hasThisDevice: true, expiresAt: now.addingTimeInterval(60),
                                   appGroups: ["group.one"], entitlements: grants()[mine]!)
        try stops([.profile(mine, .missing)], "profile for any app", proof(certificate(), account(), [wild] + rest))

        // The finished upload.
        let others = bundles().dropFirst().map { signed($0) }, mineNow = grants()[mine]!
        for (problem, found) in [
            (.missing, []), (.repeated, [signed(host), signed(host)]), (.certificate, [signed(host, by: current().identity)]),
            (.certificate, [signed(host, by: certificate(print: "x").identity)]), (.appGroups, [signed(host, groups: [])]), (.appGroups, [signed(host, groups: ["group.one", "group.two"])]),
            (.entitlements, [signed(host, entitlements: ["id=" + mine])]), (.entitlements, [signed(host, entitlements: mineNow.union(["more=true"]))])
        ] as [(CertificateRefusal.Problem, [SignedBundle])] {
            try rejects(CertificateRefusals(reasons: [.signed(mine, problem)]), "signed: \(problem)") { try same.check(proof(signed: found + others), at: now, isSigned: true) }
        }
        try same.check(proof(signed: [signed(host, entitlements: mineNow.union(["get-task-allow=true"]))] + others), at: now, isSigned: true)
        let stranger = InstalledBundle(role: .widget, identifier: "com.other", appGroups: [], usesHostProfile: false)
        try rejects(CertificateRefusals(reasons: [.signed("com.other", .unexpected)]), "one bundle more") {
            try same.check(proof(signed: [signed(host), signed(stranger)] + others), at: now, isSigned: true)
        }

        // Extensions with the profile of the app. What they are signed with
        // names the app, and one of them has more than the app itself.
        do {
            let widget = mine + ".LiveWidget", common: Set<String> = ["application-identifier=TEAM123456." + mine]
            let mixed = shared.map { InstalledBundle(role: $0.role, identifier: $0.identifier, appGroups: $0.identifier == widget ? ["group.two"] : $0.appGroups, usesHostProfile: $0.usesHostProfile) }
            var have = Dictionary(uniqueKeysWithValues: mixed.map { ($0.identifier, common) })
            have[widget]!.insert("only-the-widget=true")
            let everything = have[widget]!
            func made(_ have: [String: Set<String>]) throws -> CertificatePlan {
                try replacement(nil, copy(mixed, sequence: 12), have, certificate(), account(), portal([mine]))
            }
            let value = try made(have)
            func check(_ groups: Set<String>, _ allowed: Set<String>, _ change: (inout [SignedBundle]) -> Void = { _ in }, _ value: CertificatePlan = value) throws {
                var upload = mixed.map { signed($0, groups: $0.appGroups, entitlements: have[$0.identifier]!) }
                change(&upload)
                try value.check(proof(certificate(), account(), [profile(host, groups: groups, entitlements: allowed)], signed: upload), at: now, isSigned: true)
            }
            // The app has exactly its own groups, so this one cannot be covered.
            try rejects(CertificateRefusals(reasons: [.profile(widget, .appGroups)]), "group of an extension is missing") { try check(["group.one"], everything) }
            let whole = mixed.map { InstalledBundle(role: $0.role, identifier: $0.identifier, appGroups: $0.role == .host ? ["group.one", "group.two"] : $0.appGroups, usesHostProfile: $0.usesHostProfile) }
            let covered = try replacement(nil, copy(whole, sequence: 12), have, certificate(), account(), portal([mine]))
            func fine(_ allowed: Set<String>, _ change: (inout [SignedBundle]) -> Void = { _ in }) throws {
                try check(["group.one", "group.two"], allowed, { upload in
                    let first = upload.firstIndex { $0.identifier == mine }!
                    upload[first] = signed(host, groups: ["group.one", "group.two"], entitlements: common)
                    change(&upload)
                }, covered)
            }
            try fine(everything)
            try rejects(CertificateRefusals(reasons: [.profile(widget, .entitlements), .signed(widget, .entitlements)]), "entitlement of an extension is not allowed") { try fine(common) }
            let index = whole.firstIndex { $0.identifier == widget }!
            try rejects(CertificateRefusals(reasons: [.signed(widget, .entitlements)]), "entitlement of an extension was not signed") {
                try fine(everything) { $0[index] = signed(whole[index], groups: ["group.two"], entitlements: common) }
            }
            try rejects(CertificateRefusals(reasons: [.signed(widget, .appGroups)]), "group of an extension was not signed") {
                try fine(everything) { $0[index] = signed(whole[index], groups: [], entitlements: everything) }
            }
            // The profile of the app cannot cover a name of its own.
            have[widget] = ["application-identifier=TEAM123456." + widget]
            let own = try replacement(nil, copy(whole, sequence: 12), have, certificate(), account(), portal([mine]))
            try rejects(CertificateRefusals(reasons: [.profile(widget, .entitlements)]), "extension with its own name") {
                try own.check(proof(certificate(), account(), [profile(host, groups: ["group.one", "group.two"], entitlements: common)]), at: now, isSigned: false)
            }
            // A profile under the name of the extension is not the one in use.
            try rejects(CertificateRefusals(reasons: Set(whole.map { .profile($0.identifier, .missing) })), "only a profile for the extension") {
                try covered.check(proof(certificate(), account(), [profile(whole[index], groups: ["group.two"], entitlements: everything)]), at: now, isSigned: false)
            }
        }

        // Journal: the same steps as an update.
        func begun(_ value: CertificatePlan = same) throws -> UpdateJournal {
            let journal = try opened(folder())
            try journal.adopt(keys)
            try rejects(UpdateJournalError.notConfirmed, "without asking") {
                try journal.begin(value, release: release(), at: now, confirmed: [.signsAppsAgain], backup: backup(of: value.update.previous))
            }
            try rejects(UpdateJournalError.backupMissing, "without a backup") { try journal.begin(value, release: release(), at: now, confirmed: value.confirmations, backup: folder()) }
            try journal.begin(value, release: release(), at: now, confirmed: value.confirmations, backup: backup(of: value.update.previous))
            return journal
        }
        func installed(_ value: CertificatePlan = same) throws -> UpdateJournal {
            let journal = try begun(value)
            try journal.stage(at: now, certificate: proof()) { _ in }
            try journal.install(boot: "one", at: now, backup: backup(journal.attempt?.backup.id), certificate: proof()) { _ in true }
            return journal
        }
        do {
            let journal = try begun()
            try rejects(UpdateJournalError.active, "update at the same time") { try journal.begin(plan(), release: release(), at: now, confirmed: [], backup: folder()) }
            try require(journal.next == .stage, "nothing to register")
            var written = 0
            try rejects(UpdateJournalError.certificateUnknown, "signing without evidence") { try journal.stage(at: now) { _ in written += 1 } }
            try rejects(CertificateRefusals(reasons: [.notListed]), "signing with a revoked one") { try journal.stage(at: now, certificate: proof(certificate(), account([]))) { _ in written += 1 } }
            try require(written == 0 && journal.attempt?.phase == .preparing, "nothing written")
            try journal.stage(at: now, certificate: proof()) { _ in written += 1 }
            let saved = backup(journal.attempt?.backup.id)
            try rejects(UpdateJournalError.certificateUnknown, "installing without evidence") { try journal.install(boot: "one", at: now, backup: saved) { _ in written += 1; return true } }
            try rejects(CertificateRefusals(reasons: [.notListed]), "installing with a revoked one") {
                try journal.install(boot: "one", at: now, backup: saved, certificate: proof(certificate(), account([]))) { _ in written += 1; return true }
            }
            try rejects(CertificateRefusals(reasons: [.signed(mine, .certificate)]), "installing what the old one has signed") {
                try journal.install(boot: "one", at: now, backup: saved, certificate: proof(signed: [signed(host, by: current().identity)] + others)) { _ in written += 1; return true }
            }
            try require(written == 1 && journal.next == .install, "not installed")
            try journal.abandon()
        }
        func launched(_ serial: String?, _ boot: String = "one", _ sequence: Int = 12, ready: Bool = true) -> LaunchEvidence {
            let known = ["0A": current().identity, "0B": certificate().identity]
            return .init(boot: boot, identity: identity(sequence), dataReady: ready, certificate: serial.map { known[$0] ?? .init(team: "TEAM123456", serial: $0, fingerprint: $0.isEmpty ? "" : "x") })
        }
        func named(_ team: String, _ serial: String, _ print: String) -> LaunchEvidence {
            .init(boot: "two", identity: identity(12), dataReady: true, certificate: .init(team: team, serial: serial, fingerprint: print))
        }
        for (name, value, evidence, phase) in [
            ("same serial as the new one", same, named("TEAM123456", "0B", "x"), .needsRecovery),
            ("same serial as the old one", same, named("TEAM123456", "0A", "x"), .needsRecovery),
            ("other team", same, named("OTHER", "0B", newPrint), .needsRecovery),
            ("replaced", same, launched("0B"), .updated),
            ("replaced, data not ready", same, launched("0B", ready: false), .needsRecovery),
            ("old one after a restart", same, launched("0A", "two"), .notInstalled),
            ("a third certificate", same, launched("0C", "two"), .needsRecovery),
            ("replaced with a newer release", newer, launched("0B"), .updated),
            ("newer release, old certificate", newer, launched("0A", "two"), .needsRecovery),
            ("old release, new certificate", newer, launched("0B", "two", 11), .needsRecovery)
        ] as [(String, CertificatePlan, LaunchEvidence, UpdateJournal.Phase)] {
            let journal = try installed(value)
            try journal.resolve(evidence)
            try require(journal.attempt?.phase == phase && journal.mayDeleteBackup == (phase == .updated), name)
        }
        do {
            let journal = try installed(), phase = journal.attempt?.phase
            for serial in [nil, ""] { try rejects(UpdateJournalError.certificateUnknown, "same identity proves nothing") { try journal.resolve(launched(serial)) } }
            try journal.resolve(launched("0A"))
            try require(journal.attempt?.phase == phase && journal.next == .restartAndOpen, "may still be installing")
        }
        do {
            let journal = try started(folder())
            try rejects(UpdateJournalError.wrongStep, "another certificate in an ordinary update") { try journal.stage(at: now, certificate: proof()) { _ in } }
        }
        do {
            // Written down, with everything that is needed to go on.
            let place = try folder(), saved = try backup(of: identity(12))
            do {
                let journal = try opened(place)
                try journal.adopt(keys)
                try journal.begin(same, release: release(), at: now, confirmed: same.confirmations, backup: saved)
            }
            let journal = try opened(place)
            try require(journal.attempt?.certificate == same && journal.next == .stage, "continued after a restart")
        }
        print("PASS: certificate replacement")
    }
}
