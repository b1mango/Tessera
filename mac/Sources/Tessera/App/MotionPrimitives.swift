import AppKit
import SwiftUI

/// Lightweight MainActor gate checked by AppKit `NSView` keyboard handlers
/// (`TreemapNSView`, `AppsNSTableView`) so key events never leak into the
/// blurred background while the centered Settings modal is presented.
@MainActor
enum ModalKeyboardGate {
    static var isSettingsPresented = false
}

/// Shared motion curves tuned for native macOS utility interactions:
/// crisp, responsive, and free of rubbery overshoot.
enum TesseraMotion {
    static let snappy = Animation.spring(response: 0.24, dampingFraction: 0.86)
    static let smooth = Animation.spring(response: 0.30, dampingFraction: 0.90)
    static let quick = Animation.easeOut(duration: 0.14)
}

/// Subtle physical press scale for icon buttons, rows, and primary controls
/// without requiring SwiftUI `@State` macros.
struct TactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.96
    var pressedOpacity: Double = 0.84

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? pressedScale : 1.0)
            .opacity(configuration.isPressed ? pressedOpacity : 1.0)
            .animation(TesseraMotion.quick, value: configuration.isPressed)
    }
}

/// Native macOS vibrancy surface for modal overlays.
struct VisualEffectSurface: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    init(
        material: NSVisualEffectView.Material = .hudWindow,
        blendingMode: NSVisualEffectView.BlendingMode = .withinWindow
    ) {
        self.material = material
        self.blendingMode = blendingMode
    }

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
    }
}
