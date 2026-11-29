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

/// Draws every layout rectangle with one instanced Metal draw call.
@MainActor
final class Renderer {
    nonisolated static let vertexFunctionName = "treemap_vertex"
    nonisolated static let fragmentFunctionName = "treemap_fragment"
    nonisolated static let pixelFormat = MTLPixelFormat.bgra8Unorm
    nonisolated static let clearColor = MTLClearColor(red: 0.102, green: 0.110, blue: 0.122, alpha: 1)

    /// Mirrors `Uniforms` in Shaders.metal (16 bytes).
    struct Uniforms {
        var viewport: SIMD2<Float>
        var scale: Float
        var reserved: Float = 0
    }

    let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLRenderPipelineState
    private var instanceBuffer: MTLBuffer?
    private(set) var instanceCount = 0

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) throws {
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
        layout.withRectsBuffer { rects in
            guard let base = rects.baseAddress, !rects.isEmpty else {
                instanceBuffer = nil
                instanceCount = 0
                return
            }
            // A fresh buffer avoids overwriting one the GPU may still read.
            instanceBuffer = device.makeBuffer(
                bytes: base,
                length: rects.count * MemoryLayout<TsRect>.stride,
                options: .storageModeShared
            )
            instanceCount = instanceBuffer == nil ? 0 : rects.count
        }
    }

    func draw(in layer: CAMetalLayer, viewport: CGSize, scale: CGFloat) {
        guard viewport.width > 0, viewport.height > 0,
            let drawable = layer.nextDrawable(),
            let commandBuffer = commandQueue.makeCommandBuffer()
        else { return }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = Self.clearColor

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let instanceBuffer, instanceCount > 0 {
            var uniforms = Uniforms(
                viewport: SIMD2(Float(viewport.width), Float(viewport.height)),
                scale: Float(scale)
            )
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

        if layer.presentsWithTransaction {
            commandBuffer.commit()
            commandBuffer.waitUntilScheduled()
            drawable.present()
        } else {
            commandBuffer.present(drawable)
            commandBuffer.commit()
        }
    }
}
