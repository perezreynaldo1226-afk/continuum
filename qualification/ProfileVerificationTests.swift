import Foundation

@main
struct ProfileVerificationTests {
    typealias V = ProfileVerification
    static func main() {
        let now = Date(timeIntervalSince1970: 1000)
        let attempt = UUID()
        let cert = String(repeating: "a", count: 64)
        let ents = String(repeating: "b", count: 64)
        func target(_ id: String, _ expiry: TimeInterval) -> V.Component {
            .init(installedID: id, applicationIdentifier: "TEAM." + id,
                  teamID: "TEAM", signingCertificateSHA256: cert, entitlementSHA256: ents,
                  previousProfile: UUID(), previousEffectiveExpiry: now.addingTimeInterval(10),
                  expectedProfile: UUID(), expectedExpiry: now.addingTimeInterval(expiry))
        }
        let app = target("test.main", 700)
        let ext = target("test.main.extension", 500)
        let plan = V.Plan(attemptID: attempt, deviceID: "device", dispatchedAt: now.addingTimeInterval(-60),
                          components: [app, ext])
        func obs(_ c: V.Component, source: V.Source = .installedBinding,
                 id: UUID? = nil, device: String = "device", operation: UUID? = nil,
                 team: String = "TEAM", certificate: String? = nil,
                 entitlement: String? = nil, application: String? = nil,
                 expiry: Date? = nil, time: Date? = nil) -> V.Observation {
            .init(attemptID: operation ?? attempt, deviceID: device, observedAt: time ?? now,
                  source: source, installedID: c.installedID,
                  applicationIdentifier: application ?? c.applicationIdentifier,
                  teamID: team, signingCertificateSHA256: certificate ?? cert,
                  entitlementSHA256: entitlement ?? ents, profileID: id ?? c.expectedProfile,
                  expiry: expiry ?? c.expectedExpiry)
        }
        func check(_ name: String, _ inputs: [V.Observation], _ expected: V.Decision) {
            precondition(V.evaluate(plan, observations: inputs, now: now) == expected, name)
            print("PASS: " + name)
        }
        let bad: V.Decision = .incompleteOrMismatched
        check("all bindings; earliest extension expiry", [obs(app), obs(ext)], .bindingEvidenceMatches(effectiveExpiry: ext.expectedExpiry))
        check("inventory not binding", [obs(app, source: .profileInventory), obs(ext)], .profilePresenceOnly)
        check("missing extension", [obs(app)], bad)
        check("duplicate app", [obs(app), obs(app)], bad)
        check("wrong UUID", [obs(app, id: UUID()), obs(ext)], bad)
        check("wrong device", [obs(app, device: "other"), obs(ext)], bad)
        check("wrong attempt", [obs(app, operation: UUID()), obs(ext)], bad)
        check("wrong team", [obs(app, team: "OTHER"), obs(ext)], bad)
        check("wrong certificate", [obs(app, certificate: ents), obs(ext)], bad)
        check("wrong entitlement", [obs(app, entitlement: cert), obs(ext)], bad)
        check("wrong application identifier", [obs(app, application: "TEAM.other"), obs(ext)], bad)
        check("wrong expiry", [obs(app, expiry: app.previousEffectiveExpiry), obs(ext)], bad)
        check("before dispatch", [obs(app, time: now.addingTimeInterval(-61)), obs(ext)], bad)
        check("future evidence", [obs(app, time: now.addingTimeInterval(1)), obs(ext)], bad)
        let oldPlan = V.Plan(attemptID: attempt, deviceID: "device", dispatchedAt: now.addingTimeInterval(-1000), components: [app, ext])
        precondition(V.evaluate(oldPlan, observations: [obs(app, time: now.addingTimeInterval(-301)), obs(ext)], now: now) == bad)
        print("PASS: stale evidence")
        let empty = V.Plan(attemptID: attempt, deviceID: "device", dispatchedAt: now, components: [])
        precondition(V.evaluate(empty, observations: [], now: now) == .invalidPlan)
        print("PASS: empty plan")
    }
}
