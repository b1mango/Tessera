import CTesseraCore
import CoreGraphics

/// Uniform-grid spatial index over a layout's rectangle buffer (§5.4).
///
/// Each cell lists, in draw order, the rectangles overlapping it. A hover
/// query maps the pointer through the inverse camera transform, picks one
/// cell, and scans that cell backwards, so the first containing rectangle is
/// the one drawn last, i.e. the deepest visible block.
///
/// The grid stores indices only; callers pass the same rectangle buffer the
/// grid was built from (a Rust-owned layout, an `MTLBuffer`, or an array).
struct HitGrid: Sendable {
    let columns: Int
    let rows: Int
    /// Layout-space area covered by the grid, in points.
    let bounds: CGRect
    let rectCount: Int

    private let origin: SIMD2<Float>
    private let cellsPerPoint: SIMD2<Float>
    /// CSR offsets: cell `i` owns `entries[cellStart[i] ..< cellStart[i + 1]]`.
    private let cellStart: [UInt32]
    private let entries: [UInt32]

    /// Total indexed (rectangle, cell) pairs.
    var entryCount: Int { entries.count }

    /// Bytes owned by the index, excluding the rectangle buffer itself.
    var memoryBytes: Int { (cellStart.count + entries.count) * MemoryLayout<UInt32>.stride }

    /// - Parameter bounds: Layout area to index; defaults to the union of all rectangles.
    init(
        rects: UnsafeBufferPointer<TsRect>,
        bounds: CGRect? = nil,
        columns: Int = 256,
        rows: Int = 144
    ) {
        precondition(columns > 0 && rows > 0, "HitGrid needs at least one cell")
        precondition(rects.count < Int(UInt32.max), "HitGrid indexes rectangles with UInt32")
        let area = bounds ?? Self.union(of: rects)
        self.columns = columns
        self.rows = rows
        self.bounds = area
        self.rectCount = rects.count

        let origin = SIMD2(Float(area.minX), Float(area.minY))
        let width = max(Float(area.width), .leastNormalMagnitude)
        let height = max(Float(area.height), .leastNormalMagnitude)
        let cellsPerPoint = SIMD2(Float(columns) / width, Float(rows) / height)
        self.origin = origin
        self.cellsPerPoint = cellsPerPoint

        let cellCount = columns * rows
        // Pass 1: count overlaps per cell (shifted by one for the prefix sum).
        var cellStart = [UInt32](repeating: 0, count: cellCount + 1)
        cellStart.withUnsafeMutableBufferPointer { counts in
            for rect in rects {
                guard let range = Self.cellRange(rect, origin, cellsPerPoint, columns, rows) else {
                    continue
                }
                for row in range.rows {
                    let rowBase = row * columns + 1
                    for column in range.columns {
                        counts[rowBase + column] &+= 1
                    }
                }
            }
            for index in 0..<cellCount {
                counts[index + 1] &+= counts[index]
            }
        }

        // Pass 2: fill indices in draw order.
        let total = Int(cellStart[cellCount])
        var cursor = Array(cellStart[0..<cellCount])
        let entries = [UInt32](unsafeUninitializedCapacity: total) { storage, initialized in
            cursor.withUnsafeMutableBufferPointer { cursor in
                for (index, rect) in rects.enumerated() {
                    guard let range = Self.cellRange(rect, origin, cellsPerPoint, columns, rows) else {
                        continue
                    }
                    for row in range.rows {
                        let rowBase = row * columns
                        for column in range.columns {
                            let slot = Int(cursor[rowBase + column])
                            storage.initializeElement(at: slot, to: UInt32(truncatingIfNeeded: index))
                            cursor[rowBase + column] = UInt32(truncatingIfNeeded: slot + 1)
                        }
                    }
                }
            }
            initialized = total
        }
        self.cellStart = cellStart
        self.entries = entries
    }

    init(rects: [TsRect], bounds: CGRect? = nil, columns: Int = 256, rows: Int = 144) {
        self = rects.withUnsafeBufferPointer {
            HitGrid(rects: $0, bounds: bounds, columns: columns, rows: rows)
        }
    }

    /// Index of the topmost rectangle under a canvas point, or nil.
    ///
    /// - Parameter screenPoint: Canvas point in points, top-left origin.
    func hitTest(
        screenPoint: SIMD2<Float>,
        camera: TreemapCamera,
        in rects: UnsafeBufferPointer<TsRect>
    ) -> Int? {
        hitTest(layoutPoint: camera.toLayout(screenPoint), in: rects)
    }

    /// Index of the topmost rectangle containing a layout-space point, or nil.
    func hitTest(layoutPoint point: SIMD2<Float>, in rects: UnsafeBufferPointer<TsRect>) -> Int? {
        let local = (point - origin) * cellsPerPoint
        // NaN fails every comparison and falls through to nil.
        guard local.x >= 0, local.y >= 0, local.x < Float(columns), local.y < Float(rows) else {
            return nil
        }
        let cell = Int(local.y) * columns + Int(local.x)
        return cellStart.withUnsafeBufferPointer { starts in
            entries.withUnsafeBufferPointer { entries in
                let lower = Int(starts[cell])
                var cursor = Int(starts[cell + 1])
                while cursor > lower {
                    cursor -= 1
                    let index = Int(entries[cursor])
                    guard index < rects.count else { continue }
                    let rect = rects[index]
                    if point.x >= rect.x, point.x < rect.x + rect.w,
                        point.y >= rect.y, point.y < rect.y + rect.h
                    {
                        return index
                    }
                }
                return nil
            }
        }
    }

    func hitTest(screenPoint: SIMD2<Float>, camera: TreemapCamera, in rects: [TsRect]) -> Int? {
        rects.withUnsafeBufferPointer { hitTest(screenPoint: screenPoint, camera: camera, in: $0) }
    }

    /// The topmost rectangle under a canvas point, or nil.
    func hitRect(screenPoint: SIMD2<Float>, camera: TreemapCamera, in rects: [TsRect]) -> TsRect? {
        hitTest(screenPoint: screenPoint, camera: camera, in: rects).map { rects[$0] }
    }

    // MARK: - Helpers

    private static func union(of rects: UnsafeBufferPointer<TsRect>) -> CGRect {
        var minimum = SIMD2<Float>(repeating: .infinity)
        var maximum = SIMD2<Float>(repeating: -.infinity)
        for rect in rects where rect.w > 0 && rect.h > 0 {
            minimum = pointwiseMin(minimum, SIMD2(rect.x, rect.y))
            maximum = pointwiseMax(maximum, SIMD2(rect.x + rect.w, rect.y + rect.h))
        }
        guard minimum.x.isFinite, maximum.x.isFinite, minimum.y.isFinite, maximum.y.isFinite else {
            return .zero
        }
        return CGRect(
            x: CGFloat(minimum.x),
            y: CGFloat(minimum.y),
            width: CGFloat(maximum.x - minimum.x),
            height: CGFloat(maximum.y - minimum.y)
        )
    }

    private static func cellRange(
        _ rect: TsRect,
        _ origin: SIMD2<Float>,
        _ cellsPerPoint: SIMD2<Float>,
        _ columns: Int,
        _ rows: Int
    ) -> (columns: ClosedRange<Int>, rows: ClosedRange<Int>)? {
        guard rect.w > 0, rect.h > 0 else { return nil }
        let low = (SIMD2(rect.x, rect.y) - origin) * cellsPerPoint
        let high = (SIMD2(rect.x + rect.w, rect.y + rect.h) - origin) * cellsPerPoint
        guard low.x.isFinite, low.y.isFinite, high.x.isFinite, high.y.isFinite,
            high.x > 0, high.y > 0, low.x < Float(columns), low.y < Float(rows)
        else { return nil }
        // Clamp in floating point first so huge coordinates cannot trap in Int().
        let column0 = Int(max(low.x, 0).rounded(.down))
        let row0 = Int(max(low.y, 0).rounded(.down))
        let column1 = Int(min(high.x, Float(columns - 1)).rounded(.down))
        let row1 = Int(min(high.y, Float(rows - 1)).rounded(.down))
        guard column0 <= column1, row0 <= row1 else { return nil }
        return (column0...column1, row0...row1)
    }
}
