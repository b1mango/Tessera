import AppKit
import Observation
import QuartzCore
import SwiftUI

/// Impact payload delivered to the bottom-left `CapacityBar` as the leading wave
/// of micro-particles pours into the bar's filled boundary.
struct CapacityBarImpact: Equatable, Sendable {
    let id: UInt64
    let freedBytes: UInt64
    let permanent: Bool
    let deliveredAt: Date
}

/// Arc-length parameterized cubic Bézier helper so micro-particles glide at a
/// silky, uniform perceptual velocity along the laminar curve.
struct CubicArcSampler: Sendable {
    let start: CGPoint
    let control1: CGPoint
    let control2: CGPoint
    let end: CGPoint
    private let samples: [CGPoint]
    private let cumulativeLengths: [CGFloat]
    let totalLength: CGFloat

    init(start: CGPoint, end: CGPoint, segments: Int = 80) {
        self.start = start
        self.end = end

        let dx = end.x - start.x
        let dy = end.y - start.y
        // Poised upward-left lift out of the freed-space header, then a clean
        // aerodynamic sweep descending gently into the capacity bar tip.
        let liftY = max(46, min(96, abs(dy) * 0.22))
        let landY = max(24, min(64, abs(dy) * 0.14))
        let c1 = CGPoint(x: start.x + dx * 0.20, y: start.y - liftY)
        let c2 = CGPoint(x: end.x - dx * 0.26, y: end.y - landY)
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
        let eps: CGFloat = 0.010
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

    /// Fluid laminar ease: crisp glide out of the sheet, velvet deceleration into the bar.
    static func easeLaminar(_ x: Double) -> Double {
        let t = min(max(x, 0), 1)
        // Smooth S-inflected ease-out: avoids any abrupt mechanical jump at t=0
        // while still feeling crisp, airy, and high-framerate.
        let s = t * t * (3.0 - 2.0 * t)
        let out = 1.0 - pow(1.0 - t, 2.65)
        return out * 0.62 + s * 0.38
    }
}

/// Coordinates the cross-sheet 120Hz micro-particle flight from the uninstall / clean
/// result sheet into the sidebar's bottom-left `CapacityBar`.
/// Zero CPU and zero window allocation when idle; creates a transient borderless
/// click-through child window synced to `CADisplayLink` only for the ~0.94s flight.
@MainActor
@Observable
final class SpaceReclaimFlightCoordinator {
    /// Non-nil while the bottom-left capacity bar is displaying its post-impact
    /// shimmer and freed-space micro badge.
    private(set) var activeImpact: CapacityBarImpact?
    /// True strictly during the ~0.58s shimmer sweep so `CapacityBar` animates
    /// only for that brief window (0% idle CPU afterward).
    private(set) var isBarShimmering = false
    /// Controls the badge fade-out independently so the bar shimmer and badge
    /// linger follow distinct durations.
    private(set) var showsImpactBadge = false

    @ObservationIgnored weak var capacityBarView: NSView?
    @ObservationIgnored var usedFractionProvider: (@MainActor () -> Double)?
    @ObservationIgnored var onImpact: (@MainActor () -> Void)?

    @ObservationIgnored private var overlayWindow: NSWindow?
    @ObservationIgnored private weak var attachedParentWindow: NSWindow?
    @ObservationIgnored private weak var activeCanvasView: MicroStarlightFlightView?
    @ObservationIgnored private var flightSequence: UInt64 = 0
    @ObservationIgnored private var impactTask: Task<Void, Never>?
    @ObservationIgnored private var cleanupTask: Task<Void, Never>?
    @ObservationIgnored private var shimmerStopTask: Task<Void, Never>?
    @ObservationIgnored private var badgeDismissTask: Task<Void, Never>?

    /// Time when the leading micro-particles reach the capacity bar tip.
    static let leadArrivalTime: TimeInterval = 0.45
    /// Total lifetime of the transparent overlay window before automatic disposal.
    static let totalOverlayDuration: TimeInterval = 0.96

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
        overlayFrame = overlayFrame.insetBy(dx: -28, dy: -28)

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
        let flightView = MicroStarlightFlightView(
            frame: NSRect(origin: .zero, size: overlayFrame.size),
            sampler: sampler,
            totalDuration: Self.totalOverlayDuration,
            seed: seq
        )
        flightView.autoresizingMask = [.width, .height]
        window.contentView = flightView

        // AppKit inherits the parent's level. Attaching to the sheet (when open)
        // keeps the particle stream ordered cleanly above the modal sheet.
        parent.addChildWindow(window, ordered: .above)
        window.orderFront(nil)
        flightView.startDisplayLink()
        self.overlayWindow = window
        self.attachedParentWindow = parent
        self.activeCanvasView = flightView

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
                try? await Task.sleep(nanoseconds: 580_000_000)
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
        activeCanvasView?.stopDisplayLink()
        activeCanvasView = nil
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

// MARK: - 120Hz Native DisplayLink Ultra-Fine Micro-Particle Stream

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

/// Native AppKit `NSView` driven by `CADisplayLink` at up to 120Hz ProMotion.
/// Renders ~110 microscopic diamond-dust particles (`0.55pt – 1.35pt`) flowing
/// in a slender, cohesive laminar stream with crisp velocity-aligned micro-streaks,
/// delicate 1px diamond glints, and zero chunky neon blobs or muddy background smears.
@MainActor
private final class MicroStarlightFlightView: NSView {
    private enum Tone: Int {
        case primary   // Glacial sapphire / ice blue
        case sky       // Crisp sky cyan
        case mist      // Subtle periwinkle / mist indigo
        case highlight // Silver-white / warm champagne glint
    }

    private struct MicroMote {
        let delay: TimeInterval
        let duration: TimeInterval
        let strandIndex: Int
        let lateralSpread: CGFloat
        let strandFreq: Double
        let strandPhase: Double
        let radius: CGFloat        // Strictly 0.55pt – 1.35pt
        let streakScale: CGFloat   // Velocity-aligned micro-tail (2.5pt – 6.5pt)
        let tone: Tone
        let peakAlpha: CGFloat
        let twinkleFreq: Double
        let twinklePhase: Double
        let hasMicroGlint: Bool    // Only 4 razor-thin 1px diamond glints
    }

    private struct WakeSpeck {
        let spawnTime: TimeInterval
        let lifetime: TimeInterval
        let originArc: CGFloat
        let normalDrift: CGFloat
        let tangentDrag: CGFloat
        let radius: CGFloat        // Strictly 0.45pt – 0.85pt
        let tone: Tone
        let twinkleFreq: Double
        let twinklePhase: Double
    }

    private struct LandingMist {
        let triggerTime: TimeInterval
        let lifetime: TimeInterval
        let vx: CGFloat
        let vy: CGFloat
        let radius: CGFloat        // Strictly 0.50pt – 0.95pt
        let tone: Tone
    }

    private let sampler: CubicArcSampler
    private let totalDuration: TimeInterval
    private let motes: [MicroMote]
    private let wakeSpecks: [WakeSpeck]
    private let landingMist: [LandingMist]

    private var displayLink: CADisplayLink?
    private var startMediaTime: CFTimeInterval = 0
    private var currentElapsed: TimeInterval = 0

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }

    init(frame: NSRect, sampler: CubicArcSampler, totalDuration: TimeInterval, seed: UInt64) {
        self.sampler = sampler
        self.totalDuration = totalDuration

        var rng = StarlightPRNG(seed: seed ^ 0x7A41_9D02_C5F8_31E7)
        func pickTone(_ r: inout StarlightPRNG) -> Tone {
            let roll = r.unit()
            if roll < 0.42 { return .primary }
            if roll < 0.72 { return .sky }
            if roll < 0.90 { return .mist }
            return .highlight
        }

        // 1. 96 ultra-fine micro-particles sculpted into 3 slender intertwined laminar strands.
        var builtMotes: [MicroMote] = []
        builtMotes.reserveCapacity(96)
        for i in 0..<96 {
            let frac = Double(i) / 95.0
            let isGlint = (i == 4 || i == 17 || i == 34 || i == 56)
            // Tightly paced release over 0.28s so the stream reads as one sleek, continuous silk current.
            let delay = pow(frac, 0.92) * 0.27 + rng.range(0, 0.022)
            let duration = rng.range(0.43, 0.54)
            let strand = i % 3
            // Narrow aerodynamic envelope: core strands stay within ±4–10pt.
            let spread = CGFloat(rng.range(-1.0, 1.0)) * (isGlint ? 4.5 : CGFloat(rng.range(3.0, 9.5)))
            builtMotes.append(
                MicroMote(
                    delay: delay,
                    duration: duration,
                    strandIndex: strand,
                    lateralSpread: spread,
                    strandFreq: 1.5 + Double(strand) * 0.45,
                    strandPhase: Double(strand) * (.pi * 2.0 / 3.0) + rng.range(-0.25, 0.25),
                    radius: isGlint ? CGFloat(rng.range(1.15, 1.35)) : CGFloat(rng.range(0.55, 1.15)),
                    streakScale: isGlint ? CGFloat(rng.range(5.5, 7.5)) : CGFloat(rng.range(2.2, 5.8)),
                    tone: isGlint ? .highlight : pickTone(&rng),
                    peakAlpha: isGlint ? 0.96 : CGFloat(rng.range(0.52, 0.92)),
                    twinkleFreq: rng.range(14, 28),
                    twinklePhase: rng.range(0, .pi * 2),
                    hasMicroGlint: isGlint
                )
            )
        }
        self.motes = builtMotes

        // 2. 26 microscopic wake specks evaporating delicately off the air current.
        var builtWake: [WakeSpeck] = []
        builtWake.reserveCapacity(26)
        for i in 0..<26 {
            let arc = CGFloat(0.10 + (Double(i) / 25.0) * 0.78)
            let spawn = Double(arc) * 0.44 + rng.range(0.01, 0.16)
            let side: CGFloat = (i % 2 == 0) ? 1 : -1
            builtWake.append(
                WakeSpeck(
                    spawnTime: spawn,
                    lifetime: rng.range(0.18, 0.30),
                    originArc: arc,
                    normalDrift: CGFloat(rng.range(4, 13)) * side,
                    tangentDrag: CGFloat(rng.range(4, 11)),
                    radius: CGFloat(rng.range(0.45, 0.85)),
                    tone: pickTone(&rng),
                    twinkleFreq: rng.range(18, 32),
                    twinklePhase: rng.range(0, .pi * 2)
                )
            )
        }
        self.wakeSpecks = builtWake

        // 3. 14 fine horizontal mist specks dispersing cleanly along the CapacityBar axis on impact.
        var builtLanding: [LandingMist] = []
        builtLanding.reserveCapacity(14)
        for i in 0..<14 {
            // Bias slightly leftward along the filled bar to echo space reclaiming.
            let dir: CGFloat = (i % 3 == 0) ? 1 : -1
            builtLanding.append(
                LandingMist(
                    triggerTime: 0.44 + Double(i) * 0.024 + rng.range(0, 0.015),
                    lifetime: rng.range(0.18, 0.28),
                    vx: dir * CGFloat(rng.range(12, 42)),
                    vy: CGFloat(rng.range(-4.5, 4.5)),
                    radius: CGFloat(rng.range(0.50, 0.95)),
                    tone: pickTone(&rng)
                )
            )
        }
        self.landingMist = builtLanding

        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func startDisplayLink() {
        stopDisplayLink()
        startMediaTime = CACurrentMediaTime()
        currentElapsed = 0
        let link = displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.displayLink = link
        needsDisplay = true
    }

    func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            stopDisplayLink()
        }
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        let elapsed = CACurrentMediaTime() - startMediaTime
        currentElapsed = max(0, elapsed)
        if currentElapsed > totalDuration {
            stopDisplayLink()
        }
        needsDisplay = true
    }

    private func rgba(_ tone: Tone, isDark: Bool) -> (CGFloat, CGFloat, CGFloat) {
        if isDark {
            switch tone {
            case .primary: (0.58, 0.77, 0.99)   // Ice Blue #93C5FD
            case .sky: (0.49, 0.85, 0.99)       // Crisp Sky #7DD3FC
            case .mist: (0.65, 0.71, 0.99)      // Whisper Periwinkle #A5B4FC
            case .highlight: (1.00, 0.98, 0.92) // Warm Starlight Ivory #FFFBEB
            }
        } else {
            switch tone {
            case .primary: (0.15, 0.39, 0.92)   // Slate Sapphire #2563EB
            case .sky: (0.06, 0.65, 0.91)       // Glacial Sky #0EA5E9
            case .mist: (0.39, 0.40, 0.95)      // Cool Mist Indigo #6366F1
            case .highlight: (0.98, 0.99, 1.00) // Pure Optical White
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        let elapsed = currentElapsed
        guard elapsed <= totalDuration else { return }

        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setLineCap(.round)

        // 1. Hairline laminar airflow filament (1.1pt silk whisper guiding the eye; zero muddy smear).
        let headArc = CubicArcSampler.easeLaminar(min(elapsed / 0.46, 1.0))
        let tailArc = elapsed <= 0.24
            ? 0.0
            : CubicArcSampler.easeLaminar(min((elapsed - 0.24) / 0.50, 1.0))
        let arcSpan = headArc - tailArc
        if arcSpan > 0.01 {
            let steps = 28
            let (r, g, b) = rgba(.sky, isDark: isDark)
            let baseOpacity: CGFloat = isDark ? 0.20 : 0.14
            for i in 0..<steps {
                let f0 = Double(i) / Double(steps)
                let f1 = Double(i + 1) / Double(steps)
                let p0 = sampler.point(atArcFraction: CGFloat(tailArc + arcSpan * f0))
                let p1 = sampler.point(atArcFraction: CGFloat(tailArc + arcSpan * f1))
                let mid = (f0 + f1) * 0.5
                let env = CGFloat(sin(mid * .pi))
                ctx.setStrokeColor(red: r, green: g, blue: b, alpha: env * baseOpacity)
                ctx.setLineWidth(0.5 + env * 1.1)
                ctx.beginPath()
                ctx.move(to: p0)
                ctx.addLine(to: p1)
                ctx.strokePath()
            }
        }

        // 2. 96 ultra-fine diamond-dust micro-particles with velocity-aligned micro-streaks.
        for mote in motes {
            let localT = elapsed - mote.delay
            guard localT >= 0 && localT <= mote.duration else { continue }

            let p = localT / mote.duration
            let arc = CGFloat(CubicArcSampler.easeLaminar(p))
            let basePt = sampler.point(atArcFraction: arc)
            let tan = sampler.tangent(atArcFraction: arc)
            let norm = CGVector(dx: -tan.dy, dy: tan.dx)

            // Coherent laminar ribbon envelope: needle-tight at start & landing, graceful ~8pt waist mid-arc.
            let env = CGFloat(pow(sin(Double(arc) * .pi), 0.90))
            let strandWave = CGFloat(sin(Double(arc) * .pi * mote.strandFreq + mote.strandPhase))
            let lateral = (mote.lateralSpread * 0.55 + strandWave * 3.2) * env
            let pos = CGPoint(x: basePt.x + norm.dx * lateral, y: basePt.y + norm.dy * lateral)

            let entry = min(p / 0.10, 1.0)
            let exit = min((1.0 - p) / 0.10, 1.0)
            let twinkle = 0.72 + 0.28 * sin(localT * mote.twinkleFreq + mote.twinklePhase)
            let alpha = CGFloat(entry * exit * twinkle) * mote.peakAlpha

            // Velocity factor peaks mid-flight so fast particles elongate subtly into crisp silk micro-streaks.
            let speedFactor = CGFloat(sin(p * .pi))
            let streakLen = mote.streakScale * (0.45 + 0.85 * speedFactor)

            let (r, g, b) = rgba(mote.tone, isDark: isDark)

            // Velocity-aligned hairline micro-streak (the key visual cue for buttery 120Hz fluidity).
            let tailPt = CGPoint(x: pos.x - tan.dx * streakLen, y: pos.y - tan.dy * streakLen)
            ctx.setStrokeColor(red: r, green: g, blue: b, alpha: alpha * (isDark ? 0.42 : 0.36))
            ctx.setLineWidth(max(0.55, mote.radius * 0.95))
            ctx.beginPath()
            ctx.move(to: tailPt)
            ctx.addLine(to: pos)
            ctx.strokePath()

            // Tight micro-sheen (strictly <= 2.5pt radius — crisp optical sparkle, NEVER fat neon blobs).
            let sheenR = mote.radius * 1.95
            ctx.setFillColor(red: r, green: g, blue: b, alpha: alpha * (isDark ? 0.34 : 0.28))
            ctx.fillEllipse(in: CGRect(x: pos.x - sheenR, y: pos.y - sheenR, width: sheenR * 2, height: sheenR * 2))

            // Razor-sharp bright pinpoint core.
            let coreR = mote.radius * 0.82
            if isDark || mote.tone == .highlight {
                ctx.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: min(1.0, alpha * 1.05))
            } else {
                // In Light mode, blend white-tinted sapphire core so specks stay crisp against white chrome.
                ctx.setFillColor(
                    red: min(1.0, r * 0.55 + 0.45),
                    green: min(1.0, g * 0.55 + 0.45),
                    blue: min(1.0, b * 0.55 + 0.45),
                    alpha: alpha
                )
            }
            ctx.fillEllipse(in: CGRect(x: pos.x - coreR, y: pos.y - coreR, width: coreR * 2, height: coreR * 2))

            // 4 razor-thin 1px diamond glints catching light briefly as the stream crests.
            if mote.hasMicroGlint && speedFactor > 0.35 {
                let glintAlpha = alpha * CGFloat((speedFactor - 0.35) / 0.65)
                let arm = 3.2 + CGFloat(twinkle) * 2.2
                ctx.setStrokeColor(red: r, green: g, blue: b, alpha: glintAlpha * 0.55)
                ctx.setLineWidth(0.9)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: pos.x - arm, y: pos.y))
                ctx.addLine(to: CGPoint(x: pos.x + arm, y: pos.y))
                ctx.move(to: CGPoint(x: pos.x, y: pos.y - arm * 0.85))
                ctx.addLine(to: CGPoint(x: pos.x, y: pos.y + arm * 0.85))
                ctx.strokePath()

                ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: glintAlpha * 0.90)
                ctx.setLineWidth(0.55)
                ctx.beginPath()
                ctx.move(to: CGPoint(x: pos.x - arm * 0.72, y: pos.y))
                ctx.addLine(to: CGPoint(x: pos.x + arm * 0.72, y: pos.y))
                ctx.move(to: CGPoint(x: pos.x, y: pos.y - arm * 0.62))
                ctx.addLine(to: CGPoint(x: pos.x, y: pos.y + arm * 0.62))
                ctx.strokePath()
            }
        }

        // 3. 26 microscopic wake specks gently evaporating like mist off glass.
        for speck in wakeSpecks {
            let age = elapsed - speck.spawnTime
            guard age >= 0 && age <= speck.lifetime else { continue }
            let p = age / speck.lifetime
            let drift = CGFloat(CubicArcSampler.easeOutSilk(p))
            let origin = sampler.point(atArcFraction: speck.originArc)
            let tan = sampler.tangent(atArcFraction: speck.originArc)
            let norm = CGVector(dx: -tan.dy, dy: tan.dx)

            let pos = CGPoint(
                x: origin.x + norm.dx * speck.normalDrift * drift - tan.dx * speck.tangentDrag * drift,
                y: origin.y + norm.dy * speck.normalDrift * drift - tan.dy * speck.tangentDrag * drift
            )
            let twinkle = 0.55 + 0.45 * sin(age * speck.twinkleFreq + speck.twinklePhase)
            let alpha = CGFloat((1.0 - p) * (1.0 - p) * twinkle) * (isDark ? 0.80 : 0.66)
            let r = max(0.35, speck.radius * CGFloat(1.0 - p * 0.5))
            let (cr, cg, cb) = rgba(speck.tone, isDark: isDark)

            ctx.setFillColor(red: cr, green: cg, blue: cb, alpha: alpha)
            ctx.fillEllipse(in: CGRect(x: pos.x - r, y: pos.y - r, width: r * 2, height: r * 2))
        }

        // 4. Crisp, understated landing impulse along the CapacityBar axis.
        let impactStart = 0.43
        if elapsed >= impactStart {
            let p = min((elapsed - impactStart) / (totalDuration - impactStart), 1.0)
            let env = p < 0.22 ? (p / 0.22) : pow(max(0, 1.0 - (p - 0.22) / 0.78), 1.8)
            let w: CGFloat = 10 + CGFloat(CubicArcSampler.easeOutSilk(p)) * 34
            let h: CGFloat = 3.2 + CGFloat(env) * 2.4
            let (r, g, b) = rgba(.sky, isDark: isDark)
            ctx.setFillColor(red: r, green: g, blue: b, alpha: CGFloat(env) * (isDark ? 0.40 : 0.28))
            let pill = CGPath(
                roundedRect: CGRect(x: sampler.end.x - w * 0.5, y: sampler.end.y - h * 0.5, width: w, height: h),
                cornerWidth: h * 0.5,
                cornerHeight: h * 0.5,
                transform: nil
            )
            ctx.addPath(pill)
            ctx.fillPath()
        }

        for mist in landingMist {
            let age = elapsed - mist.triggerTime
            guard age >= 0 && age <= mist.lifetime else { continue }
            let p = age / mist.lifetime
            let eased = CGFloat(CubicArcSampler.easeOutSilk(p))
            let pos = CGPoint(x: sampler.end.x + mist.vx * eased, y: sampler.end.y + mist.vy * eased)
            let alpha = CGFloat((1.0 - p) * (1.0 - p)) * (isDark ? 0.88 : 0.72)
            let r = max(0.35, mist.radius * CGFloat(1.0 - p * 0.45))
            let (cr, cg, cb) = rgba(mist.tone, isDark: isDark)

            // Micro horizontal skim streak
            let prevEased = CGFloat(CubicArcSampler.easeOutSilk(max(0, p - 0.08)))
            let prevPos = CGPoint(x: sampler.end.x + mist.vx * prevEased, y: sampler.end.y + mist.vy * prevEased)
            ctx.setStrokeColor(red: cr, green: cg, blue: cb, alpha: alpha * 0.45)
            ctx.setLineWidth(r * 1.2)
            ctx.beginPath()
            ctx.move(to: prevPos)
            ctx.addLine(to: pos)
            ctx.strokePath()

            ctx.setFillColor(red: isDark ? 1 : cr, green: isDark ? 1 : cg, blue: isDark ? 1 : cb, alpha: alpha)
            ctx.fillEllipse(in: CGRect(x: pos.x - r, y: pos.y - r, width: r * 2, height: r * 2))
        }
    }
}
