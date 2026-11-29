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
/// protected-path list, running copies are asked to quit, items go to the
/// Trash through `NSWorkspace.recycle` (Finder keeps «Put Back»), and each
/// outcome is logged.
@MainActor
struct TrashService {
    typealias Recycler = @MainActor (URL) async throws -> Void

    var log = OperationLog()
    var home = FileManager.default.homeDirectoryForCurrentUser.path
    var selfBundle = Bundle.main.bundleURL
    /// How long a running application gets to quit after `terminate()`.
    var quitTimeout: Duration = .seconds(6)
    var recycle: Recycler = TrashService.recycleWithWorkspace

    static func recycleWithWorkspace(_ url: URL) async throws {
        _ = try await NSWorkspace.shared.recycle([url])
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

    /// Moves each application to the Trash, one at a time, so every failure
    /// carries its own reason. Rejected and failed items are logged too.
    func trashApplications(_ targets: [TrashTarget]) async -> TrashBatchReport {
        var report = TrashBatchReport()
        for target in targets {
            let path = target.url.path
            var result = TrashItemResult(path: path, name: target.name, bytes: target.bytes, error: nil)
            var outcome = "success"
            if let rejection = rejection(for: target.url) {
                result.error = rejection.message
                outcome = "rejected"
            } else if (try? FileManager.default.attributesOfItem(atPath: path)) == nil {
                result.error = TrashRejection.notFound.message
                outcome = "rejected"
            } else if !(await quit(Self.runningApplications(for: target))) {
                result.error = L10n.string("trash.error.stillRunning")
                outcome = "failed"
            } else {
                do {
                    try await recycle(target.url)
                } catch {
                    result.error = error.localizedDescription
                    outcome = "failed"
                }
            }
            report.items.append(result)
            try? log.append(
                OperationLogEntry(
                    timestamp: Self.timestamp(), action: "trash.application", path: path, bytes: target.bytes,
                    result: outcome, error: result.error))
        }
        return report
    }

    static func timestamp(_ date: Date = Date()) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }
}
