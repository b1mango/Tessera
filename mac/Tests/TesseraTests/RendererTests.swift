import Foundation
import Metal
import Testing

@testable import Tessera

@Suite("Metal renderer")
struct RendererTests {
    @Test func shaderSourceIsBundled() throws {
        let url = try #require(Renderer.shaderSourceURL())
        let source = try String(contentsOf: url, encoding: .utf8)
        #expect(source.contains(Renderer.vertexFunctionName))
        #expect(source.contains(Renderer.fragmentFunctionName))
    }

    @Test func uniformsMatchShaderLayout() {
        #expect(MemoryLayout<Renderer.Uniforms>.size == 16)
        #expect(MemoryLayout<Renderer.Uniforms>.stride == 16)
    }

    @Test func shaderCompilesAtRuntime() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let library = try Renderer.makeLibrary(device: device)
        #expect(library.makeFunction(name: Renderer.vertexFunctionName) != nil)
        #expect(library.makeFunction(name: Renderer.fragmentFunctionName) != nil)
    }

    @MainActor
    @Test func rendererUploadsEveryRect() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let renderer = try Renderer()
        let tree = try #require(CoreTree.demo())
        let layout = try #require(tree.computeLayout(width: 800, height: 600))
        renderer.upload(layout)
        #expect(renderer.instanceCount == layout.count)
    }

    @Test func localizedStringsResolve() {
        let title = L10n.string("app.title")
        #expect(title != "app.title")
        #expect(["方寸", "Tessera"].contains(title))
    }
}
