import AppKit
import Observation
import SwiftUI

/// Impact payload delivered to the bottom-left `CapacityBar` as the leading wave
/// of the starlight particle stream pours into the bar's filled boundary.
struct CapacityBarImpact: Equatable, Sendable {
    let id: UInt64
    let freedBytes: UInt64
    let permanent: Bool
    let deliveredAt: Date
}

/// Arc-length parameterized cubic Bézier helper so particles glide at a silky
/// perceptual velocity along the flight curve.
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
        // down into the capacity bar at a poised landing angle.
        let liftY = max(50, min(104, abs(dy) * 0.24))
        let landY = max(28, min(72, abs(dy) * 0.15))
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
        return 1.0 - pow(1.0 - t, 3.0)
    }

    /// Gentle ease-in-out glide for starlight stream particles (organic swell & deceleration).
    static func easeInOutStar(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        // Blended fast-launch + silky ease-out landing.
        let out = 1.0 - pow(1.0 - t, 2.75)
        let smooth = t * t * (3.0 - 2.0 * t)
        return out * 0.72 + smooth * 0.28
    }
}

/// Coordinates the cross-sheet starlight particle stream from the uninstall / clean
/// result sheet into the sidebar's bottom-left `CapacityBar`.
/// Zero CPU and zero window allocation when idle; creates a transient borderless
/// click-through child window only for the ~1.15s starlight stream.
@MainActor
@Observable
final class SpaceReclaimFlightCoordinator {
    /// Non-nil while the bottom-left capacity bar is displaying its post-impact
    /// starlight shimmer and freed-space micro badge.
    private(set) var activeImpact: CapacityBarImpact?
    /// True strictly during the ~0.62s shimmer sweep so `CapacityBar` mounts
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

    /// Time when the leading star cluster lands on the capacity bar.
    static let leadArrivalTime: TimeInterval = 0.50
    /// Total lifetime of the transparent overlay window before automatic disposal.
    static let totalOverlayDuration: TimeInterval = 1.14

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

        let usedFraction = min(max(usedFractionProvider?() ?? 0.55, 0), 1)
        let endScreen: CGPoint
        if let barView = capacityBarView,
            let barWindow = barView.window,
            !barView.visibleRect.isEmpty
        {
            let inWindow = barView.convert(barView.bounds, to: nil)
            let onScreen = barWindow.convertToScreen(inWindow)
            endScreen = CGPoint(
                x: onScreen.minX + max(3, onScreen.width * CGFloat(usedFraction)),
                y: onScreen.midY
            )
        } else {
            endScreen = CGPoint(x: mainWindow.frame.minX + 54, y: mainWindow.frame.minY + 52)
        }

        var overlayFrame = mainWindow.frame
        if let sheet = sheetWindow {
            overlayFrame = overlayFrame.union(sheet.frame)
        }
        overlayFrame = overlayFrame.insetBy(dx: -36, dy: -36)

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
        let parent = sheetWindow ?? mainWindow

        let sampler = CubicArcSampler(start: startLocal, end: endLocal)
        let contentView = StarlightStreamCanvasView(
            sampler: sampler,
            startedAt: Date(),
            totalDuration: Self.totalOverlayDuration,
            seed: seq
        )
        let hosting = NSHostingView(rootView: contentView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        window.contentView = hosting

        // AppKit inherits the parent’s level. A child of the document window
        // sorts behind its attached sheet even when ordered above the document.
        parent.addChildWindow(window, ordered: .above)
        window.orderFront(nil)
        self.overlayWindow = window
        self.attachedParentWindow = parent

        impactTask = Task { [weak self] in
            let impactNanos = UInt64(Self.leadArrivalTime * 1_000_000_000)
            try? await Task.sleep(nanoseconds: impactNanos)
            guard !Task.isCancelled, let self, self.flightSequence == seq else { return }
            self.deliverImpact(seq: seq, freedBytes: freedBytes, permanent: permanent)
        }

        cleanupTask = Task { [weak self] in
            let endNanos = UInt64((Self.totalOverlayDuration + 0.05) * 1_000_000_000)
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
                try? await Task.sleep(nanoseconds: 640_000_000)
                guard !Task.isCancelled, let self, self.activeImpact?.id == seq else { return }
                self.isBarShimmering = false
            }
        }

        badgeDismissTask?.cancel()
        badgeDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_100_000_000)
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

// MARK: - Starlight Particle Stream Canvas (星辰粒子流)

private struct StarlightPRNG {
    private var state: UInt64

    init(seed: UInt64) {
        self.state = seed &+ 0x9E37_79B9_7F4A_7C15
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double {
        Double(next() >> 11) / Double(1 << 53)
    }

    mutating func range(_ lo: Double, _ hi: Double) -> Double {
        lo + (hi - lo) * unit()
    }
}

/// Atmospheric Starlight Particle Stream rendered at up to 120Hz via SwiftUI `Canvas`.
/// Precomputes every particle deterministically at init so each frame does zero heap
/// allocations and delivers refined celestial aesthetics in both Light and Dark modes.
private struct StarlightStreamCanvasView: View {
    let sampler: CubicArcSampler
    let startedAt: Date
    let totalDuration: TimeInterval
    private let streamStars: [StreamStar]
    private let ambientDust: [DriftingStardust]
    private let impactSparks: [ImpactSpark]

    @Environment(\.colorScheme) private var colorScheme

    private enum StarHue: Int, CaseIterable {
        case sky = 0       // Glacier Sky Cyan
        case aurora = 1    // Aurora Teal
        case indigo = 2    // Twilight Indigo
        case violet = 3    // Nebula Lavender
        case champagne = 4 // Warm Starlight Gold
    }

    private struct StreamStar {
        let delay: TimeInterval
        let duration: TimeInterval
        let ribbonAmplitude: CGFloat
        let waveFrequency: Double
        let wavePhase: Double
        let radius: CGFloat
        let streakLength: CGFloat
        let hue: StarHue
        let isHeroFlare: Bool
        let twinkleFreq: Double
        let twinklePhase: Double
        let rotationOffset: Double
    }

    private struct DriftingStardust {
        let spawnTime: TimeInterval
        let lifetime: TimeInterval
        let originArc: CGFloat
        let normalDrift: CGFloat
        let tangentDrag: CGFloat
        let radius: CGFloat
        let hue: StarHue
        let twinkleFreq: Double
        let twinklePhase: Double
    }

    private struct ImpactSpark {
        let triggerTime: TimeInterval
        let lifetime: TimeInterval
        let velocityX: CGFloat
        let velocityY: CGFloat
        let radius: CGFloat
        let hue: StarHue
    }

    init(sampler: CubicArcSampler, startedAt: Date, totalDuration: TimeInterval, seed: UInt64) {
        self.sampler = sampler
        self.startedAt = startedAt
        self.totalDuration = totalDuration

        var rng = StarlightPRNG(seed: seed ^ 0x51A7_E9C3_B01F_4D2A)
        func pickHue(_ r: inout StarlightPRNG) -> StarHue {
            let roll = r.unit()
            if roll < 0.30 { return .sky }
            if roll < 0.50 { return .aurora }
            if roll < 0.72 { return .indigo }
            if roll < 0.88 { return .violet }
            return .champagne
        }

        // 1. 42 curated starlight particles forming a graceful celestial river:
        //    6 leading/mid hero 4-point star flares + 36 shimmering star beads.
        var stars: [StreamStar] = []
        stars.reserveCapacity(42)
        for i in 0..<42 {
            let isHero = i < 6
            let frac = Double(i) / 41.0
            let delay: TimeInterval = isHero
                ? Double(i) * 0.042 + rng.range(0, 0.015)
                : pow(frac, 0.88) * 0.34 + rng.range(0, 0.03)
            let duration: TimeInterval = isHero
                ? rng.range(0.49, 0.57)
                : rng.range(0.48, 0.64)
            let sign: CGFloat = (i % 2 == 0) ? 1 : -1
            let amp: CGFloat = isHero
                ? CGFloat(rng.range(4, 11)) * sign
                : CGFloat(rng.range(5, 22)) * sign
            stars.append(
                StreamStar(
                    delay: delay,
                    duration: duration,
                    ribbonAmplitude: amp,
                    waveFrequency: rng.range(1.6, 3.2),
                    wavePhase: rng.range(0, .pi * 2),
                    radius: isHero ? CGFloat(rng.range(2.2, 3.0)) : CGFloat(rng.range(1.05, 2.35)),
                    streakLength: isHero ? CGFloat(rng.range(9, 14)) : CGFloat(rng.range(4, 9.5)),
                    hue: isHero && i == 0 ? .sky : pickHue(&rng),
                    isHeroFlare: isHero,
                    twinkleFreq: rng.range(11, 22),
                    twinklePhase: rng.range(0, .pi * 2),
                    rotationOffset: rng.range(0, .pi * 0.5)
                )
            )
        }
        self.streamStars = stars

        // 2. 16 delicate stardust motes shedding softly off the stream with subtle twinkle.
        var dust: [DriftingStardust] = []
        dust.reserveCapacity(16)
        for i in 0..<16 {
            let arc = CGFloat(0.12 + (Double(i) / 15.0) * 0.72)
            let spawn = Double(arc) * 0.52 + rng.range(0.02, 0.14)
            let side: CGFloat = (i % 2 == 0) ? 1 : -1
            dust.append(
                DriftingStardust(
                    spawnTime: spawn,
                    lifetime: rng.range(0.24, 0.40),
                    originArc: arc,
                    normalDrift: CGFloat(rng.range(9, 24)) * side,
                    tangentDrag: CGFloat(rng.range(6, 16)),
                    radius: CGFloat(rng.range(0.95, 1.65)),
                    hue: pickHue(&rng),
                    twinkleFreq: rng.range(16, 28),
                    twinklePhase: rng.range(0, .pi * 2)
                )
            )
        }
        self.ambientDust = dust

        // 3. 8 subtle horizontal starfall sparks gliding along the CapacityBar axis upon landing.
        var sparks: [ImpactSpark] = []
        sparks.reserveCapacity(8)
        for i in 0..<8 {
            let dir: CGFloat = (i % 2 == 0) ? -1 : 1
            sparks.append(
                ImpactSpark(
                    triggerTime: 0.49 + Double(i) * 0.042 + rng.range(0, 0.02),
                    lifetime: rng.range(0.22, 0.34),
                    velocityX: dir * CGFloat(rng.range(16, 44)),
                    velocityY: CGFloat(rng.range(-7, 7)),
                    radius: CGFloat(rng.range(1.0, 1.7)),
                    hue: pickHue(&rng)
                )
            )
        }
        self.impactSparks = sparks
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

    private func paletteColor(_ hue: StarHue, isDark: Bool) -> Color {
        if isDark {
            switch hue {
            case .sky: Color(red: 0.49, green: 0.83, blue: 0.99)       // #7DD3FC
            case .aurora: Color(red: 0.37, green: 0.92, blue: 0.83)    // #5EEAD4
            case .indigo: Color(red: 0.51, green: 0.55, blue: 0.97)    // #818CF8
            case .violet: Color(red: 0.77, green: 0.71, blue: 0.99)    // #C4B5FD
            case .champagne: Color(red: 0.99, green: 0.90, blue: 0.54) // #FDE68A
            }
        } else {
            switch hue {
            case .sky: Color(red: 0.01, green: 0.52, blue: 0.78)       // #0284C7
            case .aurora: Color(red: 0.05, green: 0.58, blue: 0.53)    // #0D9488
            case .indigo: Color(red: 0.31, green: 0.27, blue: 0.90)    // #4F46E5
            case .violet: Color(red: 0.49, green: 0.23, blue: 0.93)    // #7C3AED
            case .champagne: Color(red: 0.85, green: 0.47, blue: 0.02) // #D97706
            }
        }
    }

    private func drawFrame(in ctx: inout GraphicsContext, elapsed: TimeInterval) {
        let isDark = colorScheme == .dark
        let coreWhite = isDark ? Color(red: 1.0, green: 0.99, blue: 0.97) : Color.white
        let skyColor = paletteColor(.sky, isDark: isDark)
        let indigoColor = paletteColor(.indigo, isDark: isDark)
        let violetColor = paletteColor(.violet, isDark: isDark)

        // 1. Atmospheric origin bloom (0.00s -> 0.28s) as the starlight stream ignites.
        if elapsed < 0.28 {
            let p = elapsed / 0.28
            let alpha = sin(p * .pi) * (isDark ? 0.46 : 0.30)
            let radius: CGFloat = 10 + CGFloat(CubicArcSampler.easeOutSilk(p)) * 22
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
                        coreWhite.opacity(alpha * 0.95),
                        skyColor.opacity(alpha * 0.65),
                        indigoColor.opacity(alpha * 0.30),
                        indigoColor.opacity(0),
                    ]),
                    center: sampler.start,
                    startRadius: 0,
                    endRadius: radius
                )
            )
        }

        // 2. Subtle atmospheric nebula veil softly uniting the flowing stars.
        let veilHead = CubicArcSampler.easeInOutStar(min(elapsed / 0.54, 1.0))
        let veilTail = elapsed <= 0.34
            ? 0.0
            : CubicArcSampler.easeInOutStar(min((elapsed - 0.34) / 0.56, 1.0))
        let veilSpan = veilHead - veilTail
        if veilSpan > 0.015 {
            let segments = 24
            let veilAlphaBase: Double = isDark ? 0.16 : 0.11
            for i in 0..<segments {
                let f0 = Double(i) / Double(segments)
                let f1 = Double(i + 1) / Double(segments)
                let s0 = veilTail + veilSpan * f0
                let s1 = veilTail + veilSpan * f1
                let p0 = sampler.point(atArcFraction: CGFloat(s0))
                let p1 = sampler.point(atArcFraction: CGFloat(s1))

                var path = Path()
                path.move(to: p0)
                path.addLine(to: p1)

                let mid = (f0 + f1) * 0.5
                let env = sin(mid * .pi)
                let blendColor: Color = mid < 0.4 ? violetColor : (mid < 0.72 ? indigoColor : skyColor)
                ctx.stroke(
                    path,
                    with: .color(blendColor.opacity(env * veilAlphaBase)),
                    style: StrokeStyle(lineWidth: 6 + CGFloat(env) * 14, lineCap: .round)
                )
            }
        }

        // 3. Flowing Starlight River (42 shimmering stars + 6 four-point flares).
        for star in streamStars {
            let localElapsed = elapsed - star.delay
            guard localElapsed >= 0 && localElapsed <= star.duration else { continue }

            let p = localElapsed / star.duration
            let arc = CGFloat(CubicArcSampler.easeInOutStar(p))
            let basePt = sampler.point(atArcFraction: arc)
            let tan = sampler.tangent(atArcFraction: arc)
            let norm = CGVector(dx: -tan.dy, dy: tan.dx)

            // Smooth spatial envelope: emerges tightly from origin, fans into a
            // graceful river mid-flight, then funnels cleanly into the bar tip.
            let envelope = CGFloat(pow(sin(Double(arc) * .pi), 0.85))
            let wave = CGFloat(sin(Double(arc) * .pi * star.waveFrequency + star.wavePhase))
            let offset = star.ribbonAmplitude * envelope * (0.45 + 0.55 * wave)
            let pos = CGPoint(x: basePt.x + norm.dx * offset, y: basePt.y + norm.dy * offset)

            // Smooth entry/exit fade + delicate celestial twinkle.
            let entryFade = min(p / 0.12, 1.0)
            let exitFade = min((1.0 - p) / 0.10, 1.0)
            let twinkle = 0.72 + 0.28 * sin(localElapsed * star.twinkleFreq + star.twinklePhase)
            let alpha = entryFade * exitFade * twinkle
            let color = paletteColor(star.hue, isDark: isDark)

            // Subtle luminous velocity streak behind each moving star.
            let streakEnd = CGPoint(x: pos.x - tan.dx * star.streakLength, y: pos.y - tan.dy * star.streakLength)
            var streak = Path()
            streak.move(to: streakEnd)
            streak.addLine(to: pos)
            ctx.stroke(
                streak,
                with: .linearGradient(
                    Gradient(colors: [
                        color.opacity(0),
                        color.opacity((isDark ? 0.55 : 0.48) * alpha),
                    ]),
                    startPoint: streakEnd,
                    endPoint: pos
                ),
                style: StrokeStyle(lineWidth: max(0.8, star.radius * 0.85), lineCap: .round)
            )

            // Soft celestial halo
            let haloR = star.radius * (star.isHeroFlare ? 4.4 : 3.2)
            let haloRect = CGRect(x: pos.x - haloR, y: pos.y - haloR, width: haloR * 2, height: haloR * 2)
            ctx.fill(
                Path(ellipseIn: haloRect),
                with: .radialGradient(
                    Gradient(colors: [
                        coreWhite.opacity((isDark ? 0.90 : 0.82) * alpha),
                        color.opacity((isDark ? 0.62 : 0.54) * alpha),
                        color.opacity(0),
                    ]),
                    center: pos,
                    startRadius: 0.2,
                    endRadius: haloR
                )
            )

            // Crisp starlight core
            let coreR = star.radius * 0.72
            let coreRect = CGRect(x: pos.x - coreR, y: pos.y - coreR, width: coreR * 2, height: coreR * 2)
            ctx.fill(Path(ellipseIn: coreRect), with: .color(coreWhite.opacity(0.98 * alpha)))

            // Delicate 4-point star flare (✦) on the 6 hero stars
            if star.isHeroFlare {
                let flareArm = star.radius * CGFloat(2.9 + 0.7 * twinkle)
                let angle = star.rotationOffset + localElapsed * 1.4
                drawStarFlare(
                    in: &ctx,
                    center: pos,
                    armLength: flareArm,
                    angle: angle,
                    color: coreWhite.opacity(0.92 * alpha),
                    tint: color.opacity(0.65 * alpha)
                )
            }
        }

        // 4. Drifting twinkling stardust shedding off the river.
        for mote in ambientDust {
            let age = elapsed - mote.spawnTime
            guard age >= 0 && age <= mote.lifetime else { continue }
            let p = age / mote.lifetime
            let drift = CGFloat(CubicArcSampler.easeOutSilk(p))
            let origin = sampler.point(atArcFraction: mote.originArc)
            let tan = sampler.tangent(atArcFraction: mote.originArc)
            let norm = CGVector(dx: -tan.dy, dy: tan.dx)

            let pos = CGPoint(
                x: origin.x + norm.dx * mote.normalDrift * drift - tan.dx * mote.tangentDrag * drift,
                y: origin.y + norm.dy * mote.normalDrift * drift - tan.dy * mote.tangentDrag * drift
            )
            let twinkle = 0.55 + 0.45 * sin(age * mote.twinkleFreq + mote.twinklePhase)
            let alpha = (1.0 - p) * (1.0 - p) * twinkle * (isDark ? 0.90 : 0.78)
            let color = paletteColor(mote.hue, isDark: isDark)

            let glowR = mote.radius * 2.8
            let glowRect = CGRect(x: pos.x - glowR, y: pos.y - glowR, width: glowR * 2, height: glowR * 2)
            ctx.fill(Path(ellipseIn: glowRect), with: .color(color.opacity(alpha * 0.45)))

            let r = max(0.45, mote.radius * CGFloat(1.0 - p * 0.55))
            let rect = CGRect(x: pos.x - r, y: pos.y - r, width: r * 2, height: r * 2)
            ctx.fill(Path(ellipseIn: rect), with: .color(coreWhite.opacity(alpha)))
        }

        // 5. Starfall absorption bloom & horizontal micro-sparks at the CapacityBar tip.
        let impactStart = 0.47
        if elapsed >= impactStart {
            let impactP = min((elapsed - impactStart) / (totalDuration - impactStart), 1.0)
            // Sustain glow while stars pour in, then softly dim out.
            let pulse = impactP < 0.25
                ? (impactP / 0.25)
                : pow(max(0, 1.0 - (impactP - 0.25) / 0.75), 1.55)
            let width: CGFloat = 18 + CGFloat(CubicArcSampler.easeOutSilk(impactP)) * 58
            let height: CGFloat = 6 + CGFloat(pulse) * 6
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
                        coreWhite.opacity((isDark ? 0.90 : 0.78) * pulse),
                        skyColor.opacity((isDark ? 0.62 : 0.48) * pulse),
                        indigoColor.opacity((isDark ? 0.30 : 0.22) * pulse),
                        indigoColor.opacity(0),
                    ]),
                    center: sampler.end,
                    startRadius: 1,
                    endRadius: width * 0.5
                )
            )
        }

        for spark in impactSparks {
            let age = elapsed - spark.triggerTime
            guard age >= 0 && age <= spark.lifetime else { continue }
            let p = age / spark.lifetime
            let eased = CGFloat(CubicArcSampler.easeOutSilk(p))
            let pos = CGPoint(
                x: sampler.end.x + spark.velocityX * eased,
                y: sampler.end.y + spark.velocityY * eased
            )
            let alpha = (1.0 - p) * (1.0 - p) * (isDark ? 0.92 : 0.80)
            let color = paletteColor(spark.hue, isDark: isDark)
            let r = max(0.5, spark.radius * CGFloat(1.0 - p * 0.5))
            let glowR = r * 2.6
            ctx.fill(
                Path(ellipseIn: CGRect(x: pos.x - glowR, y: pos.y - glowR, width: glowR * 2, height: glowR * 2)),
                with: .color(color.opacity(alpha * 0.50))
            )
            ctx.fill(
                Path(ellipseIn: CGRect(x: pos.x - r, y: pos.y - r, width: r * 2, height: r * 2)),
                with: .color(coreWhite.opacity(alpha))
            )
        }
    }

    private func drawStarFlare(
        in ctx: inout GraphicsContext,
        center: CGPoint,
        armLength: CGFloat,
        angle: Double,
        color: Color,
        tint: Color
    ) {
        let cosA = CGFloat(cos(angle))
        let sinA = CGFloat(sin(angle))
        let minor = armLength * 0.68

        var primary = Path()
        primary.move(to: CGPoint(x: center.x - cosA * armLength, y: center.y - sinA * armLength))
        primary.addLine(to: CGPoint(x: center.x + cosA * armLength, y: center.y + sinA * armLength))
        primary.move(to: CGPoint(x: center.x + sinA * minor, y: center.y - cosA * minor))
        primary.addLine(to: CGPoint(x: center.x - sinA * minor, y: center.y + cosA * minor))

        ctx.stroke(primary, with: .color(tint), style: StrokeStyle(lineWidth: 1.8, lineCap: .round))
        ctx.stroke(primary, with: .color(color), style: StrokeStyle(lineWidth: 0.75, lineCap: .round))
    }
}
