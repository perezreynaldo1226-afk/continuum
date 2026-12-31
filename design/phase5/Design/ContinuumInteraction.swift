// How Continuum's own controls respond to touch (Phase 5, #65, batch 1B). System buttons, lists, menus and sheets
// already do this natively; these are only for custom surfaces such as app tiles and text-only buttons.
// A separate file from ContinuumDesign.swift, so that file's reviewed blob stays the same.

import SwiftUI

/// Press feedback for custom tappable surfaces. The style only says "pressed"; the artwork that knows its own shape
/// shows it, as app icons darken on the Home Screen (see `continuumPressedDim`). The action fires on release like any
/// button, nothing waits for an animation, and quick presses retarget at once. At rest nothing is added, so a surface
/// draws exactly as it did before: a scale effect, even at 1, changes how edges are antialiased, so none is used.
struct ContinuumPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .environment(\.continuumIsPressed, configuration.isPressed)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct PressedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// True while the enclosing ContinuumPressStyle button is held down.
    var continuumIsPressed: Bool {
        get { self[PressedKey.self] }
        set { self[PressedKey.self] = newValue }
    }
}

/// Darkens a shape while its button is held, like an app icon on the Home Screen. Not motion, so Reduce Motion
/// needs no alternative. Invisible at rest.
struct ContinuumPressedDim<S: Shape>: ViewModifier {
    let shape: S
    @Environment(\.continuumIsPressed) private var pressed
    func body(content: Content) -> some View {
        content.overlay { shape.fill(Color.black.opacity(pressed ? 0.28 : 0)).allowsHitTesting(false) }
    }
}

extension View {
    /// See ContinuumPressedDim.
    func continuumPressedDim<S: Shape>(_ shape: S) -> some View { modifier(ContinuumPressedDim(shape: shape)) }

    /// Inside a button's label: transparent padding that counts for touches and for VoiceOver and Switch Control.
    /// Pair it with `continuumKeepLayout` on the button with the same amounts, so nothing around it moves.
    func continuumTouchArea(horizontal: CGFloat = 0, vertical: CGFloat = 0) -> some View {
        padding(.horizontal, horizontal).padding(.vertical, vertical).contentShape(Rectangle())
    }
    /// On the button: gives back the padding added by `continuumTouchArea`, so layout and drawing are unchanged.
    func continuumKeepLayout(horizontal: CGFloat = 0, vertical: CGFloat = 0) -> some View {
        padding(.horizontal, -horizontal).padding(.vertical, -vertical)
    }

    /// A half-height sheet, full height at accessibility text sizes, where half a screen can't hold its text.
    func continuumSheetHeight() -> some View { modifier(ContinuumSheetHeight()) }

    /// Lays a sheet's content out as it is when it fits; scrolls it only when it doesn't (large text, small screens).
    func continuumFitsOrScrolls() -> some View {
        ViewThatFits(in: .vertical) { self; ScrollView { self } }
    }
}

struct ContinuumSheetHeight: ViewModifier {
    @Environment(\.dynamicTypeSize) private var size
    func body(content: Content) -> some View {
        content.presentationDetents(size.isAccessibilitySize ? [.large] : [.medium])
    }
}
