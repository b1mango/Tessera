import CTesseraCore

/// Owns a Rust `TsLayout` handle. Its rectangle buffer is borrowed in place.
final class CoreLayout {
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
}

extension TsRect {
    static let directoryFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_DIR)
    static let cleanableFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_CLEANABLE)
    static let selectedFlag = UInt8(truncatingIfNeeded: TS_RECT_FLAG_SELECTED)

    var isDirectory: Bool { flags & Self.directoryFlag != 0 }
    var isCleanable: Bool { flags & Self.cleanableFlag != 0 }
}
