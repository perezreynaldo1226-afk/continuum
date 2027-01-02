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
#if canImport(UIKit)
import UIKit
#endif
#if canImport(BackgroundTasks) && os(iOS)
import BackgroundTasks
#endif
#if canImport(WebKit) && os(iOS)
import WebKit
#endif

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
        // Its keychain and Core Foundation settings calls are redirected before it's loaded: loading runs its
        // start-up code (library initializers), which must not reach Continuum's keychain either. This only changes
        // images inside its own folder, so if loading fails, Continuum runs as usual.
        _ = continuum_confine_settings(HostedStore.settingsDomain(app.id) as CFString, app.bundleIdentifier as CFString)
        guard continuum_confine_keychain(keychain as CFString, bundleURL.path) else {
            throw Failure(reason: "\(app.name)'s keychain couldn't be kept apart, so it wasn't started.")
        }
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

    #if canImport(UIKit)
    /// Continuum's own screens, to show over a running hosted app from the switcher without closing it. `resume`
    /// closes them, back to the app. Without it, going back to Continuum closes the app.
    @MainActor public static var continuumScreen: (@MainActor (_ resume: @escaping @MainActor () -> Void) -> UIViewController)?
    #endif

    /// An app group name that can be a folder name: letters, digits, ".", "-" and "_", not "." or "..", at most 255 bytes.
    public static func isGroupName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && name.utf8.count <= 255
            && name.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || ".-_".unicodeScalars.contains($0)) }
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
        // Its keychain and Core Foundation settings were confined in load, before its code was loaded.
        let data = store.data(app).path
        setenv("HOME", data, 1)
        setenv("CFFIXED_USER_HOME", data, 1)
        setenv("TMPDIR", data + "/tmp/", 1)
        // Settings: the app's own named settings, never Continuum's (moving HOME alone isn't reliable: the system's
        // settings service picks the file itself). Its app group settings are named after it too.
        let domain = HostedStore.settingsDomain(app.id)
        if let own = UserDefaults(suiteName: domain),
           let standard = class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.standard)),
           let suite = class_getInstanceMethod(UserDefaults.self, #selector(UserDefaults.init(suiteName:))) {
            typealias SuiteInit = @convention(c) (AnyObject, Selector, NSString?) -> AnyObject?
            let original = unsafeBitCast(method_getImplementation(suite), to: SuiteInit.self)
            let standardBlock: @convention(block) (AnyObject) -> UserDefaults = { _ in own }
            let suiteBlock: @convention(block) (AnyObject, NSString?) -> AnyObject? = { receiver, name in
                let mapped = name.map { HostedRuntime.isGroupName($0 as String) ? "\(domain).\($0)" : "\(domain).suite" } ?? domain
                return original(receiver, #selector(UserDefaults.init(suiteName:)), mapped as NSString)
            }
            method_setImplementation(standard, imp_implementationWithBlock(standardBlock))
            method_setImplementation(suite, imp_implementationWithBlock(suiteBlock))
        } else {
            fatalError("\(app.name)'s settings couldn't be kept apart")
        }
        #if canImport(BackgroundTasks) && os(iOS)
        // Background tasks: iOS only runs those named in Continuum's own Info.plist, and may stop an app that
        // registers any other. So a task Continuum doesn't list is answered "not available" (false), which apps
        // are written to handle; asking to schedule it then fails with an error, as it would anywhere it's off.
        let permitted = Set(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? [])
        let register = NSSelectorFromString("registerForTaskWithIdentifier:usingQueue:launchHandler:")
        if let method = class_getInstanceMethod(BGTaskScheduler.self, register) {
            typealias Register = @convention(c) (AnyObject, Selector, NSString, AnyObject?, AnyObject) -> Bool
            let original = unsafeBitCast(method_getImplementation(method), to: Register.self)
            let guarded: @convention(block) (AnyObject, NSString, AnyObject?, AnyObject) -> Bool = { scheduler, identifier, queue, handler in
                permitted.contains(identifier as String) ? original(scheduler, register, identifier, queue, handler) : false
            }
            method_setImplementation(method, imp_implementationWithBlock(guarded))
        }
        // Scheduling a task that was never registered stops the app (iOS asserts), so for one Continuum doesn't list,
        // the answer is the ordinary error instead: "not permitted".
        let submit = NSSelectorFromString("submitTaskRequest:error:")
        if let method = class_getInstanceMethod(BGTaskScheduler.self, submit) {
            typealias Submit = @convention(c) (AnyObject, Selector, BGTaskRequest, UnsafeMutablePointer<NSError?>?) -> Bool
            let original = unsafeBitCast(method_getImplementation(method), to: Submit.self)
            let guarded: @convention(block) (AnyObject, BGTaskRequest, UnsafeMutablePointer<NSError?>?) -> Bool = { scheduler, request, error in
                if permitted.contains(request.identifier) { return original(scheduler, submit, request, error) }
                error?.pointee = NSError(domain: BGTaskScheduler.errorDomain, code: BGTaskScheduler.Error.notPermitted.rawValue)
                return false
            }
            method_setImplementation(method, imp_implementationWithBlock(guarded))
        }
        #endif
        #if canImport(WebKit) && os(iOS)
        // Web views: the default store (cookies, site data) is kept by iOS under Continuum's name, the same for every
        // hosted app; each app gets its own persistent store instead, named by its id.
        if #available(iOS 17.0, *), let method = class_getClassMethod(WKWebsiteDataStore.self, NSSelectorFromString("defaultDataStore")) {
            let own = MainActor.assumeIsolated { WKWebsiteDataStore(forIdentifier: app.id) }
            let block: @convention(block) (AnyObject) -> WKWebsiteDataStore = { _ in own }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        #endif
        // App groups: each group the app asks for is a folder in its own data (it has no real group entitlement).
        let groups = URL(fileURLWithPath: data).appendingPathComponent("AppGroups", isDirectory: true)
        let groupFolder: @convention(block) (FileManager, String) -> URL? = { manager, identifier in
            guard HostedRuntime.isGroupName(identifier) else { return nil }
            let folder = groups.appendingPathComponent(identifier, isDirectory: true)
            try? manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return folder
        }
        if let method = class_getInstanceMethod(FileManager.self, #selector(FileManager.containerURL(forSecurityApplicationGroupIdentifier:))) {
            method_setImplementation(method, imp_implementationWithBlock(groupFolder))
        }
        #if canImport(UserNotifications) && canImport(UIKit)
        // Reminders: its own only; a tap on another hosted app's offers to switch to that app.
        HostedNotifications.confine(app: app.id) { other in
            MainActor.assumeIsolated { if let target = store.apps().first(where: { $0.id == other }) { ReturnControl.offerSwitch(from: app, to: target, store: store) } }
        }
        #endif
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
        // run is called on the main thread, before the app's own main.
        MainActor.assumeIsolated { ReturnControl.continuumScreen = continuumScreen }
        ReturnControl.install(app: app, store: store, demo: demo)
        #endif
        exit(loaded.main(CommandLine.argc, CommandLine.unsafeArgv))
    }
}
