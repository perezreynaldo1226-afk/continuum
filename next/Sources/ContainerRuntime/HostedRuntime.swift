// Runs a hosted app inside Continuum's own process. It must be called first thing at launch, before Continuum's
// own interface starts: the app then starts as if it were the only app, with its data folder as its home (so its
// documents, settings and caches land in its own data, not Continuum's) and its bundle as the main bundle (so it
// sees its own identifier and Info.plist). There is no way back: when the app ends, the process ends.
//
// Continuum's own design. It doesn't use or copy any other project's code.

import ContainerEngine
import ContinuumCore
import Darwin
import Foundation
import ObjectiveC

public enum HostedRuntime {
    public struct Failure: Error, Equatable { public let reason: String }

    /// Everything that can fail is checked here, before the point of no return.
    public static func load(_ app: HostedApp, store: HostedStore) throws -> (main: @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32, bundle: Bundle) {
        let bundleURL = store.bundle(app)
        guard let bundle = Bundle(url: bundleURL), bundle.bundleIdentifier == app.bundleIdentifier else {
            throw Failure(reason: "\(app.name)'s app folder isn't readable.")
        }
        let program = bundleURL.appendingPathComponent(app.executable)
        do { try HostedStore.checkLoadableProgram(program) } catch let error as EngineError { throw Failure(reason: error.message) }
        guard let handle = dlopen(program.path, RTLD_NOW | RTLD_LOCAL) else {
            throw Failure(reason: "\(app.name) couldn't be loaded: \(String(cString: dlerror()))")
        }
        guard let symbol = dlsym(handle, "main") else { throw Failure(reason: "\(app.name) has no starting point.") }
        return (unsafeBitCast(symbol, to: (@convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32).self), bundle)
    }

    /// Runs `app`; never returns. Call `load` first.
    public static func run(_ app: HostedApp, store: HostedStore,
                           loaded: (main: @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32, bundle: Bundle)) -> Never {
        let data = store.data(app).path
        setenv("HOME", data, 1)
        setenv("CFFIXED_USER_HOME", data, 1)
        setenv("TMPDIR", data + "/tmp/", 1)
        // Bundle.main is the app's own bundle from here on.
        let bundle = loaded.bundle
        let replacement: @convention(block) (AnyObject) -> Bundle = { _ in bundle }
        if let method = class_getClassMethod(Bundle.self, #selector(getter: Bundle.main)) {
            method_setImplementation(method, imp_implementationWithBlock(replacement))
        }
        #if canImport(UIKit)
        // The way back to Continuum. Simulator only: CONTINUUM_RETURN_DEMO=seconds opens the switcher as if the button were tapped.
        var demo: TimeInterval?
        #if targetEnvironment(simulator)
        demo = ProcessInfo.processInfo.environment["CONTINUUM_RETURN_DEMO"].flatMap(TimeInterval.init)
        #endif
        ReturnControl.install(app: app, store: store, demo: demo)
        #endif
        exit(loaded.main(CommandLine.argc, CommandLine.unsafeArgv))
    }
}
