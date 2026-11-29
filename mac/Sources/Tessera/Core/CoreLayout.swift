import CTesseraCore

/// Owns a Rust `TsLayout` handle. Its rectangle buffer is borrowed in place.
///
/// A layout is immutable and independent of the tree it came from, so it is
/// safe to read from any thread.
final class CoreLayout: @unchecked Sendable {
    private let handle: OpaquePointer

    init?(handle: OpaquePointer?) {
        guard let handle else { return nil }
        self.handle = handle
    }

    deinit {
        ts_layout_free(handle)
    }

    var count: Int {
        var length = 0
        _ = ts_layout_rects(handle, &length)
        return length
    }

    /// Lends the Rust-owned rectangles without copying them.
    ///
    /// The buffer is valid only inside `body`; do not let it escape.
    func withRectsBuffer<R>(_ body: (UnsafeBufferPointer<TsRect>) throws -> R) rethrows -> R {
        try withExtendedLifetime(self) {
            var length = 0
            let start = ts_layout_rects(handle, &length)
            return try body(UnsafeBufferPointer(start: start, count: start == nil ? 0 : length))
        }
    }

    /// Metadata of an «N more items» block, or nil when the rectangle is a node.
    func aggregate(at rectIndex: Int) -> CoreAggregate? {
        guard rectIndex >= 0 else { return nil }
        var raw = TsAggregate()
        guard ts_layout_aggregate(handle, rectIndex, &raw) else { return nil }
        return CoreAggregate(
            count: raw.count,
            parent: raw.parent,
            allocSize: raw.alloc_size
        )
    }
}

/// Children merged into one block because each was below the size threshold.
struct CoreAggregate: Sendable, Equatable {
    var count: UInt32
    var parent: UInt32
    var allocSize: UInt64
}

extension TsRect {
    static let directoryFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_DIR)
    static let cleanableFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_CLEANABLE)
    static let selectedFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_SELECTED)
    static let aggregateFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_AGGREGATE)
    static let noPermissionFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_NO_PERMISSION)
    static let datalessFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_DATALESS)
    /// Swift-only flag (bit 6, unused by the core): matches the search.
    static let matchFlag: UInt8 = 1 << 6
    /// Swift-only flag (bit 7, unused by the core): dimmed by an active search.
    static let dimmedFlag: UInt8 = 1 << 7

    var isDirectory: Bool { flags & Self.directoryFlag != 0 }
    var isCleanable: Bool { flags & Self.cleanableFlag != 0 }
    var isAggregate: Bool { flags & Self.aggregateFlag != 0 }
    var isNoPermission: Bool { flags & Self.noPermissionFlag != 0 }

    func contains(_ point: SIMD2<Float>) -> Bool {
        point.x >= x && point.x < x + w && point.y >= y && point.y < y + h
    }
}
