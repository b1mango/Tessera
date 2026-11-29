import AppKit
import QuartzCore
import SwiftUI

/// SwiftUI wrapper for the Metal treemap canvas.
struct TreemapView: NSViewRepresentable {
    let model: AppModel

    func makeNSView(context: Context) -> TreemapNSView {
        TreemapNSView(model: model)
    }

    func updateNSView(_ nsView: TreemapNSView, context: Context) {}
}

/// Layer-backed AppKit view that re-lays out on size or scale changes.
final class TreemapNSView: NSView {
    private let model: AppModel
    private let metalLayer = CAMetalLayer()
    private var layoutHandle: CoreLayout?
    private var hitGrid: HitGrid?
    private var lastSize: CGSize = .zero
    private var lastScale: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayer()
        addTrackingArea(
            NSTrackingArea(
                rect: .zero,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self
            ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func makeBackingLayer() -> CALayer {
        metalLayer
    }

    override var isOpaque: Bool { true }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refresh()
    }

    override func layout() {
        super.layout()
        refresh()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh(force: true)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refresh(force: true)
    }

    private var backingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func configureLayer() {
        metalLayer.device = model.renderer?.device
        metalLayer.pixelFormat = Renderer.pixelFormat
        metalLayer.framebufferOnly = true
        metalLayer.isOpaque = true
        metalLayer.presentsWithTransaction = true
        metalLayer.colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        metalLayer.backgroundColor = CGColor(srgbRed: 0.102, green: 0.110, blue: 0.122, alpha: 1)
    }

    private func refresh(force: Bool = false) {
        let size = bounds.size
        let scale = backingScale
        guard size.width >= 1, size.height >= 1 else { return }
        guard force || size != lastSize || scale != lastScale else { return }
        lastSize = size
        lastScale = scale

        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: size.width * scale, height: size.height * scale)

        layoutHandle = model.computeLayout(size: size)
        hitGrid = layoutHandle?.withRectsBuffer { HitGrid(rects: $0, columns: 64, rows: 36) }
        guard let renderer = model.renderer else { return }
        renderer.hoveredNode = Renderer.noHoveredNode
        if let layoutHandle {
            renderer.upload(layoutHandle)
        }
        renderer.draw(in: metalLayer, viewport: size, scale: scale)
    }

    // MARK: Hover

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        updateHover(at: nil)
    }

    /// O(1) uniform-grid lookup, then a redraw only when the hovered block changes.
    private func updateHover(at location: CGPoint?) {
        guard let renderer = model.renderer else { return }
        var node = Renderer.noHoveredNode
        if let location, let hitGrid, let layoutHandle {
            // AppKit's origin is bottom-left; the layout's is top-left.
            let point = SIMD2(Float(location.x), Float(bounds.height - location.y))
            node = layoutHandle.withRectsBuffer { rects in
                hitGrid.hitTest(screenPoint: point, camera: renderer.camera, in: rects)
                    .map { rects[$0].node } ?? Renderer.noHoveredNode
            }
        }
        guard node != renderer.hoveredNode, lastSize.width >= 1, lastSize.height >= 1 else { return }
        renderer.hoveredNode = node
        renderer.draw(in: metalLayer, viewport: lastSize, scale: lastScale)
    }
}
