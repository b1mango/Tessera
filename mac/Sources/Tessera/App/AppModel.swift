import CTesseraCore
import CoreGraphics
import Observation

/// The single source of interface state.
@MainActor
@Observable
final class AppModel {
    let abiVersion: UInt32
    let nodeCount: Int
    let deviceName: String?
    private(set) var rectCount = 0

    @ObservationIgnored let renderer: Renderer?
    @ObservationIgnored private let tree: CoreTree?

    init() {
        let tree = CoreTree.demo()
        let renderer = try? Renderer()
        self.tree = tree
        self.renderer = renderer
        self.abiVersion = ts_abi_version()
        self.nodeCount = tree?.nodeCount ?? 0
        self.deviceName = renderer?.device.name
    }

    var isCoreReady: Bool { tree != nil }

    /// Recomputes the Rust layout for a canvas size in points.
    func computeLayout(size: CGSize) -> CoreLayout? {
        guard let tree, size.width > 0, size.height > 0 else { return nil }
        let layout = tree.computeLayout(width: Float(size.width), height: Float(size.height))
        let count = layout?.count ?? 0
        if count != rectCount {
            rectCount = count
        }
        return layout
    }
}
