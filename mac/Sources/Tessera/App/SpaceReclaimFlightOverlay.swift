import AppKit
import Observation
import SwiftUI

/// Impact payload delivered to the bottom-left `CapacityBar` the instant the
/// flying light filament reaches the bar's filled boundary.
struct CapacityBarImpact: Equatable, Sendable {
    let id: UInt64
    let freedBytes: UInt64
    let permanent: Bool
    let deliveredAt: Date
}

/// Arc-length parameterized cubic Bézier helper so the luminous filament glides
/// at a true, silky perceptual velocity along its curve (never speeding up or
/// stalling across uneven control handles).
struct CubicArcSampler: Sendable {
    let start: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
    private let samples: [CGPoint]
    private let cumulativeLengths: [CGFloat]
    let totalLength: CGFloat

    init(start: CGPoint, end: CGPoint, segments: Int = 64) {
        self.start = start
        self.end = end

        let dx = end.x - start.x
        let dy = end.y - start.y
        // Lift gently upward-left out of the result sheet, then sweep smoothly
        // into the capacity bar at a calm shallow landing angle.
        let liftY = max(44, min(92, abs(dy) * 0.22))
        let landY = max(26, min(68, abs(dy) * 0.14))
        let c1 = CGPoint(x: start.x + dx * 0.22, y: start.y - liftY)
        let c2 = CGPoint(x: end.x - dx * 0.24, y: end.y - landY)
        self.control1 = c1
        self.control2 = c2

        let count = max(8, segments)
        var pts: [CGPoint] = []
        pts.reserveCapacity(count + 1)
        var lens: [CGFloat] = []
        lens.reserveCapacity(count + 1)

        var running: CGFloat = 0
        for i in 0...count {
            let t = CGFloat(i) / CGFloat(count)
            let p = Self.rawPoint(t: t, p0: start, p1: c1, p2: c2, p3: end)
            if let prev = pts.last {
                running += hypot(p.x - prev.x, p.y - prev.y)
            }
            pts.append(p)
            lens.append(running)
        }
        self.samples = pts
        self.cumulativeLengths = lens
        self.totalLength = max(running, 1)
    }

    private static func rawPoint(t: CGFloat, p0: CGPoint, p1: CGPoint, p2: CGPoint, p3: CGPoint) -> CGPoint {
        let u = 1 - t
        let uu = u * u
        let tt = t * t
        let uuu = uu * u
        let ttt = tt * t
        let x = uuu * p0.x + 3 * uu * t * p1.x + 3 * u * tt * p2.x + ttt * p3.x
        let y = uuu * p0.y + 3 * uu * t * p1.y + 3 * u * tt * p2.y + ttt * p3.y
        return CGPoint(x: x, y: y)
    }

    /// Evaluates position at normalized arc length `s` in `[0, 1]`.
    func point(atArcFraction s: CGFloat) -> CGPoint {
        let clamped = min(max(s, 0), 1)
        if clamped <= 0 { return start }
        if clamped >= 1 { return end }
        let targetLen = clamped * totalLength

        var lo = 0
        var hi = cumulativeLengths.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if cumulativeLengths[mid] <= targetLen {
                lo = mid
            } else {
                hi = mid
            }
        }
        let segLen = max(cumulativeLengths[hi] - cumulativeLengths[lo], 0.0001)
        let localT = (targetLen - cumulativeLengths[lo]) / segLen
        let a = samples[lo]
        let b = samples[hi]
        return CGPoint(x: a.x + (b.x - a.x) * localT, y: a.y + (b.y - a.y) * localT)
    }

    /// Unit tangent vector at normalized arc length `s`.
    func tangent(atArcFraction s: CGFloat) -> CGVector {
        let eps: CGFloat = 0.012
        let a = point(atArcFraction: max(0, s - eps))
        let b = point(atArcFraction: min(1, s + eps))
        let vx = b.x - a.x
        let vy = b.y - a.y
        let mag = max(hypot(vx, vy), 0.0001)
        return CGVector(dx: vx / mag, dy: vy / mag)
    }

    /// Smooth ease-out curve aligned with `TesseraMotion.emphasized` (`cubic-bezier(0.22, 1, 0.36, 1)`).
    static func easeOutSilk(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        // Analytic cubic-bezier approximation matching (0.22, 1.0, 0.36, 1.0)
        // with swift graceful departure and velvet arrival.
        return 1.0 - pow(1.0 - t, 3.15)
    }
}

/// Coordinates the cross-sheet luminous filament flight from the uninstall / clean
/// result sheet into the sidebar's bottom-left `CapacityBar`.
/// Zero CPU and zero window allocation when idle; creates a transient borderless
/// click-through child window only for the ~0.85s flight.
@MainActor
@Observable
final class SpaceReclaimFlightCoordinator {
    /// Non-nil while the bottom-left capacity bar is displaying its post-impact
    /// shimmer and freed-space micro badge.
    private(set) var activeImpact: CapacityBarImpact?
    /// True strictly during the ~0.48s shimmer sweep so `CapacityBar` mounts
    /// `TimelineView` only for that brief window (0% idle CPU afterward).
    private(set) var isBarShimmering = false
    /// Controls the badge fade-out independently so the bar shimmer and badge
    /// linger follow distinct durations.
    private(set) var showsImpactBadge = false

    @ObservationIgnored weak var capacityBarView: NSView?
    @ObservationIgnored var usedFractionProvider: (@MainActor () -> Double)?
    @ObservationIgnored var onImpact: (@MainActor () -> Void)?

    @ObservationIgnored private var overlayWindow: NSWindow?
    @ObservationIgnored private weak var attachedParentWindow: NSWindow?
    @ObservationIgnored private var flightSequence: UInt64 = 0
    @ObservationIgnored private var impactTask: Task<Void, Never>?
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var shimmerStopTask: Task<Void, Never>?
    @ObservationIgnored private var badgeDismissTask: Task<Void, Never>?

    static let flightDuration: TimeInterval = 0.54
    static let totalOverlayDuration: TimeInterval = 0.86

    func trigger(freedBytes: UInt64, permanent: Bool, sourceScreenPoint: CGPoint? = nil) {
        guard freedBytes > 0 else { return }

        flightSequence &+= 1
        let seq = flightSequence
        cancelActiveOverlay()

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            deliverImpact(seq: seq, freedBytes: freedBytes, permanent: permanent)
            return
        }

        guard let mainWindow = capacityBarView?.window ?? NSApp?.mainWindow ?? NSApp?.keyWindow else {
            deliverImpact(seq: seq, freedBytes: freedBytes, permanent: permanent)
            return
        }

        let sheetWindow = mainWindow.attachedSheet
        let startScreen: CGPoint =
            if let explicit = sourceScreenPoint {
                explicit
            } else if let sheet = sheetWindow {
                // Emerge right from the hero "已移入废纸篓（释放 X.XX GB）" line in the sheet.
                CGPoint(x: sheet.frame.minX + sheet.frame.width * 0.40, y: sheet.frame.maxY - 42)
            } else {
                CGPoint(x: mainWindow.frame.midX, y: mainWindow.frame.midY + mainWindow.frame.height * 0.14)
            }

        let usedFraction = min(max(usedFractionProvider?() ?? 0.55, 0.06), 0.98)
        let endScreen: CGPoint
        if let barView = capacityBarView,
            let barWindow = barView.window,
            !barView.visibleRect.isEmpty
        {
            let inWindow = barView.convert(barView.bounds, to: nil)
            let onScreen = barWindow.convertToScreen(inWindow)
            endScreen = CGPoint(
                x: onScreen.minX + max(6, onScreen.width * CGFloat(usedFraction)),
                y: onScreen.midY
            )
        } else {
            // Fallback when the sidebar is collapsed.
            endScreen = CGPoint(x: mainWindow.frame.minX + 54, y: mainWindow.frame.minY + 52)
        }

        // Union main window + sheet frame with breathing room so the lifted arc never clips.
        var overlayFrame = mainWindow.frame
        if let sheet = sheetWindow {
            overlayFrame = overlayFrame.union(sheet.frame)
        }
        overlayFrame = overlayFrame.insetBy(dx: -24, dy: -24)

        let startLocal = CGPoint(x: startScreen.x - overlayFrame.minX, y: overlayFrame.maxY - startScreen.y)
        let endLocal = CGPoint(x: endScreen.x - overlayFrame.minX, y: overlayFrame.maxY - endScreen.y)

        let window = NSWindow(
            contentRect: overlayFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.transient, .ignoresCycle, .fullScreenAuxiliary]
        // Float cleanly above BOTH the main window AND its attached .sheet, while
        // remaining attached to mainWindow so closing the sheet mid-flight never cuts it off.
        let topLevel = max(mainWindow.level.rawValue, sheetWindow?.level.rawValue ?? mainWindow.level.rawValue)
        window.level = NSWindow.Level(rawValue: topLevel + 1)

        let sampler = CubicArcSampler(start: startLocal, end: endLocal)
        let startedAt = Date()
        let contentView = SpaceReclaimFlightCanvasView(
            sampler: sampler,
            startedAt: startedAt,
            flightDuration: Self.flightDuration,
            totalDuration: Self.totalOverlayDuration,
            seed: seq
        )
        let hosting = NSHostingView(rootView: contentView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView = hosting

        mainWindow.addChildWindow(window, ordered: .above)
        window.orderFront(nil)
        self.overlayWindow = window
        self.attachedParentWindow = mainWindow

        impactTask = Task { [weak self] in
            let impactNanos = UInt64((Self.flightDuration - 0.02) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: impactNanos)
            guard !Task.isCancelled, let self, self.flightSequence == seq else { return }
            self.deliverImpact(seq: seq, freedBytes: freedBytes, permanent: permanent)
        }

        cleanupTask = Task { [weak self] in
            let endNanos = UInt64((Self.totalOverlayDuration + 0.04) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: endNanos)
            guard !Task.isCancelled, let self, self.flightSequence == seq else { return }
            self.cancelActiveOverlay()
        }
    }

    func cancelAll() {
        flightSequence &+= 1
        cancelActiveOverlay()
        shimmerStopTask?.cancel()
        shimmerStopTask = nil
        badgeDismissTask?.cancel()
        badgeDismissTask = nil
        isBarShimmering = false
        showsImpactBadge = false
        activeImpact = nil
    }

    private func deliverImpact(seq: UInt64, freedBytes: UInt64, permanent: Bool) {
        let impact = CapacityBarImpact(
            id: seq,
            freedBytes: freedBytes,
            permanent: permanent,
            deliveredAt: Date()
        )
        activeImpact = impact
        isBarShimmering = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        showsImpactBadge = true
        onImpact?()

        shimmerStopTask?.cancel()
        if isBarShimmering {
            shimmerStopTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 480_000_000)
                guard !Task.isCancelled, let self, self.activeImpact?.id == seq else { return }
                self.isBarShimmering = false
            }
        }

        badgeDismissTask?.cancel()
        badgeDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self, self.activeImpact?.id == seq else { return }
            withAnimation(TesseraMotion.exit) {
                self.showsImpactBadge = false
            }
            try? await Task.sleep(nanoseconds: 260_000_000)
            guard !Task.isCancelled, self.activeImpact?.id == seq else { return }
            self.activeImpact = nil
        }
    }

    private func cancelActiveOverlay() {
        impactTask?.cancel()
        impactTask = nil
        cleanupTask?.cancel()
        cleanupTask = nil
        if let window = overlayWindow {
            attachedParentWindow?.removeChildWindow(window)
            window.orderOut(nil)
            overlayWindow = nil
        }
        attachedParentWindow = nil
    }
}

/// Captures the live `NSView` backing the sidebar's `CapacityBar` so the flight
/// endpoint always tracks window resizes, sidebar width changes, and multi-display moves.
struct CapacityBarAnchorView: NSViewRepresentable {
    let coordinator: SpaceReclaimFlightCoordinator

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        coordinator.capacityBarView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        coordinator.capacityBarView = nsView
    }
}

/// Scheme A: Tapered luminous filament with subtle optical tail dust, drawn at
/// up to 120Hz via SwiftUI `Canvas` with zero `@State` macros.
private struct SpaceReclaimFlightCanvasView: View {
    let sampler: CubicArcSampler
    let startedAt: Date
    let flightDuration: TimeInterval
    let totalDuration: TimeInterval
    let seed: UInt64

    @Environment(\.colorScheme) private var colorScheme

    private struct DustMote {
        let triggerArc: Double
        let normalDrift: CGFloat
        let tangentDrag: CGFloat
        let radius: CGFloat
        let lifetime: TimeInterval
    }

    /// 5 calm, deterministic micro-motes; only 2–3 are visible simultaneously.
    private var dustMotes: [DustMote] {
        let flip: CGFloat = (seed % 2 == 0) ? 1 : -1
        return [
            DustMote(triggerArc: 0.16, normalDrift: 7.5 * flip, tangentDrag: 8, radius: 1.5, lifetime: 0.19),
            DustMote(triggerArc: 0.30, normalDrift: -9.0 * flip, tangentDrag: 10, radius: 1.8, lifetime: 0.21),
            DustMote(triggerArc: 0.45, normalDrift: 6.5 * flip, tangentDrag: 9, radius: 1.4, lifetime: 0.18),
            DustMote(triggerArc: 0.60, normalDrift: -8.0 * flip, tangentDrag: 11, radius: 1.6, lifetime: 0.20),
            DustMote(triggerArc: 0.74, normalDrift: 5.5 * flip, tangentDrag: 7, radius: 1.3, lifetime: 0.17),
        ]
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 120.0)) { context in
            let elapsed = max(0, context.date.timeIntervalSince(startedAt))
            Canvas { ctx, _ in
                guard elapsed <= totalDuration else { return }
                drawFrame(in: &ctx, elapsed: elapsed)
            }
            .allowsHitTesting(false)
        }
        .ignoresSafeArea()
    }

    private func drawFrame(in ctx: inout GraphicsContext, elapsed: TimeInterval) {
        let isDark = colorScheme == .dark
        let accent = Color.accentColor
        let highlightCore = Color.white

        // 1. Ignition bloom at the origin (0.00s -> 0.16s).
        if elapsed < 0.16 {
            let p = elapsed / 0.16
            let alpha = (1.0 - p) * (isDark ? 0.55 : 0.40)
            let radius: CGFloat = 5 + CGFloat(p) * 14
            let rect = CGRect(
                x: sampler.start.x - radius,
                y: sampler.start.y - radius,
                width: radius * 2,
                height: radius * 2
            )
            ctx.fill(
                Path(ellipseIn: rect),
                with: .radialGradient(
                    Gradient(colors: [
                        highlightCore.opacity(alpha * 0.9),
                        accent.opacity(alpha * 0.55),
                        accent.opacity(0),
                    ]),
                    center: sampler.start,
                    startRadius: 0,
                    endRadius: radius
                )
            )
        }

        // 2. Head & tail arc progress along the cubic curve.
        let headProgress = min(elapsed / flightDuration, 1.0)
        let headS = CubicArcSampler.easeOutSilk(headProgress)

        let trailSpan = 0.30
        let tailS: Double
        if elapsed <= flightDuration {
            tailS = max(0, headS - trailSpan)
        } else {
            // Smoothly reel the remaining ribbon into the progress bar endpoint.
            let absorbDuration = 0.16
            let absorbP = min((elapsed - flightDuration) / absorbDuration, 1.0)
            let easedAbsorb = CubicArcSampler.easeOutSilk(absorbP)
            let baseTail = max(0, 1.0 - trailSpan)
            tailS = baseTail + (1.0 - baseTail) * easedAbsorb
        }

        // 3. Tapered 3-layer luminous ribbon (outer atmospheric sheath + satin body + white hairline core).
        let span = headS - tailS
        if span > 0.004 {
            let steps = 28
            let sheathGain: Double = isDark ? 0.28 : 0.20
            let bodyGain: Double = isDark ? 0.90 : 0.80
            let coreGain: Double = isDark ? 0.96 : 0.88

            for i in 0..<steps {
                let f0 = Double(i) / Double(steps)
                let f1 = Double(i + 1) / Double(steps)
                let s0 = tailS + span * f0
                let s1 = tailS + span * f1
                let p0 = sampler.point(atArcFraction: CGFloat(s0))
                let p1 = sampler.point(atArcFraction: CGFloat(s1))

                var seg = Path()
                seg.move(to: p0)
                seg.addLine(to: p1)

                let midF = (f0 + f1) * 0.5
                let fade = pow(midF, 1.75)

                // Soft outer sheath
                ctx.stroke(
                    seg,
                    with: .color(accent.opacity(fade * sheathGain)),
                    style: StrokeStyle(lineWidth: 1.0 + CGFloat(midF) * 6.8, lineCap: .round)
                )
                // Satin luminous body
                ctx.stroke(
                    seg,
                    with: .color(accent.opacity(fade * bodyGain)),
                    style: StrokeStyle(lineWidth: 0.6 + CGFloat(midF) * 2.8, lineCap: .round)
                )
                // Incandescent inner hairline core (brightest near the leading tip)
                let coreFade = pow(midF, 2.3)
                ctx.stroke(
                    seg,
                    with: .color(highlightCore.opacity(coreFade * coreGain)),
                    style: StrokeStyle(lineWidth: 0.25 + CGFloat(midF) * 1.15, lineCap: .round)
                )
            }
        }

        // 4. Leading jewel head (fades cleanly as it merges into the bar).
        if elapsed < flightDuration + 0.06 {
            let headAlpha = elapsed <= flightDuration
                ? 1.0
                : max(0, 1.0 - (elapsed - flightDuration) / 0.06)
            let headPt = sampler.point(atArcFraction: CGFloat(headS))
            let haloRadius: CGFloat = isDark ? 12.5 : 10.5
            let haloRect = CGRect(
                x: headPt.x - haloRadius,
                y: headPt.y - haloRadius,
                width: haloRadius * 2,
                height: haloRadius * 2
            )
            ctx.fill(
                Path(ellipseIn: haloRect),
                with: .radialGradient(
                    Gradient(colors: [
                        highlightCore.opacity(0.95 * headAlpha),
                        accent.opacity((isDark ? 0.65 : 0.52) * headAlpha),
                        accent.opacity(0),
                    ]),
                    center: headPt,
                    startRadius: 0.5,
                    endRadius: haloRadius
                )
            )
            let coreRadius: CGFloat = 2.2
            let coreRect = CGRect(
                x: headPt.x - coreRadius,
                y: headPt.y - coreRadius,
                width: coreRadius * 2,
                height: coreRadius * 2
            )
            ctx.fill(Path(ellipseIn: coreRect), with: .color(highlightCore.opacity(0.98 * headAlpha)))
        }

        // 5. Micro tail dust: 2–3 whisper-quiet optical motes shedding off the ribbon.
        for mote in dustMotes {
            // Invert easeOutSilk(t) = 1 - (1 - t)^3.15 -> t = 1 - (1 - s)^(1/3.15)
            let spawnTime = (1.0 - pow(max(0.0001, 1.0 - mote.triggerArc), 1.0 / 3.15)) * flightDuration
            let age = elapsed - spawnTime
            guard age >= 0 && age <= mote.lifetime else { continue }
            let p = age / mote.lifetime
            let drift = CGFloat(CubicArcSampler.easeOutSilk(p))
            let origin = sampler.point(atArcFraction: CGFloat(mote.triggerArc))
            let tan = sampler.tangent(atArcFraction: CGFloat(mote.triggerArc))
            let norm = CGVector(dx: -tan.dy, dy: tan.dx)

            let pos = CGPoint(
                x: origin.x + norm.dx * mote.normalDrift * drift - tan.dx * mote.tangentDrag * drift,
                y: origin.y + norm.dy * mote.normalDrift * drift - tan.dy * mote.tangentDrag * drift
            )
            let alpha = (1.0 - p) * (1.0 - p) * (isDark ? 0.78 : 0.62)
            let r = max(0.45, mote.radius * CGFloat(1.0 - p * 0.65))
            let rect = CGRect(x: pos.x - r, y: pos.y - r, width: r * 2, height: r * 2)
            ctx.fill(Path(ellipseIn: rect), with: .color(highlightCore.opacity(alpha)))
            let glowR = r * 2.4
            let glowRect = CGRect(x: pos.x - glowR, y: pos.y - glowR, width: glowR * 2, height: glowR * 2)
            ctx.fill(Path(ellipseIn: glowRect), with: .color(accent.opacity(alpha * 0.45)))
        }

        // 6. Horizontal impact ripple along the CapacityBar axis when the light lands.
        let impactStart = flightDuration - 0.02
        if elapsed >= impactStart {
            let impactP = min((elapsed - impactStart) / (totalDuration - impactStart), 1.0)
            let eased = CubicArcSampler.easeOutSilk(impactP)
            let fade = pow(1.0 - impactP, 1.6)
            let width: CGFloat = 14 + CGFloat(eased) * 56
            let height: CGFloat = 5.5 + CGFloat(eased) * 4.5
            let rippleRect = CGRect(
                x: sampler.end.x - width * 0.5,
                y: sampler.end.y - height * 0.5,
                width: width,
                height: height
            )
            ctx.fill(
                Path(roundedRect: rippleRect, cornerRadius: height * 0.5),
                with: .radialGradient(
                    Gradient(colors: [
                        highlightCore.opacity(0.85 * fade),
                        accent.opacity((isDark ? 0.55 : 0.42) * fade),
                        accent.opacity(0),
                    ]),
                    center: sampler.end,
                    startRadius: 1,
                    endRadius: width * 0.5
                )
            )
        }
    }
}
