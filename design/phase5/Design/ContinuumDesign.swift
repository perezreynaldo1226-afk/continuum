// Continuum's shared design values (Phase 5, #65, batch 1A). Only values that are already identical everywhere they
// appear live here, so adopting this file changes no pixel. Decorative colours (app artwork, hero gradients, the
// Settings preview icons) stay where they are. New values are added only after a deliberate visual review.
//
// One copy: the five-tab prototype compiles this file once; a standalone lab passes its path to its own build.sh,
// which checks the reviewed blob (as Activity already does for ContinuumThread.swift). No lab keeps a fallback copy.

import SwiftUI

extension Color {
    /// The one action colour: buttons, links, selection, the ready Thread. Light and dark mode alike.
    static let continuumAction = Color(red: 0.05, green: 0.55, blue: 0.55)
    /// A signature that needs renewal: the expired Thread segment, the renewal banner and badge. The system orange.
    static let continuumRenewal = Color.orange
}

extension ShapeStyle where Self == Color {
    /// So `.foregroundStyle(.continuumAction)` and `.tint(.continuumAction)` read like the system colours.
    static var continuumAction: Color { Color.continuumAction }
    static var continuumRenewal: Color { Color.continuumRenewal }
}

enum ContinuumLayout {
    /// Inset from the screen edge to content, and the header's top inset, on every tab.
    static let screenInset: CGFloat = 20
}

enum ContinuumShape {
    /// App icons and icon previews: corner radius as a share of the side, with continuous corners.
    static let iconCornerRatio: CGFloat = 0.225
    static func icon(side: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: side * iconCornerRatio, style: .continuous)
    }
    /// Any other rounded surface keeps its own radius for now (12 to 24 today); this only makes the style explicit.
    static func rounded(_ radius: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: radius, style: .continuous)
    }
}
