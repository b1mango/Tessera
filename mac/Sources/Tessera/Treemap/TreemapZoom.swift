import CoreGraphics
import Foundation

/// Pure camera logic for the treemap: ⌘+wheel and pinch zoom around the
/// pointer, smoothing toward a target at display rate, and the thresholds that
/// progressively drill into a child directory or pop back to the parent.
///
/// No AppKit state: `TreemapNSView` feeds events in and reads `camera` out.
struct TreemapZoomController: Equatable, Sendable {
    enum Transition: Equatable, Sendable {
        case none, drill, pop
    }

    /// Zooming past this (target) zoom drills into the directory under the pointer.
    static let drillThreshold: Float = 2.2
    /// Zooming out below this while nested pops back to the parent.
    static let popThreshold: Float = 0.82
    static let maxZoom: Float = 48
    static let minZoomAtRoot: Float = 1
    static let minZoomNested: Float = 0.72
    /// Exponential approach rate (1/s); about 280 ms to settle.
    static let smoothingRate: Float = 16
    /// Zoom per point of precise (trackpad) scrolling, and per wheel line.
    static let preciseSensitivity: Float = 0.0075
    static let lineSensitivity: Float = 0.16

    var viewport: SIMD2<Float>
    var camera = TreemapCamera.identity
    var target = TreemapCamera.identity
    /// Screen point that should stay fixed while the camera approaches the target.
    var anchor: SIMD2<Float>
    /// True when the focus has a parent to pop back to.
    var canPop = false

    init(viewport: SIMD2<Float> = SIMD2(1, 1)) {
        self.viewport = viewport
        self.anchor = viewport * 0.5
    }

    var minZoom: Float { canPop ? Self.minZoomNested : Self.minZoomAtRoot }
    var isAnimating: Bool { camera != target }

    // MARK: Input

    /// Positive when the device physically moved "down" (wheel toward the
    /// user, fingers down), whatever the natural-scrolling setting is.
    static func physicalDownAmount(scrollDeltaY: Float, isDirectionInverted: Bool) -> Float {
        // With natural scrolling AppKit reports deltas inverted from the
        // device; undo that so ⌘ + physical down always zooms in.
        isDirectionInverted ? scrollDeltaY : -scrollDeltaY
    }

    /// Multiplicative zoom for one ⌘+scroll event: > 1 zooms in.
    static func zoomFactor(scrollDeltaY: Float, isDirectionInverted: Bool, hasPreciseDeltas: Bool) -> Float {
        let down = physicalDownAmount(scrollDeltaY: scrollDeltaY, isDirectionInverted: isDirectionInverted)
        let sensitivity = hasPreciseDeltas ? preciseSensitivity : lineSensitivity
        return exp(min(max(down * sensitivity, -0.9), 0.9))
    }

    /// Scales the target around a screen anchor; that layout point stays put.
    mutating func zoom(by factor: Float, around point: SIMD2<Float>) {
        guard factor.isFinite, factor > 0 else { return }
        let base = target
        let zoom = min(max(base.zoom * factor, minZoom), Self.maxZoom)
        let layoutPoint = base.toLayout(point)
        anchor = point
        target = clamped(TreemapCamera(zoom: zoom, pan: point - layoutPoint * zoom))
    }

    mutating func scroll(deltaY: Float, isDirectionInverted: Bool, hasPreciseDeltas: Bool, at point: SIMD2<Float>) {
        zoom(
            by: Self.zoomFactor(
                scrollDeltaY: deltaY, isDirectionInverted: isDirectionInverted, hasPreciseDeltas: hasPreciseDeltas),
            around: point)
    }

    /// Trackpad pinch: `magnification` is the event's incremental value.
    mutating func magnify(_ magnification: Float, at point: SIMD2<Float>) {
        zoom(by: max(0.2, 1 + magnification), around: point)
    }

    /// Plain scrolling pans a zoomed-in canvas immediately (deltas are
    /// already smooth); content follows the fingers.
    mutating func pan(by delta: SIMD2<Float>) {
        guard target.zoom > 1 else { return }
        target = clamped(TreemapCamera(zoom: target.zoom, pan: target.pan + delta))
        camera = clamped(TreemapCamera(zoom: camera.zoom, pan: camera.pan + delta))
    }

    mutating func reset() {
        anchor = viewport * 0.5
        target = .identity
    }

    mutating func snap(to camera: TreemapCamera) {
        self.camera = camera
        target = camera
    }

    /// Keeps zoomed-in content covering the viewport; centres zoomed-out content.
    func clamped(_ camera: TreemapCamera) -> TreemapCamera {
        var result = camera
        if camera.zoom <= 1 {
            result.pan = (viewport - viewport * camera.zoom) * 0.5
        } else {
            let minimum = viewport - viewport * camera.zoom
            result.pan = SIMD2(
                min(max(camera.pan.x, minimum.x), 0),
                min(max(camera.pan.y, minimum.y), 0))
        }
        return result
    }

    // MARK: Animation

    /// Advances the camera toward the target. Returns true while still moving.
    @discardableResult
    mutating func step(dt: Float, reduceMotion: Bool) -> Bool {
        guard camera != target else { return false }
        if reduceMotion {
            camera = target
            return false
        }
        let t = 1 - exp(-max(dt, 0) * Self.smoothingRate)
        // Log-space zoom; the layout point under the anchor moves linearly, so
        // a pure zoom keeps the anchor exactly fixed.
        let fromLayout = camera.toLayout(anchor)
        let toLayout = target.toLayout(anchor)
        let zoom = exp(log(camera.zoom) + (log(target.zoom) - log(camera.zoom)) * t)
        let layoutPoint = fromLayout + (toLayout - fromLayout) * t
        camera = TreemapCamera(zoom: zoom, pan: anchor - layoutPoint * zoom)
        let panError = camera.pan - target.pan
        if abs(log(camera.zoom / target.zoom)) < 0.0015, abs(panError.x) < 0.2, abs(panError.y) < 0.2 {
            camera = target
            return false
        }
        return true
    }

    // MARK: Progressive drill / pop

    /// Which focus change the current target asks for.
    func pendingTransition(canDrill: Bool) -> Transition {
        if canDrill && target.zoom >= Self.drillThreshold { return .drill }
        if canPop && target.zoom <= Self.popThreshold { return .pop }
        return .none
    }

    /// Re-bases the camera after the focus moved into a child whose rectangle
    /// (in the old layout) is `child`. The new layout fills the viewport, so
    /// the camera starts where the child is on screen and keeps the remaining
    /// zoom intent, staying clear of both thresholds.
    mutating func rebaseAfterDrill(childRect child: CGRect) {
        let origin = camera.toScreen(SIMD2(Float(child.minX), Float(child.minY)))
        let size = SIMD2(Float(child.width), Float(child.height)) * camera.zoom
        let zoom = max(min(size.x / viewport.x, size.y / viewport.y), 0.05)
        let fitted = viewport * zoom
        let start = TreemapCamera(zoom: zoom, pan: origin + (size - fitted) * 0.5)
        let intent = target.zoom / max(camera.zoom, 0.0001)
        let targetZoom = min(max(zoom * intent, 1), Self.drillThreshold * 0.9)
        canPop = true
        camera = start
        let layoutAnchor = start.toLayout(anchor)
        target = clamped(TreemapCamera(zoom: targetZoom, pan: anchor - layoutAnchor * targetZoom))
    }

    /// Re-bases the camera after the focus moved to the parent, where the old
    /// focus occupies `child` in the new layout. The old view appears in place
    /// and settles to the parent's identity view.
    mutating func rebaseAfterPop(childRect child: CGRect, parentCanPop: Bool) {
        let frameOrigin = camera.toScreen(.zero)
        let frameSize = viewport * camera.zoom
        let childSize = SIMD2(max(Float(child.width), 0.001), max(Float(child.height), 0.001))
        let zoom = camera.zoom * sqrt((viewport.x * viewport.y) / (childSize.x * childSize.y))
        let childCenter = SIMD2(Float(child.midX), Float(child.midY))
        let frameCenter = frameOrigin + frameSize * 0.5
        canPop = parentCanPop
        camera = TreemapCamera(zoom: min(zoom, Self.maxZoom), pan: frameCenter - childCenter * min(zoom, Self.maxZoom))
        anchor = frameCenter
        target = .identity
    }

    /// Animated focus change requested by a click, key or breadcrumb: the
    /// camera starts where the destination block sits and settles at identity.
    mutating func startTransition(fromScreenRect rect: CGRect, canPop: Bool) {
        let size = SIMD2(Float(rect.width), Float(rect.height))
        let zoom = max(min(size.x / viewport.x, size.y / viewport.y), 0.02)
        let fitted = viewport * zoom
        let origin = SIMD2(Float(rect.minX), Float(rect.minY)) + (size - fitted) * 0.5
        self.canPop = canPop
        camera = TreemapCamera(zoom: zoom, pan: origin)
        anchor = viewport * 0.5
        target = .identity
    }
}
