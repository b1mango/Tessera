import CTesseraCore

/// Owns a Rust `TsTree` handle and releases it exactly once.
///
/// Not `Sendable`: the tree must stay on the actor that created it until
/// scanning publishes immutable snapshots (M2).
final class CoreTree {
    private let handle: OpaquePointer

    private init(handle: OpaquePointer) {
        self.handle = handle
    }

    deinit {
        ts_tree_free(handle)
    }

    /// The fixed demo tree used by the M0 placeholder view.
    static func demo() -> CoreTree? {
        guard let handle = ts_tree_demo_create() else { return nil }
        return CoreTree(handle: handle)
    }

    var nodeCount: Int {
        Int(ts_tree_node_count(handle))
    }

    /// Computes a layout that stays valid after this tree is released.
    func computeLayout(root: UInt32 = 0, width: Float, height: Float) -> CoreLayout? {
        CoreLayout(handle: ts_layout_compute(handle, root, width, height))
    }
}
