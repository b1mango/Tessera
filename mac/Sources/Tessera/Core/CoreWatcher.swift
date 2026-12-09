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

    fileprivate let handle: OpaquePointer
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
        var initialTree: CoreTree?  // consumed once on the owning thread
        var activeHandle: OpaquePointer?  // guarded by condition, cleared before owner frees it
        var cancelled = false  // guarded by `condition`
        var paused = false  // guarded by `condition`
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
        interval: TimeInterval = 6.0,
        onUpdate: @escaping @Sendable (CoreWatcher.RefreshResult, _ explicit: Bool) -> Void
    ) {
        let signal = StopSignal()
        signal.initialTree = tree
        self.signal = signal
        let thread = Thread {
            // The watcher keeps its own newest snapshot after each update.
            let watcher = signal.initialTree.flatMap { CoreWatcher(tree: $0, usePrivateSize: usePrivateSize) }
            signal.initialTree = nil
            guard let watcher else {
                onUpdate(.error, false)
                return
            }
            signal.condition.lock()
            signal.activeHandle = watcher.handle
            signal.condition.unlock()
            while true {
                signal.condition.lock()
                var deadline = Date(timeIntervalSinceNow: interval)
                while !signal.cancelled && !signal.flushNow {
                    if signal.paused {
                        signal.condition.wait()
                        deadline = Date(timeIntervalSinceNow: interval)
                    } else if !signal.condition.wait(until: deadline) && !signal.paused {
                        break
                    }
                }
                let stop = signal.cancelled
                let flush = signal.flushNow
                signal.flushNow = false
                signal.condition.unlock()
                if stop { break }
                let result = watcher.refresh(flush: flush)
                if case .updated = result { onUpdate(result, flush) }
                else if flush { onUpdate(result, true) }
            }
            // Freed here, on the owning thread.
            signal.condition.lock()
            signal.activeHandle = nil
            signal.condition.unlock()
            withExtendedLifetime(watcher) {}
        }
        thread.name = "com.b1mango.tessera.watch"
        thread.qualityOfService = .utility
        self.thread = thread
    }

    func start() {
        thread.start()
    }

    func setPaused(_ paused: Bool) {
        signal.condition.lock()
        defer { signal.condition.unlock() }
        guard signal.paused != paused else { return }
        signal.paused = paused
        signal.condition.signal()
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
        if let handle = signal.activeHandle { ts_watch_cancel(handle) }
        signal.condition.signal()
        signal.condition.unlock()
    }

    deinit {
        cancel()
    }
}
