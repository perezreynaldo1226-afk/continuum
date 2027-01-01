// Continuum Next — LibraryUI: Shared Phase 5 design tokens & accessibility helpers.
// Adapted from `design/phase5/Design/ContinuumDesign.swift` for iOS 16+ and macOS 13+.

import SwiftUI

extension Color {
    /// Primary interactive action color (light & dark mode).
    static let continuumAction = Color(red: 0.05, green: 0.55, blue: 0.55)
    /// Renewal warning / attention color.
    static let continuumRenewal = Color.orange
}

extension ShapeStyle where Self == Color {
    static var continuumAction: Color { Color.continuumAction }
    static var continuumRenewal: Color { Color.continuumRenewal }
}

enum LibraryLayout {
    static let screenInset: CGFloat = 20
    static let iconCornerRatio: CGFloat = 0.225
    static let minTouchSide: CGFloat = 44

    static func iconShape(side: CGFloat) -> RoundedRectangle {
        RoundedRectangle(cornerRadius: side * iconCornerRatio, style: .continuous)
    }
}

extension View {
    /// Ensures at least a 44x44 pt hit target for interactive controls.
    func libraryMinTouchTarget() -> some View {
        frame(minWidth: LibraryLayout.minTouchSide, minHeight: LibraryLayout.minTouchSide)
    }
}
