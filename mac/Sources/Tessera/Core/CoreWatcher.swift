import CTesseraCore
import Darwin
import Foundation

/// Owns a Rust `TsWatch` FSEvents replay.
///
/// The header requires `ts_watch_start`, `ts_watch_refresh` and
/// `ts_watch_free` on one thread, so the wrapper records its creating thread
/// and is deliberately not `Sendable`. `CoreWatchThread` gives it a dedicated
/// thread; tests may drive it synchronously from one test function.
final class CoreWatcher {
    enum RefreshResult {
        case idle
        case updated(CoreTree)
        case error
    }

    private let handle: OpaquePointer
    private let owner: pthread_t

    /// Starts replay from a complete tree. Match the original scan's
    /// private-size policy.
    init?(tree: CoreTree, usePrivateSize: Bool = false) {
        guard let handle = tree.withHandle({ ts_watch_start($0, usePrivateSize) }) else { return nil }
        self.handle = handle
        self.owner = pthread_self()
    }

    deinit {
        assert(pthread_equal(owner, pthread_self()) != 0, "CoreWatcher must be freed on its owning thread")
        ts_watch_free(handle)
    }

    /// Polls pending FSEvents and rescans changed directories synchronously.
    /// `flush` drains the stream first so recent changes are included.
    func refresh(flush: Bool = false) -> RefreshResult {
        precondition(pthread_equal(owner, pthread_self()) != 0, "CoreWatcher used off its owning thread")
        var out: OpaquePointer?
        let status = ts_watch_refresh(handle, flush, &out)
        switch status {
        case Int32(TS_WATCH_UPDATED):
            guard let out else { return .idle }
            return .updated(CoreTree(adopting: out))
        case Int32(TS_WATCH_IDLE):
            return .idle
        default:
            return .error
        }
    }
}

/// Runs a `CoreWatcher` on a dedicated thread and reports refreshed snapshots.
///
/// Start, every refresh and the final free all happen on that one thread.
final class CoreWatchThread: @unchecked Sendable {
    /// Cancellation and wake flag shared with the thread (not with `self`, so
    /// dropping the last reference to the wrapper still stops the loop).
    private final class StopSignal: @unchecked Sendable {
        let condition = NSCondition()
        var cancelled = false  // guarded by `condition`
        var flushNow = false  // guarded by `condition`
    }

    private let signal: StopSignal
    private let thread: Thread

    /// - Parameters:
    ///   - interval: Seconds between refreshes.
    ///   - onUpdate: Called on the watcher thread with each refreshed tree.
    init(
        tree: CoreTree,
        usePrivateSize: Bool = false,
        interval: TimeInterval = 1.5,
        onUpdate: @escaping @Sendable (CoreTree) -> Void
    ) {
        let signal = StopSignal()
        self.signal = signal
        let thread = Thread {
            // The watcher keeps its own newest snapshot after each update.
            guard let watcher = CoreWatcher(tree: tree, usePrivateSize: usePrivateSize) else { return }
            while true {
                signal.condition.lock()
                if !signal.cancelled && !signal.flushNow {
                    _ = signal.condition.wait(until: Date(timeIntervalSinceNow: interval))
                }
                let stop = signal.cancelled
                let flush = signal.flushNow
                signal.flushNow = false
                signal.condition.unlock()
                if stop { break }
                if case .updated(let next) = watcher.refresh(flush: flush) {
                    onUpdate(next)
                }
            }
            // Freed here, on the owning thread.
            withExtendedLifetime(watcher) {}
        }
        thread.name = "com.b1mango.tessera.watch"
        thread.qualityOfService = .utility
        self.thread = thread
    }

    func start() {
        thread.start()
    }

    /// Wakes the watcher immediately and flushes pending FSEvents (e.g. after a deletion).
    func triggerRefresh() {
        signal.condition.lock()
        signal.flushNow = true
        signal.condition.signal()
        signal.condition.unlock()
    }

    /// Stops the loop; the watcher is freed on its own thread.
    func cancel() {
        signal.condition.lock()
        signal.cancelled = true
        signal.condition.signal()
        signal.condition.unlock()
    }

    deinit {
        cancel()
    }
}
