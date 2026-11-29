import CTesseraCore
import Foundation
import Metal
import QuartzCore

enum RendererError: Error, Equatable {
    case noDevice
    case shaderNotFound
    case missingFunction(String)
    case commandQueueUnavailable
}

/// Camera applied on the GPU: `screen = layout * zoom + pan`, in points.
///
/// Zoom animations and panning only change this value; the layout buffer is
/// never recomputed while the camera moves (§5.4).
struct TreemapCamera: Equatable, Sendable {
    var zoom: Float = 1
    var pan: SIMD2<Float> = .zero

    static let identity = TreemapCamera()

    func toScreen(_ point: SIMD2<Float>) -> SIMD2<Float> {
        point * zoom + pan
    }

    func toLayout(_ point: SIMD2<Float>) -> SIMD2<Float> {
        (point - pan) / zoom
    }
}

/// Draws every layout rectangle with one instanced Metal draw call.
@MainActor
final class Renderer {
    nonisolated static let vertexFunctionName = "treemap_vertex"
    nonisolated static let fragmentFunctionName = "treemap_fragment"
    nonisolated static let pixelFormat = MTLPixelFormat.bgra8Unorm
    nonisolated static let clearColor = MTLClearColor(red: 0.102, green: 0.110, blue: 0.122, alpha: 1)
    /// `Uniforms.hoveredNode` value meaning "nothing hovered".
    nonisolated static let noHoveredNode = UInt32.max

    /// Mirrors `Uniforms` in Shaders.metal (32 bytes, 8-byte aligned).
    struct Uniforms {
        var viewport: SIMD2<Float>
        var scale: Float
        var zoom: Float = 1
        var pan: SIMD2<Float> = .zero
        var hoveredNode: UInt32 = Renderer.noHoveredNode
        var reserved: UInt32 = 0
    }

    /// Swift-side counterpart of the `static_assert`s in Shaders.metal.
    nonisolated static let uniformsLayoutIsValid: Bool = {
        typealias U = Uniforms
        return MemoryLayout<U>.size == 32
            && MemoryLayout<U>.stride == 32
            && MemoryLayout<U>.alignment == 8
            && MemoryLayout<U>.offset(of: \U.viewport) == 0
            && MemoryLayout<U>.offset(of: \U.scale) == 8
            && MemoryLayout<U>.offset(of: \U.zoom) == 12
            && MemoryLayout<U>.offset(of: \U.pan) == 16
            && MemoryLayout<U>.offset(of: \U.hoveredNode) == 24
            && MemoryLayout<U>.offset(of: \U.reserved) == 28
    }()

    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var instanceBuffer: MTLBuffer?
    private(set) var instanceCount = 0

    /// Camera transform applied by the vertex shader.
    var camera = TreemapCamera.identity
    /// `TsRect.node` drawn with the hover outline.
    var hoveredNode = Renderer.noHoveredNode

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
        precondition(Self.uniformsLayoutIsValid, "Renderer.Uniforms must match Shaders.metal")
        guard let device else { throw RendererError.noDevice }
        guard let queue = device.makeCommandQueue() else {
            throw RendererError.commandQueueUnavailable
        }
        let library = try Self.makeLibrary(device: device)
        guard let vertex = library.makeFunction(name: Self.vertexFunctionName) else {
            throw RendererError.missingFunction(Self.vertexFunctionName)
        }
        guard let fragment = library.makeFunction(name: Self.fragmentFunctionName) else {
            throw RendererError.missingFunction(Self.fragmentFunctionName)
        }

        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.label = "Treemap"
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        let color = descriptor.colorAttachments[0]
        color?.pixelFormat = Self.pixelFormat
        color?.isBlendingEnabled = true
        color?.sourceRGBBlendFactor = .sourceAlpha
        color?.destinationRGBBlendFactor = .oneMinusSourceAlpha
        color?.sourceAlphaBlendFactor = .one
        color?.destinationAlphaBlendFactor = .oneMinusSourceAlpha

        self.device = device
        self.commandQueue = queue
        self.pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// Prefers the app bundle, then the SwiftPM resource bundle.
    nonisolated static func shaderSourceURL() -> URL? {
        if let url = Bundle.main.url(forResource: "Shaders", withExtension: "metal") {
            return url
        }
        if let bundle = ResourceBundle.packaged,
            let url = bundle.url(forResource: "Shaders", withExtension: "metal")
        {
            return url
        }
        return Bundle.module.url(forResource: "Shaders", withExtension: "metal")
    }

    nonisolated static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        guard let url = shaderSourceURL() else { throw RendererError.shaderNotFound }
        let source = try String(contentsOf: url, encoding: .utf8)
        return try device.makeLibrary(source: source, options: nil)
    }

    /// Uploads straight from the Rust-owned buffer; no intermediate Swift array.
    func upload(_ layout: CoreLayout) {
        layout.withRectsBuffer { upload(rects: $0) }
    }

    /// Copies rectangles into a fresh GPU buffer.
    func upload(rects: UnsafeBufferPointer<TsRect>) {
        guard let base = rects.baseAddress, !rects.isEmpty else {
            setInstances(nil, count: 0)
            return
        }
        // A fresh buffer avoids overwriting one the GPU may still read.
        let buffer = device.makeBuffer(
            bytes: base,
            length: rects.count * MemoryLayout<TsRect>.stride,
            options: .storageModeShared
        )
        setInstances(buffer, count: rects.count)
    }

    /// Uses an existing buffer of `count` packed `TsRect`s without copying.
    func setInstances(_ buffer: MTLBuffer?, count: Int) {
        guard let buffer, count > 0,
            buffer.length >= count * MemoryLayout<TsRect>.stride
        else {
            instanceBuffer = nil
            instanceCount = 0
            return
        }
        instanceBuffer = buffer
        instanceCount = count
    }

    func uniforms(viewport: CGSize, scale: CGFloat) -> Uniforms {
        Uniforms(
            viewport: SIMD2(Float(viewport.width), Float(viewport.height)),
            scale: Float(scale),
            zoom: camera.zoom,
            pan: camera.pan,
            hoveredNode: hoveredNode
        )
    }

    /// Encodes one frame that clears `target` and draws every instance.
    @discardableResult
    func encode(
        into commandBuffer: MTLCommandBuffer,
        target: MTLTexture,
        viewport: CGSize,
        scale: CGFloat
    ) -> Bool {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = Self.clearColor

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            return false
        }
        if let instanceBuffer, instanceCount > 0 {
            var uniforms = uniforms(viewport: viewport, scale: scale)
            let length = MemoryLayout<Uniforms>.stride
            encoder.setRenderPipelineState(pipeline)
            encoder.setVertexBuffer(instanceBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&uniforms, length: length, index: 1)
            encoder.setFragmentBytes(&uniforms, length: length, index: 0)
            encoder.drawPrimitives(
                type: .triangleStrip,
                vertexStart: 0,
                vertexCount: 4,
                instanceCount: instanceCount
            )
        }
        encoder.endEncoding()
        return true
    }

    func draw(in layer: CAMetalLayer, viewport: CGSize, scale: CGFloat) {
        guard viewport.width > 0, viewport.height > 0,
            let drawable = layer.nextDrawable(),
            let commandBuffer = commandQueue.makeCommandBuffer(),
            encode(into: commandBuffer, target: drawable.texture, viewport: viewport, scale: scale)
        else { return }

        if layer.presentsWithTransaction {
            commandBuffer.commit()
            commandBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }

    /// Creates an offscreen render target; no window or layer is involved.
    func makeRenderTarget(
        width: Int,
        height: Int,
        storageMode: MTLStorageMode = .private
    ) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: Self.pixelFormat,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = storageMode
        return device.makeTexture(descriptor: descriptor)
    }

    /// Renders one frame into `target` and waits for the GPU to finish.
    @discardableResult
    func renderOffscreen(to target: MTLTexture, viewport: CGSize, scale: CGFloat) -> MTLCommandBuffer? {
        guard let commandBuffer = commandQueue.makeCommandBuffer(),
            encode(into: commandBuffer, target: target, viewport: viewport, scale: scale)
        else { return nil }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return commandBuffer
    }
}
