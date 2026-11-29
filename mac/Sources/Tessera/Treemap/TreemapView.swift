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
    private var lastSize: CGSize = .zero
    private var lastScale: CGFloat = 0

    init(model: AppModel) {
        self.model = model
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        configureLayer()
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
        guard let renderer = model.renderer else { return }
        if let layoutHandle {
            renderer.upload(layoutHandle)
        }
        renderer.draw(in: metalLayer, viewport: size, scale: scale)
    }
}
