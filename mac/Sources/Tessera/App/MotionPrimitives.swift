import AppKit
import SwiftUI

/// Lightweight MainActor gate checked by AppKit `NSView` keyboard handlers
/// (`TreemapNSView`, `AppsNSTableView`) so key events never leak into the
/// background while the centered Settings modal is presented.
@MainActor
enum ModalKeyboardGate {
    static var isSettingsPresented = false
}

/// Shared motion curves aligned with `ui-guide` (`craft-laws.md` §5):
/// crisp custom ease-out `cubic-bezier(0.22, 1, 0.36, 1)` and zero rubbery overshoot.
enum TesseraMotion {
    static let emphasized = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.24)
    static let exit = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.18)
    static let snappy = Animation.spring(response: 0.22, dampingFraction: 0.88)
    static let smooth = Animation.spring(response: 0.28, dampingFraction: 0.90)
    static let quick = Animation.easeOut(duration: 0.14)
}

/// Unified 6-step product typography scale (replacing scattered 0.5pt increments).
enum TesseraFont {
    static let caption = Font.system(size: 11)
    static let meta = Font.system(size: 12)
    static let body = Font.system(size: 13)
    static let section = Font.system(size: 15, weight: .semibold)
    static let title = Font.system(size: 20, weight: .semibold)
    static let hero = Font.system(size: 28, weight: .semibold)
    static let mono = Font.system(size: 11, design: .monospaced)
}

/// Single-source subtle badge (`11pt medium`, `6×2` padding, `4pt` continuous corner).
/// Defaults to neutral ink so semantic colors remain reserved for actionable states.
struct TesseraBadge: View {
    let text: String
    var tint: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                tint == .secondary
                    ? Color.primary.opacity(0.06)
                    : tint.opacity(0.13),
                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
            )
            .foregroundStyle(tint)
            .lineLimit(1)
    }
}

/// Modern minimalist hairline progress bar (`4pt` track, solid fill, `.scaleEffect`
/// GPU transform so corner radii never squish, and an indeterminate sweep when
/// `fraction == nil`). Zero `@State` macros; honors `Reduce Motion`.
struct OperationProgressBar: View {
    let fraction: Double?
    let tint: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))

                if let fraction {
                    Rectangle()
                        .fill(tint)
                        .scaleEffect(x: max(min(fraction, 1), 0.002), y: 1, anchor: .leading)
                        .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: fraction)
                } else if reduceMotion {
                    Rectangle()
                        .fill(tint.opacity(0.4))
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0)) { context in
                        let phase = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 1.6) / 1.6
                        let eased = phase < 0.5
                            ? 2.0 * phase * phase
                            : 1.0 - pow(-2.0 * phase + 2.0, 2.0) / 2.0
                        let barWidth = proxy.size.width * 0.28
                        Rectangle()
                            .fill(tint)
                            .frame(width: barWidth)
                            .offset(x: (proxy.size.width + barWidth) * eased - barWidth)
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 4)
    }
}

/// Sleek, modern, left-aligned operation progress block inspired by Linear & Finder:
/// single bright `28pt` numeric focal point, hairline progress track, tabular step
/// counter, and quiet current-target line. Zero retro glow halos or pulsing rings.
struct OperationProgressView: View {
    let primaryMetric: String
    let primaryNumericValue: Double
    let subtitle: String
    let statusText: String
    let countText: String?
    let currentItem: String
    let fraction: Double?
    let tint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 24)
            Spacer(minLength: 0)

            VStack(alignment: .leading, spacing: 0) {
                Text(primaryMetric)
                    .font(TesseraFont.hero)
                    .monospacedDigit()
                    .foregroundStyle(.primary)
                    .contentTransition(reduceMotion ? .identity : .numericText(value: primaryNumericValue))
                    .animation(reduceMotion ? nil : TesseraMotion.emphasized, value: primaryNumericValue)

                Text(subtitle)
                    .font(TesseraFont.meta)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)

                OperationProgressBar(fraction: fraction, tint: tint)
                    .padding(.top, 16)

                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(statusText)
                        .font(TesseraFont.meta)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if let countText {
                        Text(countText)
                            .font(TesseraFont.meta)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.top, 8)

                Text(currentItem.isEmpty ? " " : currentItem)
                    .font(TesseraFont.mono)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.top, 4)
            }
            .frame(width: 400, alignment: .leading)

            Spacer(minLength: 24)
            Spacer(minLength: 0)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Subtle physical press scale for icon buttons, rows, and primary controls
/// without requiring SwiftUI `@State` macros.
struct TactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.97
    var pressedOpacity: Double = 0.86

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
