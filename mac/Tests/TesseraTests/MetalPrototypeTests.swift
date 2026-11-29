import CTesseraCore
import Foundation
import Metal
import Testing

@testable import Tessera

private func rect(
    _ x: Float, _ y: Float, _ w: Float, _ h: Float,
    node: UInt32, depth: UInt16, directory: Bool = false
) -> TsRect {
    TsRect(
        x: x, y: y, w: w, h: h, node: node, depth: depth, color: UInt8(node % 10),
        flags: directory ? TsRect.directoryFlag : 0)
}

@Suite("M1 Metal prototype")
struct MetalPrototypeTests {
    @Test func uniformsAre32BytesWithShaderOffsets() throws {
        typealias U = Renderer.Uniforms
        #expect(Renderer.uniformsLayoutIsValid)
        #expect(MemoryLayout<U>.size == 32)
        #expect(MemoryLayout<U>.stride == 32)
        #expect(MemoryLayout<U>.alignment == 8)
        #expect(MemoryLayout<U>.offset(of: \U.viewport) == 0)
        #expect(MemoryLayout<U>.offset(of: \U.scale) == 8)
        #expect(MemoryLayout<U>.offset(of: \U.zoom) == 12)
        #expect(MemoryLayout<U>.offset(of: \U.pan) == 16)
        #expect(MemoryLayout<U>.offset(of: \U.hoveredNode) == 24)
        #expect(MemoryLayout<U>.offset(of: \U.reserved) == 28)

        // The shader asserts the same layout at compile time.
        let source = try String(contentsOf: try #require(Renderer.shaderSourceURL()), encoding: .utf8)
        #expect(source.contains("static_assert(sizeof(Uniforms) == 32"))
        #expect(source.contains("static_assert(__builtin_offsetof(Uniforms, hoveredNode) == 24"))
    }

    @Test func defaultUniformsKeepM0Picture() {
        let uniforms = Renderer.Uniforms(viewport: SIMD2(800, 600), scale: 2)
        #expect(uniforms.zoom == 1)
        #expect(uniforms.pan == .zero)
        #expect(uniforms.hoveredNode == UInt32.max)
        #expect(Renderer.noHoveredNode == UInt32.max)
    }

    @Test func cameraRoundTrips() {
        let camera = TreemapCamera(zoom: 3.5, pan: SIMD2(-120, 40))
        let point = SIMD2<Float>(321.25, 87.5)
        let back = camera.toLayout(camera.toScreen(point))
        #expect(abs(back.x - point.x) < 1e-3 && abs(back.y - point.y) < 1e-3)
        #expect(TreemapCamera.identity.toScreen(point) == point)
    }

    @Test func hitGridPrefersChildOverOverlappingParent() {
        let rects = [
            rect(0, 0, 100, 100, node: 10, depth: 0, directory: true),
            rect(10, 20, 50, 50, node: 11, depth: 1, directory: true),
            rect(15, 25, 10, 10, node: 12, depth: 2),
        ]
        let grid = HitGrid(rects: rects, columns: 8, rows: 8)
        #expect(grid.hitRect(screenPoint: SIMD2(20, 30), camera: .identity, in: rects)?.node == 12)
        #expect(grid.hitRect(screenPoint: SIMD2(50, 60), camera: .identity, in: rects)?.node == 11)
        #expect(grid.hitRect(screenPoint: SIMD2(90, 5), camera: .identity, in: rects)?.node == 10)
        // Half-open edges: the right/bottom edge belongs to the neighbour.
        #expect(grid.hitRect(screenPoint: SIMD2(25, 30), camera: .identity, in: rects)?.node == 11)
    }

    @Test func hitGridInvertsZoomAndPan() {
        let rects = [
            rect(0, 0, 200, 100, node: 0, depth: 0, directory: true),
            rect(100, 50, 20, 10, node: 1, depth: 1),
        ]
        let grid = HitGrid(rects: rects, columns: 16, rows: 8)
        let camera = TreemapCamera(zoom: 4, pan: SIMD2(-380, -190))
        // Layout (105, 52) maps to screen (40, 18).
        let screen = camera.toScreen(SIMD2(105, 52))
        #expect(screen == SIMD2(40, 18))
        #expect(grid.hitTest(screenPoint: screen, camera: camera, in: rects) == 1)
        // Same screen point without the camera lands on the root.
        #expect(grid.hitTest(screenPoint: screen, camera: .identity, in: rects) == 0)
        // Panned off the layout entirely.
        #expect(grid.hitTest(screenPoint: SIMD2(-10, 5), camera: .identity, in: rects) == nil)
    }

    @Test func hitGridReturnsNilOnBlankSpace() {
        let rects = [
            rect(0, 0, 40, 40, node: 1, depth: 1),
            rect(60, 60, 40, 40, node: 2, depth: 1),
        ]
        let grid = HitGrid(rects: rects, columns: 10, rows: 10)
        #expect(grid.hitTest(screenPoint: SIMD2(50, 50), camera: .identity, in: rects) == nil)
        #expect(grid.hitTest(screenPoint: SIMD2(80, 10), camera: .identity, in: rects) == nil)
        #expect(grid.hitTest(screenPoint: SIMD2(.nan, 10), camera: .identity, in: rects) == nil)
        #expect(grid.hitTest(screenPoint: SIMD2(1000, 1000), camera: .identity, in: rects) == nil)
        #expect(grid.hitTest(screenPoint: SIMD2(10, 10), camera: .identity, in: rects) == 0)
    }

    @Test func hitGridMatchesBruteForceOnSyntheticLayout() {
        let shape = SyntheticTreemap.Shape(totalNodes: 30_000, topDirectories: 12, subdirectoriesPerTop: 10)
        let rects = SyntheticTreemap.generate(shape)
        let grid = HitGrid(rects: rects, columns: 128, rows: 72)
        var rng = SplitMix64(seed: 42)
        for _ in 0..<2_000 {
            let camera = TreemapCamera(
                zoom: 1 + Float(rng.nextUnit()) * 7,
                pan: SIMD2(Float(rng.nextUnit()) * -2000, Float(rng.nextUnit()) * -1000))
            let screen = SIMD2(Float(rng.nextUnit()) * 1280, Float(rng.nextUnit()) * 720)
            let point = camera.toLayout(screen)
            let expected = rects.lastIndex {
                point.x >= $0.x && point.x < $0.x + $0.w && point.y >= $0.y && point.y < $0.y + $0.h
            }
            #expect(grid.hitTest(screenPoint: screen, camera: camera, in: rects) == expected)
        }
    }

    @Test func syntheticTreemapIsLayeredAndDrawOrdered() {
        let shape = SyntheticTreemap.Shape(totalNodes: 20_000)
        let rects = SyntheticTreemap.generate(shape)
        #expect(rects.count == 20_000)
        #expect(rects[0].depth == 0 && rects[0].isDirectory)
        #expect(rects[0].w == shape.canvas.x && rects[0].h == shape.canvas.y)
        #expect(rects.enumerated().allSatisfy { $0.element.node == UInt32($0.offset) })
        // Parents are written before children, so depth never decreases.
        #expect(zip(rects, rects.dropFirst()).allSatisfy { $0.depth <= $1.depth })
        #expect(rects.filter(\.isDirectory).count == shape.directoryCount)
        #expect(rects.contains { $0.isCleanable && !$0.isDirectory })
        #expect(Set(rects.map(\.color)).count == 10)
        #expect(rects.allSatisfy { $0.w >= 0 && $0.h >= 0 && $0.x >= 0 && $0.y >= 0 })
    }

    @MainActor
    @Test func offscreenRenderSmokeTestWithHoverAndCamera() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let renderer = try Renderer()
        let rects = SyntheticTreemap.generate(
            SyntheticTreemap.Shape(totalNodes: 3_000, topDirectories: 6, subdirectoriesPerTop: 5,
                canvas: SIMD2(320, 180)))
        rects.withUnsafeBufferPointer { renderer.upload(rects: $0) }
        #expect(renderer.instanceCount == 3_000)

        let texture = try #require(renderer.makeRenderTarget(width: 640, height: 360, storageMode: .shared))
        let viewport = CGSize(width: 320, height: 180)
        func render() throws -> [UInt8] {
            let buffer = try #require(renderer.renderOffscreen(to: texture, viewport: viewport, scale: 2))
            #expect(buffer.status == .completed)
            var pixels = [UInt8](repeating: 0, count: 640 * 360 * 4)
            texture.getBytes(
                &pixels, bytesPerRow: 640 * 4, from: MTLRegionMake2D(0, 0, 640, 360), mipmapLevel: 0)
            return pixels
        }

        let plain = try render()
        // Something other than the clear colour was drawn.
        #expect(Set(stride(from: 0, to: plain.count, by: 4).map { plain[$0 + 1] }).count > 8)

        // Hovering a top-level folder adds a visible outline.
        renderer.hoveredNode = rects[1].node
        let hovered = try render()
        #expect(hovered != plain)

        // Clearing hover restores the exact M0 picture.
        renderer.hoveredNode = Renderer.noHoveredNode
        #expect(try render() == plain)

        // Zoom/pan is a pure camera change on the same buffer.
        renderer.camera = TreemapCamera(zoom: 2, pan: SIMD2(-160, -90))
        #expect(try render() != plain)
        #expect(renderer.instanceCount == 3_000)
    }

    @MainActor
    @Test func headlessBenchmarkRunsAtSmallScale() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        var config = MetalBenchmark.Configuration()
        config.totalNodes = 20_000
        config.activeTiers = [5_000]
        config.canvas = SIMD2(320, 180)
        config.frames = 6
        config.hoverQueries = 2_048
        let report = try MetalBenchmark.run(config, log: { _ in })
        #expect(report.scenarios.count == 2)
        #expect(report.scenarios[0].instances == 20_000)
        #expect(report.scenarios[1].instances == 5_000)
        #expect(report.scenarios.allSatisfy { $0.gpu.p50 > 0 && $0.frame.p99 >= $0.gpu.p50 })
    }
}
