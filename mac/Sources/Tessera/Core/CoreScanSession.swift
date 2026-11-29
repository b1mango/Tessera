import CTesseraCore
import Foundation

/// One consistent generation reported by a running scan.
struct CoreScanProgress: Sendable, Equatable {
    enum State: UInt8, Sendable {
        case running = 0, complete, cancelled, failed
    }

    var generation: UInt64
    var files: UInt64
    var dirs: UInt64
    var allocBytes: UInt64
    var state: State

    var isFinished: Bool { state != .running }

    init(_ raw: TsScanProgress) {
        generation = raw.generation
        files = raw.files
        dirs = raw.dirs
        allocBytes = raw.alloc_bytes
        state = State(rawValue: raw.state) ?? .failed
    }
}

/// Owns a Rust `TsScan` background scan.
///
/// The session is internally synchronized: `poll`, `errorMessage` and `cancel`
/// may run from any thread. `deinit` cancels, joins and frees the handle once,
/// after the last Swift reference (and therefore the last reader) is gone.
final class CoreScanSession: @unchecked Sendable {
    private let handle: OpaquePointer
    let path: String
    let usesPrivateSize: Bool

    /// Starts scanning `path`. Zero threads picks the platform default.
    init?(path: String, threads: UInt32 = 0, usePrivateSize: Bool = false) {
        guard let handle = ts_scan_start(path, threads, usePrivateSize) else { return nil }
        self.handle = handle
        self.path = path
        self.usesPrivateSize = usePrivateSize
    }

    deinit {
        ts_scan_free(handle)
    }

    /// Reads progress and, when asked, an owned snapshot of the latest generation.
    func poll(includeSnapshot: Bool = true) -> (progress: CoreScanProgress, tree: CoreTree?)? {
        var raw = TsScanProgress()
        var treeHandle: OpaquePointer?
        let ok = withExtendedLifetime(self) {
            includeSnapshot ? ts_scan_poll(handle, &raw, &treeHandle) : ts_scan_poll(handle, &raw, nil)
        }
        guard ok else {
            if let treeHandle { ts_tree_free(treeHandle) }
            return nil
        }
        return (CoreScanProgress(raw), treeHandle.map(CoreTree.init(adopting:)))
    }

    /// The failure message of a failed scan.
    var errorMessage: String? {
        withExtendedLifetime(self) {
            let length = ts_scan_error_copy(handle, nil, 0)
            guard length > 0 else { return nil }
            var bytes = [UInt8](repeating: 0, count: length)
            let copied = bytes.withUnsafeMutableBufferPointer {
                ts_scan_error_copy(handle, $0.baseAddress, $0.count)
            }
            guard copied == length else { return nil }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Requests cancellation; the scan stops at its next checkpoint.
    func cancel() {
        withExtendedLifetime(self) { ts_scan_cancel(handle) }
    }

    /// Polls until the scan leaves the running state, then returns the final
    /// progress and snapshot. Returns nil on timeout.
    func waitUntilFinished(
        pollInterval: Duration = .milliseconds(20),
        timeout: Duration = .seconds(60)
    ) async -> (progress: CoreScanProgress, tree: CoreTree?)? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if let result = poll(includeSnapshot: false), result.progress.isFinished {
                return poll(includeSnapshot: true)
            }
            try? await Task.sleep(for: pollInterval)
        }
        return nil
    }
}
