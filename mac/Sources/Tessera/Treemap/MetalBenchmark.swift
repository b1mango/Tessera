import CTesseraCore
import Darwin
import Foundation
import Metal
import QuartzCore

// MARK: - Synthetic data

/// Deterministic SplitMix64 generator so every benchmark run is reproducible.
struct SplitMix64 {
    private var state: UInt64

    init(seed: UInt64) {
        state = seed
    }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in [0, 1).
    mutating func nextUnit() -> Double {
        Double(next() >> 11) * 0x1.0p-53
    }
}

/// A layered synthetic treemap: one root, top-level folders, subfolders and
/// leaves, laid out with title bars and written in draw order (parents first).
/// Rectangle `i` describes node `i`.
enum SyntheticTreemap {
    struct Shape: Sendable {
        var totalNodes: Int
        var topDirectories = 40
        var subdirectoriesPerTop = 50
        var canvas = SIMD2<Float>(1280, 720)
        var seed: UInt64 = 0x7E55_E2A0_2026_1129

        var subdirectoryCount: Int { topDirectories * subdirectoriesPerTop }
        var directoryCount: Int { 1 + topDirectories + subdirectoryCount }
        var leafCount: Int { totalNodes - directoryCount }
        var isValid: Bool {
            topDirectories > 0 && subdirectoriesPerTop > 0 && leafCount >= subdirectoryCount
                && canvas.x > 0 && canvas.y > 0
        }
    }

    static let titleBarHeight: Float = 14

    private struct Box {
        var x: Float
        var y: Float
        var w: Float
        var h: Float
    }

    static func generate(_ shape: Shape) -> [TsRect] {
        [TsRect](unsafeUninitializedCapacity: shape.totalNodes) { buffer, initialized in
            generate(shape, into: buffer)
            initialized = shape.totalNodes
        }
    }

    /// Fills `out`, which must hold exactly `shape.totalNodes` rectangles.
    static func generate(_ shape: Shape, into out: UnsafeMutableBufferPointer<TsRect>) {
        precondition(shape.isValid, "invalid synthetic treemap shape")
        precondition(out.count == shape.totalNodes, "output buffer size mismatch")
        let tops = shape.topDirectories
        let perTop = shape.subdirectoriesPerTop
        let subs = shape.subdirectoryCount
        let leaves = shape.leafCount
        var rng = SplitMix64(seed: shape.seed)

        // Leaves per subfolder: uneven but every folder has at least one.
        let raw = (0..<subs).map { _ in 0.4 + rng.nextUnit() * 1.2 }
        let rawSum = raw.reduce(0, +)
        var leafCounts = raw.map { max(1, Int($0 / rawSum * Double(leaves))) }
        var assigned = leafCounts.reduce(0, +)
        var cursor = 0
        while assigned < leaves {
            leafCounts[cursor % subs] += 1
            assigned += 1
            cursor += 1
        }
        while assigned > leaves {
            if leafCounts[cursor % subs] > 1 {
                leafCounts[cursor % subs] -= 1
                assigned -= 1
            }
            cursor += 1
        }
        var leafStart = [Int](repeating: 0, count: subs + 1)
        for index in 0..<subs {
            leafStart[index + 1] = leafStart[index] + leafCounts[index]
        }

        // Heavy-tailed (Pareto) file sizes, like real disks.
        let leafWeights = (0..<leaves).map { _ in min(pow(1 - rng.nextUnit(), -1 / 1.1), 1e5) }
        let cleanable = (0..<subs).map { _ in rng.nextUnit() < 0.12 }
        var subWeights = [Double](repeating: 0, count: subs)
        for index in 0..<subs {
            subWeights[index] = leafWeights[leafStart[index]..<leafStart[index + 1]].reduce(0, +)
        }
        var topWeights = [Double](repeating: 0, count: tops)
        for top in 0..<tops {
            topWeights[top] = subWeights[(top * perTop)..<((top + 1) * perTop)].reduce(0, +)
        }

        let dir = UInt8(truncatingIfNeeded: TS_RECT_FLAG_DIR)
        let clean = UInt8(truncatingIfNeeded: TS_RECT_FLAG_CLEANABLE)
        let subBase = 1 + tops
        let leafBase = 1 + tops + subs
        var prefix: [Double] = []

        let root = Box(x: 0, y: 0, w: shape.canvas.x, h: shape.canvas.y)
        out[0] = rect(root, node: 0, depth: 0, color: 0, flags: dir)
        layout(topWeights[...], in: content(of: root), prefix: &prefix) { top, box in
            out[1 + top] = rect(box, node: 1 + top, depth: 1, color: UInt8(top % 10), flags: dir)
        }
        for top in 0..<tops {
            let range = (top * perTop)..<((top + 1) * perTop)
            layout(subWeights[range], in: content(of: box(out[1 + top])), prefix: &prefix) { sub, box in
                let index = top * perTop + sub
                let flags = dir | (cleanable[index] ? clean : 0)
                out[subBase + index] = rect(
                    box, node: subBase + index, depth: 2, color: UInt8(top % 10), flags: flags)
            }
        }
        for sub in 0..<subs {
            let parent = out[subBase + sub]
            let flags: UInt8 = cleanable[sub] ? clean : 0
            let first = leafStart[sub]
            let range = first..<leafStart[sub + 1]
            layout(leafWeights[range], in: content(of: box(parent)), prefix: &prefix) { leaf, box in
                // Mostly the folder's category, with some mixed file types.
                let roll = rng.next()
                let color = roll % 10 < 3 ? UInt8((roll >> 8) % 10) : parent.color
                let index = leafBase + first + leaf
                out[index] = rect(box, node: index, depth: 3, color: color, flags: flags)
            }
        }
    }

    private static func rect(_ box: Box, node: Int, depth: UInt16, color: UInt8, flags: UInt8) -> TsRect {
        TsRect(
            x: box.x, y: box.y, w: box.w, h: box.h,
            node: UInt32(truncatingIfNeeded: node), depth: depth, color: color, flags: flags)
    }

    private static func box(_ rect: TsRect) -> Box {
        Box(x: rect.x, y: rect.y, w: rect.w, h: rect.h)
    }

    /// Children area: 1pt padding plus a one-line title bar when it fits.
    private static func content(of box: Box) -> Box {
        let pad: Float = box.w > 4 && box.h > 4 ? 1 : 0
        let header: Float = box.w >= 48 && box.h >= 48 ? titleBarHeight : 0
        return Box(
            x: box.x + pad,
            y: box.y + pad + header,
            w: max(0, box.w - 2 * pad),
            h: max(0, box.h - 2 * pad - header)
        )
    }

    /// Weighted binary-split layout: halves the weight along the longer side,
    /// which keeps aspect ratios close to squarified at O(n log n).
    private static func layout(
        _ weights: ArraySlice<Double>,
        in box: Box,
        prefix: inout [Double],
        emit: (Int, Box) -> Void
    ) {
        guard !weights.isEmpty else { return }
        prefix.removeAll(keepingCapacity: true)
        prefix.append(0)
        var running = 0.0
        for weight in weights {
            running += weight
            prefix.append(running)
        }
        prefix.withUnsafeBufferPointer { split($0, 0, weights.count, box, emit) }
    }

    private static func split(
        _ prefix: UnsafeBufferPointer<Double>,
        _ lower: Int,
        _ upper: Int,
        _ box: Box,
        _ emit: (Int, Box) -> Void
    ) {
        if upper - lower == 1 {
            emit(lower, box)
            return
        }
        let total = prefix[upper] - prefix[lower]
        let half = prefix[lower] + total / 2
        var low = lower + 1
        var high = upper - 1
        while low < high {
            let middle = (low + high) / 2
            if prefix[middle] < half { low = middle + 1 } else { high = middle }
        }
        var pivot = low
        if pivot - 1 > lower, abs(prefix[pivot - 1] - half) < abs(prefix[pivot] - half) {
            pivot -= 1
        }
        let fraction = total > 0 ? Float((prefix[pivot] - prefix[lower]) / total) : 0.5
        var first = box
        var second = box
        if box.w >= box.h {
            first.w = box.w * fraction
            second.x = box.x + first.w
            second.w = box.w - first.w
        } else {
            first.h = box.h * fraction
            second.y = box.y + first.h
            second.h = box.h - first.h
        }
        split(prefix, lower, pivot, first, emit)
        split(prefix, pivot, upper, second, emit)
    }
}

// MARK: - Measurement helpers

enum ProcessMemory {
    /// `phys_footprint` of this process, the number Activity Monitor shows.
    static func physFootprintBytes() -> UInt64? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? usage.ri_phys_footprint : nil
    }
}

struct Percentiles: Sendable {
    var p50: Double
    var p95: Double
    var p99: Double
    var max: Double
    var mean: Double

    /// Nearest-rank percentiles.
    init(_ values: [Double]) {
        guard !values.isEmpty else {
            self.init(p50: 0, p95: 0, p99: 0, max: 0, mean: 0)
            return
        }
        let sorted = values.sorted()
        func rank(_ q: Double) -> Double {
            sorted[Swift.min(sorted.count - 1, Swift.max(0, Int((q * Double(sorted.count)).rounded(.up)) - 1))]
        }
        self.init(
            p50: rank(0.50), p95: rank(0.95), p99: rank(0.99),
            max: sorted[sorted.count - 1], mean: values.reduce(0, +) / Double(values.count))
    }

    init(p50: Double, p95: Double, p99: Double, max: Double, mean: Double) {
        self.p50 = p50
        self.p95 = p95
        self.p99 = p99
        self.max = max
        self.mean = mean
    }
}

private enum HostClock {
    static let nanosecondsPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(info.denom)
    }()

    static func nanoseconds(from start: UInt64, to end: UInt64) -> Double {
        Double(end &- start) * nanosecondsPerTick
    }
}

// MARK: - Benchmark

enum MetalBenchmarkError: Error, CustomStringConvertible {
    case bufferAllocationFailed(Int)
    case textureAllocationFailed
    case commandBufferFailed(String)

    var description: String {
        switch self {
        case .bufferAllocationFailed(let bytes): "MTLBuffer allocation failed (\(bytes) bytes)"
        case .textureAllocationFailed: "offscreen texture allocation failed"
        case .commandBufferFailed(let reason): "command buffer failed: \(reason)"
        }
    }
}

/// Headless M1 prototype benchmark (`Tessera --bench-metal`): renders into an
/// offscreen texture with real command buffers. No window is ever created.
@MainActor
enum MetalBenchmark {
    static let flag = "--bench-metal"
    nonisolated static let frameBudgetMilliseconds = 1000.0 / 120.0

    struct Configuration: Sendable {
        var totalNodes = 2_000_000
        var activeTiers = [50_000, 200_000]
        var canvas = SIMD2<Float>(1280, 720)
        var scale: Float = 2
        var warmupFrames = 3
        var frames = 240
        var gridColumns = 256
        var gridRows = 144
        var hoverQueries = 1_000_000
        var hoverBatch = 64
        var maxZoom: Float = 4

        var pixelWidth: Int { Int(canvas.x * scale) }
        var pixelHeight: Int { Int(canvas.y * scale) }
    }

    struct ScenarioResult: Sendable {
        var name: String
        var instances: Int
        var cpuEncode: Percentiles
        var gpu: Percentiles
        var frame: Percentiles
        var hover: Percentiles
        var hoverHits: Int
        var gridBuildMilliseconds: Double
        var footprintMiB: Double?

        var meetsBudget: Bool { frame.p99 <= MetalBenchmark.frameBudgetMilliseconds }
    }

    struct Report: Sendable {
        var deviceName: String
        var scenarios: [ScenarioResult]
        var bulkHover: Percentiles
        var largeLeafCount: Int
    }

    static func runFromCommandLine() -> Int32 {
        do {
            _ = try run(Configuration())
            return 0
        } catch {
            print("Metal benchmark failed: \(error)")
            return 1
        }
    }

    static func run(_ config: Configuration, log: (String) -> Void = { print($0) }) throws -> Report {
        let baseline = ProcessMemory.physFootprintBytes()
        let renderer = try Renderer()
        let device = renderer.device
        guard let target = renderer.makeRenderTarget(width: config.pixelWidth, height: config.pixelHeight)
        else { throw MetalBenchmarkError.textureAllocationFailed }

        let shape = SyntheticTreemap.Shape(totalNodes: config.totalNodes, canvas: config.canvas)
        log("== 方寸 · Tessera M1 Metal 原型基准（无头离屏，不创建窗口）==")
        log(
            "设备 \(device.name) | 目标 \(config.pixelWidth)×\(config.pixelHeight) bgra8Unorm"
                + "（\(Int(config.canvas.x))×\(Int(config.canvas.y)) pt @\(Int(config.scale))x）"
                + " | 预热 \(config.warmupFrames) 帧 + 计时 \(config.frames) 帧"
                + " | 帧预算 \(format(frameBudgetMilliseconds)) ms")
        log("相机路径：缩放 1×→\(format(Double(config.maxZoom), 1))×→1× + Lissajous 平移；每帧 1 次 HitGrid 悬停查询并写入 hoveredNode")

        // Full 2M buffer, generated in place inside one shared MTLBuffer.
        let (fullBuffer, generateMilliseconds) = try makeSyntheticBuffer(device: device, shape: shape)
        let fullRects = UnsafeBufferPointer(
            start: fullBuffer.contents().bindMemory(to: TsRect.self, capacity: shape.totalNodes),
            count: shape.totalNodes)
        let largeLeaves = fullRects[shape.directoryCount...].reduce(0) { $0 + ($1.w >= 4 && $1.h >= 4 ? 1 : 0) }
        let fourPointCap = Int(config.canvas.x * config.canvas.y / 16)
        log(
            "合成数据：\(grouped(shape.totalNodes)) 节点（1 根 + \(shape.topDirectories) 顶层目录 + "
                + "\(grouped(shape.subdirectoryCount)) 子目录 + \(grouped(shape.leafCount)) 叶子），"
                + "\(format(Double(fullBuffer.length) / 1e6, 1)) MB 连续 MTLBuffer，生成 \(format(generateMilliseconds, 1)) ms")
        log(
            "其中 ≥4×4pt 的叶子 \(grouped(largeLeaves)) 个；\(Int(config.canvas.x))×\(Int(config.canvas.y))pt 画布"
                + "可容纳 4×4pt 块的理论上限 \(grouped(fourPointCap)) 个")

        let (fullGrid, fullGridMilliseconds) = buildGrid(fullRects, config)
        log(
            "HitGrid(2M)：\(config.gridColumns)×\(config.gridRows) 桶，\(grouped(fullGrid.entryCount)) 条索引，"
                + "\(format(Double(fullGrid.memoryBytes) / 1_048_576, 1)) MiB，构建 \(format(fullGridMilliseconds, 1)) ms")

        let bulkHover = measureBulkHover(grid: fullGrid, rects: fullRects, config: config)
        log(
            "悬停查询微基准（2M，\(grouped(config.hoverQueries)) 次随机点 × 随机相机，每 \(config.hoverBatch) 次一批计时）："
                + "均摊 p50 \(format(bulkHover.p50, 1)) ns / p99 \(format(bulkHover.p99, 1)) ns / max \(format(bulkHover.max, 1)) ns")

        var scenarios: [ScenarioResult] = []
        let dataReadyMiB = ProcessMemory.physFootprintBytes().map { Double($0) / 1_048_576 }

        // Scenario B runs first so its footprint is not inflated by the
        // driver's high-water mark from the 2M brute-force draw.
        // Scenario B: 2M stay resident; the GPU draws only the culled/merged
        // layout the core emits for the viewport (§5.4).
        var activeBuffers: [MTLBuffer] = []
        var activeGrids: [HitGrid] = []
        for tier in config.activeTiers {
            var tierShape = shape
            tierShape.totalNodes = tier
            let (buffer, _) = try makeSyntheticBuffer(device: device, shape: tierShape)
            let rects = UnsafeBufferPointer(
                start: buffer.contents().bindMemory(to: TsRect.self, capacity: tier), count: tier)
            let (grid, gridMilliseconds) = buildGrid(rects, config)
            activeBuffers.append(buffer)
            activeGrids.append(grid)
            renderer.setInstances(buffer, count: tier)
            var result = try measure(
                name: "B 驻留2M+活跃\(tier / 1000)k", renderer: renderer, target: target, rects: rects, grid: grid,
                config: config)
            result.gridBuildMilliseconds = gridMilliseconds
            result.footprintMiB = ProcessMemory.physFootprintBytes().map { Double($0) / 1_048_576 }
            scenarios.append(result)
        }

        // Scenario A: brute force, every one of the 2M instances in one draw call.
        renderer.setInstances(fullBuffer, count: shape.totalNodes)
        var resultA = try measure(
            name: "A 全量暴力", renderer: renderer, target: target, rects: fullRects, grid: fullGrid, config: config)
        resultA.gridBuildMilliseconds = fullGridMilliseconds
        resultA.footprintMiB = ProcessMemory.physFootprintBytes().map { Double($0) / 1_048_576 }
        scenarios.insert(resultA, at: 0)

        withExtendedLifetime((fullBuffer, fullGrid, activeBuffers, activeGrids, target)) {
            log("")
            log("| 场景 | 实例数 | CPU 编码 p50/p95/p99 ms | GPU 硬件 p50/p95/p99 ms | 帧总耗时 p50/p95/p99 ms | 悬停查询 p50/p99 µs | HitGrid 构建 ms | phys_footprint MiB | ≤8.33ms |")
            log("|---|---:|---|---|---|---|---:|---:|:---:|")
            for result in scenarios {
                log(
                    "| \(result.name) | \(grouped(result.instances)) | \(triple(result.cpuEncode)) | \(triple(result.gpu)) | "
                        + "\(triple(result.frame)) | \(format(result.hover.p50 / 1000)) / \(format(result.hover.p99 / 1000)) | "
                        + "\(format(result.gridBuildMilliseconds, 1)) | \(result.footprintMiB.map { format($0, 1) } ?? "n/a") | "
                        + "\(result.meetsBudget ? "✅" : "❌") |")
            }
            log("")
            log("说明：帧总耗时 = 悬停查询 + 更新 Uniforms + 编码提交 + waitUntilCompleted（逐帧串行、不流水，偏保守）；")
            log("      GPU 硬件 = MTLCommandBuffer.gpuEndTime − gpuStartTime；单次悬停查询受 mach 时钟 41.7ns 粒度限制，精确均摊见微基准。")
            if let baseline {
                log(
                    "内存：起点 \(format(Double(baseline) / 1_048_576, 1)) MiB → 2M 缓冲区 + HitGrid + 离屏纹理"
                        + "（\(format(Double(config.pixelWidth * config.pixelHeight * 4) / 1_048_576, 1)) MiB）就绪后"
                        + " \(dataReadyMiB.map { format($0, 1) } ?? "n/a") MiB；场景 B 先测，A 最后测"
                        + "（A 列含驱动为 2M 实例分配的顶点/分块缓冲高水位）。")
            }
            let bruteForce = scenarios.first
            let budget = format(frameBudgetMilliseconds)
            log(
                "分析：\(config.pixelWidth)×\(config.pixelHeight) = \(grouped(config.pixelWidth * config.pixelHeight)) 像素的画面里，"
                    + "≥4×4pt 的块理论上限仅 \(grouped(fourPointCap)) 个（本数据 2M 中实测 \(grouped(largeLeaves)) 个），"
                    + "按 §5.4 裁剪合并后活跃实例落在场景 B 档位，200 万节点仍全部驻留。"
                    + (bruteForce?.meetsBudget == true
                        ? "场景 A 全量 2M 实例帧总耗时 p99 \(format(bruteForce?.frame.p99 ?? 0)) ms 也在 \(budget) ms 内，余量有限，正式渲染仍走裁剪合并。"
                        : "场景 A 全量 2M 实例帧总耗时 p99 \(format(bruteForce?.frame.p99 ?? 0)) ms 超出 \(budget) ms，必须走裁剪合并。"))
        }
        return Report(
            deviceName: device.name, scenarios: scenarios, bulkHover: bulkHover, largeLeafCount: largeLeaves)
    }

    // MARK: Steps

    private static func makeSyntheticBuffer(
        device: MTLDevice,
        shape: SyntheticTreemap.Shape
    ) throws -> (MTLBuffer, Double) {
        let length = shape.totalNodes * MemoryLayout<TsRect>.stride
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw MetalBenchmarkError.bufferAllocationFailed(length)
        }
        buffer.label = "Synthetic TsRect ×\(shape.totalNodes)"
        let start = CACurrentMediaTime()
        let rects = UnsafeMutableBufferPointer(
            start: buffer.contents().bindMemory(to: TsRect.self, capacity: shape.totalNodes),
            count: shape.totalNodes)
        SyntheticTreemap.generate(shape, into: rects)
        return (buffer, (CACurrentMediaTime() - start) * 1000)
    }

    private static func buildGrid(_ rects: UnsafeBufferPointer<TsRect>, _ config: Configuration) -> (HitGrid, Double) {
        let start = CACurrentMediaTime()
        let grid = HitGrid(
            rects: rects,
            bounds: CGRect(x: 0, y: 0, width: CGFloat(config.canvas.x), height: CGFloat(config.canvas.y)),
            columns: config.gridColumns,
            rows: config.gridRows)
        return (grid, (CACurrentMediaTime() - start) * 1000)
    }

    /// Zoom 1× → max → 1× around a Lissajous focus point.
    static func camera(frame: Int, of frames: Int, config: Configuration) -> TreemapCamera {
        let t = Float(frame) / Float(max(frames, 1))
        let zoom = 1 + (config.maxZoom - 1) * (0.5 - 0.5 * cos(2 * .pi * t))
        let center = config.canvas * 0.5
        let focus = center + config.canvas * SIMD2(0.25 * sin(4 * .pi * t), 0.25 * sin(6 * .pi * t))
        return TreemapCamera(zoom: zoom, pan: center - focus * zoom)
    }

    /// Pointer sweeping the canvas so the hovered block changes every frame.
    static func pointer(frame: Int, of frames: Int, config: Configuration) -> SIMD2<Float> {
        let t = Float(frame) / Float(max(frames, 1))
        return config.canvas * SIMD2(0.5 + 0.45 * sin(10 * .pi * t), 0.5 + 0.45 * cos(14 * .pi * t))
    }

    private static func measure(
        name: String,
        renderer: Renderer,
        target: MTLTexture,
        rects: UnsafeBufferPointer<TsRect>,
        grid: HitGrid,
        config: Configuration
    ) throws -> ScenarioResult {
        let viewport = CGSize(width: CGFloat(config.canvas.x), height: CGFloat(config.canvas.y))
        let scale = CGFloat(config.scale)
        var cpu: [Double] = []
        var gpu: [Double] = []
        var frame: [Double] = []
        var hover: [Double] = []
        var hits = 0
        cpu.reserveCapacity(config.frames)
        gpu.reserveCapacity(config.frames)
        frame.reserveCapacity(config.frames)
        hover.reserveCapacity(config.frames)

        for index in 0..<(config.warmupFrames + config.frames) {
            let measured = index >= config.warmupFrames
            let step = measured ? index - config.warmupFrames : index
            let camera = camera(frame: step, of: config.frames, config: config)
            let point = pointer(frame: step, of: config.frames, config: config)

            let frameStart = CACurrentMediaTime()
            let queryStart = mach_absolute_time()
            let hit = grid.hitTest(screenPoint: point, camera: camera, in: rects)
            let queryEnd = mach_absolute_time()
            renderer.camera = camera
            renderer.hoveredNode = hit.map { rects[$0].node } ?? Renderer.noHoveredNode

            let encodeStart = CACurrentMediaTime()
            guard let commandBuffer = renderer.commandQueue.makeCommandBuffer() else {
                throw MetalBenchmarkError.commandBufferFailed("makeCommandBuffer returned nil")
            }
            commandBuffer.label = "\(name) frame \(index)"
            guard renderer.encode(into: commandBuffer, target: target, viewport: viewport, scale: scale) else {
                throw MetalBenchmarkError.commandBufferFailed("render encoder unavailable")
            }
            commandBuffer.commit()
            let encodeEnd = CACurrentMediaTime()
            commandBuffer.waitUntilCompleted()
            let frameEnd = CACurrentMediaTime()

            guard commandBuffer.status == .completed else {
                throw MetalBenchmarkError.commandBufferFailed(
                    commandBuffer.error.map { "\($0)" } ?? "status \(commandBuffer.status.rawValue)")
            }
            guard measured else { continue }
            cpu.append((encodeEnd - encodeStart) * 1000)
            gpu.append((commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
            frame.append((frameEnd - frameStart) * 1000)
            hover.append(HostClock.nanoseconds(from: queryStart, to: queryEnd))
            if hit != nil { hits += 1 }
        }
        renderer.camera = .identity
        renderer.hoveredNode = Renderer.noHoveredNode
        return ScenarioResult(
            name: name,
            instances: renderer.instanceCount,
            cpuEncode: Percentiles(cpu),
            gpu: Percentiles(gpu),
            frame: Percentiles(frame),
            hover: Percentiles(hover),
            hoverHits: hits,
            gridBuildMilliseconds: 0,
            footprintMiB: nil)
    }

    /// Per-query nanoseconds, timed in batches to beat the clock granularity.
    private static func measureBulkHover(
        grid: HitGrid,
        rects: UnsafeBufferPointer<TsRect>,
        config: Configuration
    ) -> Percentiles {
        let batch = max(1, config.hoverBatch)
        let batches = max(1, config.hoverQueries / batch)
        var rng = SplitMix64(seed: 0xB0BA_CAFE)
        var points = [SIMD2<Float>](repeating: .zero, count: batch)
        var cameras = [TreemapCamera](repeating: .identity, count: batch)
        var samples: [Double] = []
        samples.reserveCapacity(batches)
        var checksum = 0
        for _ in 0..<batches {
            for slot in 0..<batch {
                points[slot] = config.canvas * SIMD2(Float(rng.nextUnit()), Float(rng.nextUnit()))
                let zoom = 1 + Float(rng.nextUnit()) * (config.maxZoom * 2 - 1)
                let focus = config.canvas * SIMD2(Float(rng.nextUnit()), Float(rng.nextUnit()))
                cameras[slot] = TreemapCamera(zoom: zoom, pan: config.canvas * 0.5 - focus * zoom)
            }
            let start = mach_absolute_time()
            for slot in 0..<batch {
                checksum &+= grid.hitTest(screenPoint: points[slot], camera: cameras[slot], in: rects) ?? -1
            }
            let end = mach_absolute_time()
            samples.append(HostClock.nanoseconds(from: start, to: end) / Double(batch))
        }
        // Keep the queries observable so the optimizer cannot drop them.
        if checksum == Int.min { print(checksum) }
        return Percentiles(samples)
    }

    // MARK: Formatting

    private static func format(_ value: Double, _ digits: Int = 3) -> String {
        String(format: "%.\(digits)f", value)
    }

    private static func triple(_ value: Percentiles) -> String {
        "\(format(value.p50)) / \(format(value.p95)) / \(format(value.p99))"
    }

    private static func grouped(_ value: Int) -> String {
        let digits = String(value)
        var result = ""
        for (offset, character) in digits.enumerated() {
            if offset > 0, (digits.count - offset) % 3 == 0 { result.append(",") }
            result.append(character)
        }
        return result
    }
}
