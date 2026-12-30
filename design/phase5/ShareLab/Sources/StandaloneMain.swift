// The Share lab on its own. The combined prototype (../ContinuumApp) leaves this file out.

import SwiftUI

private let actionTint = Color(red: 0.05, green: 0.55, blue: 0.55)

@main
struct ShareLabApp: App {
    let screen: String = {
        let a = ProcessInfo.processInfo.arguments
        guard let i = a.firstIndex(of: "-screen"), i + 1 < a.count else { return "share" }
        return a[i + 1]
    }()
    var body: some Scene {
        WindowGroup {
            Group {
                switch screen {
                case "receive": Receive(known: false)
                case "receive-known": Receive(known: true)
                case "mac": MacRecovery()
                default: Share()
                }
            }
            .tint(actionTint)
        }
    }
}

