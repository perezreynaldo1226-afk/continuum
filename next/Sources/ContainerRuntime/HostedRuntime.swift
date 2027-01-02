// Runs a hosted app inside Continuum's own process. It must be called first thing at launch, before Continuum's
// own interface starts: the app then starts as if it were the only app, with its data folder as its home (so its
// documents, settings and caches land in its own data, not Continuum's) and its bundle as the main bundle (so it
// sees its own identifier and Info.plist). There is no way back: when the app ends, the process ends.
//
// Continuum's own design. It doesn't use or copy any other project's code.

import ContainerEngine
import ContainerHooks
import ContinuumCore
import ContinuumPackage
import Darwin
import MachO
import Foundation
import ObjectiveC

public enum HostedRuntime {
    public struct Failure: Error, Equatable { public let reason: String }

    /// Everything that can fail is checked here, before the point of no return.
    public static func load(_ app: HostedApp, store: HostedStore) throws -> (main: @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32, bundle: Bundle, keychain: String) {
        let bundleURL = store.bundle(app)
        guard let bundle = Bundle(url: bundleURL), bundle.bundleIdentifier == app.bundleIdentifier else {
            throw Failure(reason: "\(app.name)'s app folder isn't readable.")
        }
        guard HostedStore.isProgramName(app.executable) else { throw Failure(reason: "\(app.name)'s program name isn't usable.") }
        // Its own keychain, or it doesn't run: never with Continuum's.
        guard let slot = store.keychainSlot(app) else { throw Failure(reason: "\(app.name) was prepared by an older Continuum. Remove it and prepare it again.") }
        guard let prefix = HostedKeychain.prefix(), HostedKeychain.usable(HostedKeychain.group(slot: slot, prefix: prefix)) else {
            throw Failure(reason: "\(app.name)'s keychain isn't available, so it wasn't started.")
        }
        let keychain = HostedKeychain.group(slot: slot, prefix: prefix)
        let program = bundleURL.appendingPathComponent(app.executable)
        let header: Data
        do {
            try HostedStore.checkLoadableProgram(program)
            // The program must still be exactly the one prepared; anything else is refused before it is loaded.
            guard let expected = app.programSHA256 else { throw Failure(reason: "\(app.name) was prepared by an older Continuum. Remove it and prepare it again.") }
            guard try HostedStore.programDigest(program) == expected else { throw Failure(reason: "\(app.name)'s program changed after it was prepared.") }
            header = try HostedStore.programHeader(program)
        } catch let error as EngineError { throw Failure(reason: error.message) }
        guard let handle = dlopen(program.path, RTLD_NOW | RTLD_LOCAL) else {
            throw Failure(reason: "\(app.name) couldn't be loaded: \(String(cString: dlerror()))")
        }
        // A converted app program starts where its LC_MAIN says; a library built for hosting exports main.
        var start: UnsafeRawPointer?
        if let offset = ProgramConverter.entryOffset(header), let loaded = loadedHeader(of: program) {
            start = loaded.advanced(by: Int(offset))
        } else if let symbol = dlsym(handle, "main") {
            start = UnsafeRawPointer(symbol)
        }
        guard let start else { throw Failure(reason: "\(app.name) has no starting point.") }
        return (unsafeBitCast(start, to: (@convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32).self), bundle, keychain)
    }

    /// The header of the loaded image from `program`.
    static func loadedHeader(of program: URL) -> UnsafeRawPointer? {
        let wanted = program.resolvingSymlinksInPath().path
        for index in 0..<_dyld_image_count() {
            guard let name = _dyld_get_image_name(index), let header = _dyld_get_image_header(index) else { continue }
            if URL(fileURLWithPath: String(cString: name)).resolvingSymlinksInPath().path == wanted { return UnsafeRawPointer(header) }
        }
        return nil
    }

    /// Runs `app`; never returns. Call `load` first.
    public static func run(_ app: HostedApp, store: HostedStore,
                           loaded: (main: @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32, bundle: Bundle, keychain: String)) -> Never {
        // Its keychain calls go to its own group from here on (its program and frameworks, now and later).
        guard continuum_confine_keychain(loaded.keychain as CFString, store.bundle(app).path) else {
            fatalError("\(app.name)'s keychain couldn't be confined")
        }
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
