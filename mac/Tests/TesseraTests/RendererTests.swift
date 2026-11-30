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
        // M1 grew Uniforms from 16 to 32 bytes (camera + hover state).
        #expect(MemoryLayout<Renderer.Uniforms>.size == 32)
        #expect(MemoryLayout<Renderer.Uniforms>.stride == 32)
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

    @MainActor
    @Test func glassAndClassicThemesRenderOffscreen() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let renderer = try Renderer()
        let tree = try #require(CoreTree.demo())
        let layout = try #require(tree.computeViewLayout(width: 640, height: 480))
        renderer.upload(layout)
        let target = try #require(renderer.makeRenderTarget(width: 640, height: 480))
        for style in TreemapVisualStyle.allCases {
            for dark in [true, false] {
                renderer.theme = Renderer.Theme.make(dark: dark, style: style)
                #expect(renderer.theme.isGlass == (style == .glass))
                let cb = renderer.renderOffscreen(to: target, viewport: CGSize(width: 640, height: 480), scale: 1)
                #expect(cb != nil)
            }
        }
    }

    @Test func localizedStringsResolve() {
        let title = L10n.string("app.title")
        #expect(title != "app.title")
        #expect(["方寸", "Tessera"].contains(title))
    }
}
