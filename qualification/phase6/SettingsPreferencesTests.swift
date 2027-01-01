import Foundation

// Compile alongside exact candidate EngineWorld.swift and the existing
// qualification/ContinuumShellStubs.swift. Never uses real app preferences.
@main struct SettingsPreferencesTests {
    @MainActor static func main() throws {
        let suite = "continuum-settings-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SharedModel()
        func makeWorld() -> EngineWorld {
            EngineWorld(model: model, defaults: defaults,
                        signature: { EngineSignature(opened: nil, builtIn: nil) })
        }
        let world = makeWorld()
        precondition(!world.asList && world.showGridNames)
        precondition(defaults.object(forKey: EngineWorld.gridNamesKey) == nil)
        defaults.set("leave alone", forKey: "unrelated")
        world.asList = true
        world.showGridNames = false
        precondition(defaults.bool(forKey: EngineWorld.listKey))
        precondition(defaults.object(forKey: EngineWorld.gridNamesKey) as? Bool == false)
        let reopened = makeWorld()
        precondition(reopened.asList && !reopened.showGridNames)
        reopened.asList = false
        reopened.showGridNames = true
        let again = makeWorld()
        precondition(!again.asList && again.showGridNames)
        precondition(defaults.string(forKey: "unrelated") == "leave alone")
        print("Settings preference fixtures passed")
    }
}
