// The Advanced lab on its own. The combined prototype (../ContinuumApp) leaves this file out.

import SwiftUI

@main
struct AdvancedLabApp: App {
    var body: some Scene {
        WindowGroup {
            let a = ProcessInfo.processInfo.arguments
            let start = a.firstIndex(of: "-screen").flatMap { $0 + 1 < a.count ? AdvancedPage(rawValue: a[$0 + 1]) : nil }
            Advanced(start: start).tint(Color(red: 0.05, green: 0.55, blue: 0.55))
        }
    }
}
