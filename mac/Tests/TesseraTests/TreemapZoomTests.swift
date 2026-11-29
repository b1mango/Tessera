import CoreGraphics
import Testing

@testable import Tessera

private func near(_ a: Float, _ b: Float, _ tolerance: Float = 1e-3) -> Bool { abs(a - b) <= tolerance }
private func near(_ a: SIMD2<Float>, _ b: SIMD2<Float>, _ tolerance: Float = 1e-2) -> Bool {
    near(a.x, b.x, tolerance) && near(a.y, b.y, tolerance)
}

@Suite("⌘+wheel zoom math")
struct TreemapZoomTests {
    private let viewport = SIMD2<Float>(800, 600)

    @Test func physicalDownZoomsInWithEitherScrollSetting() {
        // Natural scrolling: AppKit inverts deltas and flags the event.
        #expect(TreemapZoomController.physicalDownAmount(scrollDeltaY: 3, isDirectionInverted: true) == 3)
        #expect(TreemapZoomController.physicalDownAmount(scrollDeltaY: -3, isDirectionInverted: false) == 3)
        #expect(TreemapZoomController.physicalDownAmount(scrollDeltaY: -3, isDirectionInverted: true) == -3)

        let inNatural = TreemapZoomController.zoomFactor(scrollDeltaY: 4, isDirectionInverted: true, hasPreciseDeltas: true)
        let inClassic = TreemapZoomController.zoomFactor(scrollDeltaY: -1, isDirectionInverted: false, hasPreciseDeltas: false)
        let outClassic = TreemapZoomController.zoomFactor(scrollDeltaY: 1, isDirectionInverted: false, hasPreciseDeltas: false)
        #expect(inNatural > 1)
        #expect(inClassic > 1)
        #expect(outClassic < 1)
        #expect(near(inClassic * outClassic, 1))
        // Huge deltas are clamped per event.
        let capped = TreemapZoomController.zoomFactor(scrollDeltaY: -500, isDirectionInverted: false, hasPreciseDeltas: false)
        #expect(capped <= exp(Float(0.9)) + 1e-4)
    }

    @Test func zoomKeepsTheLayoutPointUnderThePointer() {
        var zoom = TreemapZoomController(viewport: viewport)
        let anchor = SIMD2<Float>(200, 150)
        let before = zoom.target.toLayout(anchor)
        zoom.zoom(by: 1.8, around: anchor)
        #expect(near(zoom.target.zoom, 1.8))
        #expect(near(zoom.target.toLayout(anchor), before))

        // A second step around another point compounds and stays anchored.
        let second = SIMD2<Float>(620, 480)
        let layoutPoint = zoom.target.toLayout(second)
        zoom.scroll(deltaY: -2, isDirectionInverted: false, hasPreciseDeltas: false, at: second)
        #expect(zoom.target.zoom > 1.8)
        #expect(near(zoom.target.toLayout(second), layoutPoint))
    }

    @Test func smoothingConvergesAndHoldsTheAnchor() {
        var zoom = TreemapZoomController(viewport: viewport)
        let anchor = SIMD2<Float>(300, 200)
        let layoutPoint = zoom.camera.toLayout(anchor)
        zoom.zoom(by: 2, around: anchor)
        #expect(zoom.isAnimating)
        var frames = 0
        var previous = zoom.camera.zoom
        while zoom.step(dt: 1.0 / 120, reduceMotion: false) {
            frames += 1
            #expect(zoom.camera.zoom >= previous)  // monotonic, no overshoot
            #expect(near(zoom.camera.toLayout(anchor), layoutPoint, 0.05))
            previous = zoom.camera.zoom
            if frames > 240 { break }
        }
        #expect(frames > 10 && frames < 120)  // ~120 Hz frames, settles well under a second
        #expect(zoom.camera == zoom.target)
    }

    @Test func reduceMotionSnaps() {
        var zoom = TreemapZoomController(viewport: viewport)
        zoom.zoom(by: 3, around: SIMD2(400, 300))
        #expect(zoom.step(dt: 1.0 / 120, reduceMotion: true) == false)
        #expect(zoom.camera == zoom.target)
    }

    @Test func rootClampsAndPanStaysInside() {
        var zoom = TreemapZoomController(viewport: viewport)
        zoom.zoom(by: 0.5, around: SIMD2(100, 100))
        #expect(zoom.target == .identity)

        zoom.zoom(by: 2, around: SIMD2(0, 0))
        zoom.pan(by: SIMD2(500, 500))
        #expect(zoom.target.pan == .zero)
        zoom.pan(by: SIMD2(-5_000, -5_000))
        #expect(near(zoom.target.pan, viewport - viewport * 2))
        zoom.zoom(by: 1_000, around: SIMD2(10, 10))
        #expect(zoom.target.zoom == TreemapZoomController.maxZoom)
    }

    @Test func thresholdsDriveProgressiveDrillAndPop() {
        var zoom = TreemapZoomController(viewport: viewport)
        zoom.zoom(by: 2.0, around: SIMD2(400, 300))
        #expect(zoom.pendingTransition(canDrill: true) == .none)
        zoom.zoom(by: 1.15, around: SIMD2(400, 300))
        #expect(zoom.target.zoom >= TreemapZoomController.drillThreshold)
        #expect(zoom.pendingTransition(canDrill: true) == .drill)
        #expect(zoom.pendingTransition(canDrill: false) == .none)

        var nested = TreemapZoomController(viewport: viewport)
        nested.canPop = true
        nested.zoom(by: 0.9, around: SIMD2(400, 300))
        #expect(nested.pendingTransition(canDrill: true) == .none)
        nested.zoom(by: 0.88, around: SIMD2(400, 300))
        #expect(nested.target.zoom <= TreemapZoomController.popThreshold)
        #expect(nested.pendingTransition(canDrill: false) == .pop)
        // At the root there is nothing to pop to.
        var root = TreemapZoomController(viewport: viewport)
        root.zoom(by: 0.5, around: SIMD2(400, 300))
        #expect(root.pendingTransition(canDrill: false) == .none)
    }

    @Test func drillRebaseIsContinuousAndClearsThresholds() {
        var zoom = TreemapZoomController(viewport: viewport)
        let child = CGRect(x: 420, y: 60, width: 300, height: 240)
        let anchor = SIMD2<Float>(Float(child.midX), Float(child.midY))
        zoom.zoom(by: 2.4, around: anchor)
        for _ in 0..<6 { zoom.step(dt: 1.0 / 120, reduceMotion: false) }
        let childCenterOnScreen = zoom.camera.toScreen(anchor)

        zoom.rebaseAfterDrill(childRect: child)
        #expect(zoom.canPop)
        // The child's new full-canvas layout starts where the child was on screen.
        #expect(near(zoom.camera.toScreen(viewport * 0.5), childCenterOnScreen, 0.5))
        #expect(zoom.target.zoom >= 1 && zoom.target.zoom < TreemapZoomController.drillThreshold)
        #expect(zoom.pendingTransition(canDrill: true) == .none)
        #expect(zoom.isAnimating)
    }

    @Test func popRebaseShowsTheOldViewInPlace() {
        var zoom = TreemapZoomController(viewport: viewport)
        zoom.canPop = true
        zoom.zoom(by: 0.8, around: SIMD2(400, 300))
        zoom.snap(to: zoom.target)
        let frameCenter = zoom.camera.toScreen(viewport * 0.5)
        let child = CGRect(x: 100, y: 100, width: 200, height: 150)

        zoom.rebaseAfterPop(childRect: child, parentCanPop: false)
        #expect(!zoom.canPop)
        #expect(near(zoom.camera.toScreen(SIMD2(Float(child.midX), Float(child.midY))), frameCenter, 0.5))
        #expect(zoom.camera.zoom > 1)
        #expect(zoom.target == .identity)
        #expect(zoom.pendingTransition(canDrill: true) == .none)
        while zoom.step(dt: 1.0 / 120, reduceMotion: false) {}
        #expect(zoom.camera == .identity)
    }

    @Test func clickTransitionStartsAtTheBlock() {
        var zoom = TreemapZoomController(viewport: viewport)
        let block = CGRect(x: 40, y: 30, width: 200, height: 150)
        zoom.startTransition(fromScreenRect: block, canPop: true)
        #expect(near(zoom.camera.zoom, 0.25))
        #expect(near(zoom.camera.toScreen(viewport * 0.5), SIMD2(140, 105), 0.5))
        #expect(zoom.target == .identity)
        #expect(zoom.canPop)
    }

    @Test func rendererThemeMatchesShaderLayout() throws {
        #expect(Renderer.themeLayoutIsValid)
        #expect(MemoryLayout<Renderer.Theme>.size == 48)
        #expect(Renderer.Theme.dark.isDark)
        #expect(!Renderer.Theme.light.isDark)
        let source = try String(contentsOf: try #require(Renderer.shaderSourceURL()), encoding: .utf8)
        #expect(source.contains("static_assert(sizeof(Theme) == 48"))
    }
}
