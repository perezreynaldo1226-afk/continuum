// Web data (cookies, web view storage) isn't kept by path from the app's home: iOS keeps it in the real app's
// Library under Continuum's own name, so every hosted app would share one set of web logins. Only one app runs
// per launch, so at launch the data of whoever runs (a hosted app, or Continuum itself) is put in place, and the
// last owner's is put away in its own folder.
//
// A switch is two steps, each safe to repeat, recorded before it starts: first everything in place goes to the
// last owner's folder (all of it is theirs), then the new owner's is put in place. A switch cut short is finished
// at the next launch, so one owner's data never ends up in another's.

import Foundation

public struct HostedWebData: Sendable {
    public static let continuum = "continuum"
    /// What iOS keeps per app that holds web logins and site data, under Library.
    public static let parts = ["Cookies", "WebKit", "HTTPStorages", "Caches/WebKit"]

    public let library: URL
    public let stash: URL

    /// `library`: the real Library of Continuum's container. `stash`: where each owner's data is kept meanwhile.
    public init(library: URL, stash: URL) { self.library = library; self.stash = stash }

    struct State: Codable, Equatable { var owner: String; var switching: Switch? }
    struct Switch: Codable, Equatable { var from: String; var to: String; var putAway: Bool }

    var stateFile: URL { stash.appendingPathComponent("owner.json") }

    func state() -> State {
        (try? JSONDecoder().decode(State.self, from: Data(contentsOf: stateFile))) ?? State(owner: Self.continuum)
    }

    func save(_ state: State) throws {
        try FileManager.default.createDirectory(at: stash, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(state).write(to: stateFile, options: .atomic)
    }

    func folder(_ owner: String) -> URL { stash.appendingPathComponent(owner, isDirectory: true) }

    /// Whose web data is in place now.
    public var owner: String { state().switching?.to ?? state().owner }

    /// Puts `owner`'s web data in place (an app's id, or `continuum`).
    public func use(_ owner: String) throws {
        precondition(!owner.isEmpty && !owner.contains("/") && owner != "." && owner != "..")
        var current = state()
        if current.switching == nil {
            guard current.owner != owner else { return }
            current.switching = Switch(from: current.owner, to: owner, putAway: false)
            try save(current)
        }
        guard var change = current.switching else { return }
        let manager = FileManager.default
        if !change.putAway {
            for part in Self.parts {
                let live = library.appendingPathComponent(part)
                guard manager.fileExists(atPath: live.path) else { continue }
                let kept = folder(change.from).appendingPathComponent(part)
                try manager.createDirectory(at: kept.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                if manager.fileExists(atPath: kept.path) { try manager.removeItem(at: kept) }
                try manager.moveItem(at: live, to: kept)
            }
            change.putAway = true
            try save(State(owner: current.owner, switching: change))
        }
        for part in Self.parts {
            let kept = folder(change.to).appendingPathComponent(part)
            guard manager.fileExists(atPath: kept.path) else { continue }
            let live = library.appendingPathComponent(part)
            try manager.createDirectory(at: live.deletingLastPathComponent(), withIntermediateDirectories: true)
            if manager.fileExists(atPath: live.path) { try manager.removeItem(at: live) }
            try manager.moveItem(at: kept, to: live)
        }
        try save(State(owner: change.to, switching: nil))
    }

    /// An app was removed: its web data goes (put back Continuum's first if the app's is in place).
    public func forget(_ owner: String) throws {
        guard owner != Self.continuum else { return }
        if self.owner == owner { try use(Self.continuum) }
        let kept = folder(owner)
        if FileManager.default.fileExists(atPath: kept.path) { try FileManager.default.removeItem(at: kept) }
    }
}
