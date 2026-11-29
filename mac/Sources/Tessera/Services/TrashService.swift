import AppKit
import Foundation

/// Why a path may never be moved to the Trash.
enum TrashRejection: Error, Equatable, Sendable {
    case notAbsolute
    case root
    case home
    case protectedSystemPath(String)
    case protectedFolder(String)
    case runningApplication
    case notFound

    var message: String {
        switch self {
        case .notAbsolute: L10n.string("trash.reject.notAbsolute")
        case .root: L10n.string("trash.reject.root")
        case .home: L10n.string("trash.reject.home")
        case .protectedSystemPath(let base): L10n.format("trash.reject.system", base)
        case .protectedFolder(let path): L10n.format("trash.reject.folder", path)
        case .runningApplication: L10n.string("trash.reject.self")
        case .notFound: L10n.string("trash.reject.notFound")
        }
    }
}

/// One application to move to the Trash.
struct TrashTarget: Sendable, Equatable {
    var url: URL
    var name: String
    var bundleID: String
    var bytes: UInt64

    init(url: URL, name: String, bundleID: String = "", bytes: UInt64 = 0) {
        self.url = url
        self.name = name
        self.bundleID = bundleID
        self.bytes = bytes
    }

    init(_ record: AppRecord) {
        self.init(url: record.url, name: record.name, bundleID: record.bundleID, bytes: record.sizeBytes)
    }
}

/// Outcome of one target.
struct TrashItemResult: Sendable, Equatable, Identifiable {
    var id: String { path }
    var path: String
    var name: String
    var bytes: UInt64
    /// Localized reason; `nil` when the item is now in the Trash.
    var error: String?

    var succeeded: Bool { error == nil }
}

/// Outcome of one batch, shown after the review sheet confirms.
struct TrashBatchReport: Sendable, Equatable {
    var items: [TrashItemResult] = []

    var succeeded: [TrashItemResult] { items.filter(\.succeeded) }
    var failed: [TrashItemResult] { items.filter { !$0.succeeded } }
    var freedBytes: UInt64 { succeeded.reduce(0) { $0 &+ $1.bytes } }
}

/// One JSON Lines record in `operations.jsonl`.
struct OperationLogEntry: Codable, Sendable, Equatable {
    var timestamp: String
    var action: String
    var path: String
    var bytes: UInt64
    /// `success`, `failed` or `rejected`.
    var result: String
    var error: String?
}

/// Appends operation records to `~/Library/Logs/Tessera/operations.jsonl`.
struct OperationLog: Sendable {
    static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Tessera", isDirectory: true)
    }

    static let fileName = "operations.jsonl"

    var directory: URL

    init(directory: URL = OperationLog.defaultDirectory) {
        self.directory = directory
    }

    var fileURL: URL { directory.appendingPathComponent(Self.fileName) }

    func append(_ entry: OperationLogEntry) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var line = try encoder.encode(entry)
        line.append(0x0A)
        if !fm.fileExists(atPath: fileURL.path) {
            try line.write(to: fileURL, options: .atomic)
            return
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: line)
    }

    /// Every record, oldest first (tests and diagnostics).
    func entries() throws -> [OperationLogEntry] {
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        let decoder = JSONDecoder()
        return try text.split(separator: "\n").map { try decoder.decode(OperationLogEntry.self, from: Data($0.utf8)) }
    }
}

/// The only place that deletes anything. Every target is validated against a
/// protected-path list, running copies are asked to quit (for apps), items go
/// to the Trash through `NSWorkspace.recycle` (Finder keeps «Put Back») or are
/// permanently removed only after explicit double confirmation, and each
/// outcome is logged.
@MainActor
struct TrashService {
    typealias Recycler = @MainActor (URL) async throws -> Void
    typealias BatchRecycler = @MainActor ([URL]) async throws -> Void
    typealias Remover = @MainActor (URL) async throws -> Void

    var log: OperationLog
    var home: String
    var selfBundle: URL
    /// How long a running application gets to quit after `terminate()`.
    var quitTimeout: Duration
    var recycle: Recycler
    /// Optional multi-item recycler (defaults to `NSWorkspace.shared.recycle(_:)`
    /// so Finder asks for administrator approval once for an entire batch).
    var recycleBatch: BatchRecycler?
    var removePermanently: Remover

    init(
        log: OperationLog = OperationLog(),
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        selfBundle: URL = Bundle.main.bundleURL,
        quitTimeout: Duration = .seconds(6),
        recycle: Recycler? = nil,
        recycleBatch: BatchRecycler? = nil,
        removePermanently: @escaping Remover = TrashService.removeItemPermanently
    ) {
        self.log = log
        self.home = home
        self.selfBundle = selfBundle
        self.quitTimeout = quitTimeout
        self.recycle = recycle ?? TrashService.recycleWithWorkspace
        self.recycleBatch = recycleBatch ?? (recycle == nil ? TrashService.recycleBatchWithWorkspace : nil)
        self.removePermanently = removePermanently
    }

    static func recycleWithWorkspace(_ url: URL) async throws {
        _ = try await NSWorkspace.shared.recycle([url])
    }

    static func recycleBatchWithWorkspace(_ urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        _ = try await NSWorkspace.shared.recycle(urls)
    }

    static func removeItemPermanently(_ url: URL) async throws {
        try FileManager.default.removeItem(at: url)
    }

    /// True when the parent directory is not writable by the current user, so
    /// Finder may prompt for administrator authentication before recycling.
    nonisolated static func mayRequireElevation(for url: URL) -> Bool {
        let parent = url.deletingLastPathComponent().path
        return !FileManager.default.isWritableFile(atPath: parent)
    }

    nonisolated static func isUserCancelled(_ error: Error) -> Bool {
        let nsError = error as NSError
        return (nsError.domain == NSCocoaErrorDomain && nsError.code == NSUserCancelledError)
            || (nsError.domain == NSOSStatusErrorDomain && nsError.code == -128)
    }

    nonisolated static func describeError(_ error: Error) -> String {
        if isUserCancelled(error) {
            return L10n.string("trash.error.authCancelled")
        }
        return error.localizedDescription
    }

    // MARK: Validation

    /// Trees that are never deleted, nor anything inside them.
    nonisolated static let protectedPrefixes = [
        "/System", "/usr", "/bin", "/sbin", "/Library/Apple", "/dev", "/etc", "/private/etc", "/cores",
    ]

    /// Folders that are never deleted themselves (their contents may be).
    nonisolated static let protectedFolders = [
        "/Applications", "/Library", "/Users", "/Volumes", "/private", "/var", "/private/var", "/tmp",
        "/private/tmp", "/opt",
    ]

    nonisolated static let protectedHomeFolders = [
        "Applications", "Library", "Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music",
    ]

    /// Pure validation; `nil` means the path may be moved to the Trash.
    /// Existence is checked separately when executing. `resolveLinks: false`
    /// keeps it lexical (safe for table rendering: touches no file).
    nonisolated static func rejection(
        for url: URL, home: String, selfBundle: URL, resolveLinks: Bool = true
    ) -> TrashRejection? {
        let raw = url.path
        guard raw.hasPrefix("/") else { return .notAbsolute }
        let path = URL(fileURLWithPath: raw).standardized.path
        let home = URL(fileURLWithPath: home).standardized.path
        if path == "/" || path.isEmpty { return .root }
        if path == home { return .home }
        // Ancestors of the home folder, such as /Users.
        if ProtectedLocations.isSameOrInside(home, path) { return .home }
        if let base = protectedPrefixes.first(where: { ProtectedLocations.isSameOrInside(path, $0) }) {
            return .protectedSystemPath(base)
        }
        if protectedFolders.contains(path) || protectedHomeFolders.contains(where: { home + "/" + $0 == path }) {
            return .protectedFolder(path)
        }
        let selfPaths = Set([
            selfBundle.standardizedFileURL.path,
            resolveLinks ? selfBundle.resolvingSymlinksInPath().standardizedFileURL.path : selfBundle.standardizedFileURL.path,
        ])
        for selfPath in selfPaths
        where ProtectedLocations.isSameOrInside(path, selfPath) || ProtectedLocations.isSameOrInside(selfPath, path) {
            return .runningApplication
        }
        guard resolveLinks else { return nil }
        // A link into a protected tree is fine to recycle (only the link moves),
        // but a target that resolves to Tessera itself is not.
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolved != path, selfPaths.contains(resolved) { return .runningApplication }
        return nil
    }

    func rejection(for url: URL, resolveLinks: Bool = true) -> TrashRejection? {
        Self.rejection(for: url, home: home, selfBundle: selfBundle, resolveLinks: resolveLinks)
    }

    // MARK: Running applications

    /// Running processes launched from `target`. Matches the bundle location;
    /// falls back to the bundle identifier only when a process reports no
    /// bundle URL, so another copy of the same app is never quit.
    static func runningApplications(for target: TrashTarget) -> [NSRunningApplication] {
        let path = target.url.standardizedFileURL.path
        let resolved = target.url.resolvingSymlinksInPath().standardizedFileURL.path
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter { app in
            guard app.processIdentifier != ownPID, !app.isTerminated else { return false }
            if let url = app.bundleURL {
                let candidate = url.standardizedFileURL.path
                return candidate == path || candidate == resolved
                    || url.resolvingSymlinksInPath().standardizedFileURL.path == resolved
            }
            return !target.bundleID.isEmpty && app.bundleIdentifier == target.bundleID
        }
    }

    /// Paths of `targets` that are running right now.
    static func runningPaths(of targets: [TrashTarget]) -> Set<String> {
        Set(targets.filter { !runningApplications(for: $0).isEmpty }.map(\.url.path))
    }

    /// Asks each process to quit, then waits up to `quitTimeout`. Never forces.
    private func quit(_ apps: [NSRunningApplication]) async -> Bool {
        guard !apps.isEmpty else { return true }
        apps.forEach { $0.terminate() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: quitTimeout)
        while clock.now < deadline {
            if apps.allSatisfy(\.isTerminated) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return apps.allSatisfy(\.isTerminated)
    }

    // MARK: Execution

    /// Moves each application to the Trash. Rejected and failed items are logged too.
    func trashApplications(_ targets: [TrashTarget]) async -> TrashBatchReport {
        await execute(targets, action: "trash.application", permanent: false)
    }

    /// Moves arbitrary files or folders (from Space) to the Trash via Finder
    /// (`NSWorkspace.recycle`) so Finder keeps «Put Back» metadata.
    func trashItems(_ targets: [TrashTarget]) async -> TrashBatchReport {
        await execute(targets, action: "trash.item", permanent: false)
    }

    /// Permanently removes items after explicit double confirmation. Runs the
    /// exact same protected-path checks and logs every attempt.
    func permanentlyDeleteItems(_ targets: [TrashTarget]) async -> TrashBatchReport {
        await execute(targets, action: "delete.permanent", permanent: true)
    }

    private func execute(
        _ targets: [TrashTarget], action: String, permanent: Bool
    ) async -> TrashBatchReport {
        struct Pending {
            let index: Int
            let target: TrashTarget
        }

        var outcomes = Array(repeating: (result: TrashItemResult(path: "", name: "", bytes: 0, error: nil), logResult: "success"), count: targets.count)
        var ready: [Pending] = []

        for (index, target) in targets.enumerated() {
            let path = target.url.path
            var result = TrashItemResult(path: path, name: target.name, bytes: target.bytes, error: nil)
            if let rejection = rejection(for: target.url) {
                result.error = rejection.message
                outcomes[index] = (result, "rejected")
            } else if (try? FileManager.default.attributesOfItem(atPath: path)) == nil {
                result.error = TrashRejection.notFound.message
                outcomes[index] = (result, "rejected")
            } else if !(await quit(Self.runningApplications(for: target))) {
                result.error = L10n.string("trash.error.stillRunning")
                outcomes[index] = (result, "failed")
            } else {
                outcomes[index] = (result, "success")
                ready.append(Pending(index: index, target: target))
            }
        }

        if !permanent, let batch = recycleBatch, ready.count > 1 {
            do {
                try await batch(ready.map(\.target.url))
            } catch {
                if Self.isUserCancelled(error) {
                    let message = Self.describeError(error)
                    for item in ready {
                        outcomes[item.index].result.error = message
                        outcomes[item.index].logResult = "failed"
                    }
                } else {
                    // Fall back to one-by-one recycling so each failing item reports its own reason.
                    for item in ready {
                        let path = item.target.url.path
                        if (try? FileManager.default.attributesOfItem(atPath: path)) == nil {
                            continue  // Already moved by Finder before the batch threw.
                        }
                        do {
                            try await recycle(item.target.url)
                        } catch {
                            outcomes[item.index].result.error = Self.describeError(error)
                            outcomes[item.index].logResult = "failed"
                        }
                    }
                }
            }
        } else {
            for item in ready {
                do {
                    if permanent {
                        try await removePermanently(item.target.url)
                    } else {
                        try await recycle(item.target.url)
                    }
                } catch {
                    outcomes[item.index].result.error = Self.describeError(error)
                    outcomes[item.index].logResult = "failed"
                }
            }
        }

        var report = TrashBatchReport()
        for (result, logResult) in outcomes {
            report.items.append(result)
            try? log.append(
                OperationLogEntry(
                    timestamp: Self.timestamp(), action: action, path: result.path, bytes: result.bytes,
                    result: logResult, error: result.error))
        }
        return report
    }

    static func timestamp(_ date: Date = Date()) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }
}
