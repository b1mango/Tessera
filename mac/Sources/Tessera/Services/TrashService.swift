import AppKit
import Darwin
import Foundation

/// Why a path may never be moved to the Trash or permanently deleted.
enum TrashRejection: Error, Equatable, Sendable {
    case notAbsolute
    case root
    case home
    case protectedSystemPath(String)
    case protectedFolder(String)
    case runningApplication
    case notFound
    case identityChanged

    var message: String {
        switch self {
        case .notAbsolute: L10n.string("trash.reject.notAbsolute")
        case .root: L10n.string("trash.reject.root")
        case .home: L10n.string("trash.reject.home")
        case .protectedSystemPath(let base): L10n.format("trash.reject.system", base)
        case .protectedFolder(let path): L10n.format("trash.reject.folder", path)
        case .runningApplication: L10n.string("trash.reject.self")
        case .notFound: L10n.string("trash.reject.notFound")
        case .identityChanged: L10n.string("trash.reject.identityChanged")
        }
    }
}

/// POSIX device + inode identity of an item and its parent directory, captured
/// without following a leaf symlink (`lstat`) so deletion can detect if another
/// process replaced the item after the user marked or reviewed it.
struct FileIdentity: Equatable, Sendable {
    var device: dev_t
    var inode: ino_t
    var isDirectory: Bool
    var parentDevice: dev_t
    var parentInode: ino_t

    static func capture(atPath path: String) -> FileIdentity? {
        let standardized = URL(fileURLWithPath: path).standardized.path
        var st = stat()
        guard lstat(standardized, &st) == 0 else { return nil }
        let parentPath = URL(fileURLWithPath: standardized).deletingLastPathComponent().standardized.path
        var pst = stat()
        guard stat(parentPath, &pst) == 0 else { return nil }
        return FileIdentity(
            device: st.st_dev,
            inode: st.st_ino,
            isDirectory: (st.st_mode & S_IFMT) == S_IFDIR,
            parentDevice: pst.st_dev,
            parentInode: pst.st_ino
        )
    }
}

/// One application, file or folder to move to the Trash or permanently delete.
struct TrashTarget: Sendable, Equatable {
    var url: URL
    var name: String
    var bundleID: String
    var bytes: UInt64
    /// Captured when marked or frozen for review; verified right before deletion.
    var expectedIdentity: FileIdentity?

    init(
        url: URL,
        name: String,
        bundleID: String = "",
        bytes: UInt64 = 0,
        expectedIdentity: FileIdentity? = nil
    ) {
        self.url = url
        self.name = name
        self.bundleID = bundleID
        self.bytes = bytes
        self.expectedIdentity = expectedIdentity
    }

    init(_ record: AppRecord, expectedIdentity: FileIdentity? = nil) {
        self.init(
            url: record.url, name: record.name, bundleID: record.bundleID, bytes: record.sizeBytes,
            expectedIdentity: expectedIdentity)
    }
}

/// Outcome of one target.
struct TrashItemResult: Sendable, Equatable, Identifiable {
    var id: String { path }
    var path: String
    var name: String
    var bytes: UInt64
    /// Localized reason; `nil` when the deletion itself succeeded.
    var error: String?

    var succeeded: Bool { error == nil }
}

/// Outcome of one batch, shown after the review sheet confirms.
struct TrashBatchReport: Sendable, Equatable {
    var items: [TrashItemResult] = []
    /// Non-nil if writing to the audit log failed for any record in this batch.
    /// Kept separate from `items` so deletion outcomes and audit failures are
    /// never conflated.
    var auditLogError: String?

    var succeeded: [TrashItemResult] { items.filter(\.succeeded) }
    var failed: [TrashItemResult] { items.filter { !$0.succeeded } }
    var freedBytes: UInt64 { succeeded.reduce(0) { $0 &+ $1.bytes } }
}

/// One JSON Lines record in `operations.jsonl`.
struct OperationLogEntry: Codable, Sendable, Equatable {
    var timestamp: String
    var operationID: String?
    /// `"intent"` (written before mutation) or `"result"` (written immediately after).
    var phase: String?
    var action: String
    var path: String
    var bytes: UInt64
    /// `"pending"`, `"success"`, `"failed"` or `"rejected"`.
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
        try handle.synchronize()
    }

    /// Every record, oldest first (tests and diagnostics).
    func entries() throws -> [OperationLogEntry] {
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        let decoder = JSONDecoder()
        return try text.split(separator: "\n").map { try decoder.decode(OperationLogEntry.self, from: Data($0.utf8)) }
    }
}

/// The only place that deletes anything. Every target is validated against
/// protected-path rules (lexical case-insensitive, resolved parent symlinks,
/// and POSIX device+inode identity), file identity is verified before mutation,
/// write-ahead intent records are persisted before any deletion, running apps
/// are asked to quit gracefully, and every outcome is logged immediately.
@MainActor
struct TrashService {
    typealias Recycler = @MainActor (URL) async throws -> Void
    typealias BatchRecycler = @MainActor ([URL]) async throws -> Void
    typealias Remover = @MainActor (URL, FileIdentity) async throws -> Void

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
        removePermanently: @escaping Remover = TrashService.removeItemPermanentlyVerified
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

    /// Pinned-directory permanent deletion: opens the parent directory once,
    /// verifies both parent and target `(dev, ino)` without following symlinks,
    /// unlinks files/symlinks via `unlinkat`, and stages directories via
    /// `renameat` inside the pinned parent before recursive `openat`/`unlinkat`.
    static func removeItemPermanentlyVerified(_ url: URL, expected: FileIdentity) async throws {
        let standardized = url.standardized.path
        let parentURL = URL(fileURLWithPath: standardized).deletingLastPathComponent()
        let parentPath = parentURL.standardized.path
        let leafName = URL(fileURLWithPath: standardized).lastPathComponent
        guard !leafName.isEmpty, leafName != ".", leafName != "/" else {
            throw TrashRejection.root
        }

        let parentFD = open(parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(parentFD) }

        var pst = stat()
        guard fstat(parentFD, &pst) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard pst.st_dev == expected.parentDevice && pst.st_ino == expected.parentInode else {
            throw TrashRejection.identityChanged
        }

        var st = stat()
        guard fstatat(parentFD, leafName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            let err = errno
            throw err == ENOENT
                ? TrashRejection.notFound
                : NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        guard st.st_dev == expected.device && st.st_ino == expected.inode && isDir == expected.isDirectory else {
            throw TrashRejection.identityChanged
        }

        if !isDir {
            if unlinkat(parentFD, leafName, 0) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            return
        }

        // Stage the verified directory to a unique sibling name in the pinned parent
        // so concurrent path swaps cannot redirect recursive removal.
        let stagingName = ".tessera-rm-\(UUID().uuidString)"
        guard renameat(parentFD, leafName, parentFD, stagingName) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var stagedStat = stat()
        guard fstatat(parentFD, stagingName, &stagedStat, AT_SYMLINK_NOFOLLOW) == 0,
            stagedStat.st_dev == expected.device,
            stagedStat.st_ino == expected.inode
        else {
            throw TrashRejection.identityChanged
        }

        try removeDirectoryContents(parentFD: parentFD, name: stagingName)
        if unlinkat(parentFD, stagingName, AT_REMOVEDIR) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private static func removeDirectoryContents(parentFD: Int32, name: String) throws {
        let dirFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        // `fdopendir` takes ownership of `dirFD` on success.
        guard let dir = fdopendir(dirFD) else {
            let err = errno
            close(dirFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        defer { closedir(dir) }

        while let entryPtr = readdir(dir) {
            let entryName = withUnsafePointer(to: entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if entryName == "." || entryName == ".." { continue }

            var childStat = stat()
            guard fstatat(dirFD, entryName, &childStat, AT_SYMLINK_NOFOLLOW) == 0 else {
                let err = errno
                if err == ENOENT { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
            }
            if (childStat.st_mode & S_IFMT) == S_IFDIR {
                try removeDirectoryContents(parentFD: dirFD, name: entryName)
                if unlinkat(dirFD, entryName, AT_REMOVEDIR) != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            } else {
                if unlinkat(dirFD, entryName, 0) != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            }
        }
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
        if let rejection = error as? TrashRejection {
            return rejection.message
        }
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

    private struct DevIno: Hashable {
        var dev: dev_t
        var ino: ino_t

        static func statPath(_ path: String) -> DevIno? {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            return DevIno(dev: st.st_dev, ino: st.st_ino)
        }

        static func lstatPath(_ path: String) -> DevIno? {
            var st = stat()
            guard lstat(path, &st) == 0 else { return nil }
            return DevIno(dev: st.st_dev, ino: st.st_ino)
        }
    }

    private nonisolated static func normalizedLower(_ path: String) -> String {
        var s = URL(fileURLWithPath: path).standardized.path
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s.lowercased()
    }

    /// Pure lexical validation (case-insensitive to match APFS defaults).
    private nonisolated static func lexicalRejection(
        forPath path: String, home: String, selfPaths: Set<String>
    ) -> TrashRejection? {
        if path == "/" || path.isEmpty { return .root }
        let lowerPath = normalizedLower(path)
        let lowerHome = normalizedLower(home)
        if lowerPath == lowerHome { return .home }
        // Ancestors of the home folder, such as /Users.
        if ProtectedLocations.isSameOrInside(home, path) { return .home }
        if let base = protectedPrefixes.first(where: { ProtectedLocations.isSameOrInside(path, $0) }) {
            return .protectedSystemPath(base)
        }
        if let folder = protectedFolders.first(where: { normalizedLower($0) == lowerPath }) {
            return .protectedFolder(folder)
        }
        if let rel = protectedHomeFolders.first(where: { normalizedLower(home + "/" + $0) == lowerPath }) {
            return .protectedFolder(home + "/" + rel)
        }
        for selfPath in selfPaths
        where ProtectedLocations.isSameOrInside(path, selfPath) || ProtectedLocations.isSameOrInside(selfPath, path) {
            return .runningApplication
        }
        return nil
    }

    /// Pure validation; `nil` means the path may be moved to the Trash or deleted.
    /// `resolveLinks: false` keeps it strictly lexical (safe for table rendering).
    /// `resolveLinks: true` also resolves intermediate directory symlinks, checks
    /// case-insensitive aliases, and verifies POSIX `(dev, ino)` identity of the
    /// target and its real ancestors against protected roots/trees (distinguishing
    /// a leaf symlink from an intermediate directory symlink).
    nonisolated static func rejection(
        for url: URL, home: String, selfBundle: URL, resolveLinks: Bool = true
    ) -> TrashRejection? {
        let raw = url.path
        guard raw.hasPrefix("/") else { return .notAbsolute }
        let path = URL(fileURLWithPath: raw).standardized.path
        let home = URL(fileURLWithPath: home).standardized.path
        var selfPaths = Set([selfBundle.standardizedFileURL.path])
        if resolveLinks {
            selfPaths.insert(selfBundle.resolvingSymlinksInPath().standardizedFileURL.path)
        }

        if let rejection = lexicalRejection(forPath: path, home: home, selfPaths: selfPaths) {
            return rejection
        }
        guard resolveLinks else { return nil }

        // Resolve ONLY intermediate parent directories first (leaving a leaf symlink intact).
        // If any intermediate component is a symlink into a protected tree (e.g. /tmp/link_to_usr/bin/foo),
        // `effectivePath` lands inside `/usr` and is rejected by the full rule set.
        let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        let leafName = URL(fileURLWithPath: path).lastPathComponent
        let resolvedParent = parentURL.resolvingSymlinksInPath().standardizedFileURL.path
        let effectivePath =
            resolvedParent == "/" ? "/\(leafName)" : "\(resolvedParent)/\(leafName)"
        if effectivePath != path,
            let rejection = lexicalRejection(forPath: effectivePath, home: home, selfPaths: selfPaths)
        {
            return rejection
        }

        // Check if a leaf symlink points directly to Tessera itself (or inside it).
        let resolvedLeaf = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedLeaf != effectivePath {
            for selfPath in selfPaths
            where ProtectedLocations.isSameOrInside(resolvedLeaf, selfPath)
                || ProtectedLocations.isSameOrInside(selfPath, resolvedLeaf)
            {
                return .runningApplication
            }
        }

        // POSIX (dev, ino) verification against protected roots, prefixes, folders and selfBundle.
        // Uses `lstat` on the target (so a leaf symlink in /tmp pointing to /System is still allowed
        // to be unlinked as a link) and `stat` on real ancestors (catching firmlinks, case aliases
        // and symlinked intermediate paths).
        guard let targetID = DevIno.lstatPath(effectivePath) else {
            return nil  // Missing path is handled separately as `.notFound` on execution.
        }

        if let rootID = DevIno.statPath("/"), targetID == rootID { return .root }

        // Check home and every ancestor of home by (dev, ino).
        var homeCursor = home
        while !homeCursor.isEmpty {
            if let id = DevIno.statPath(homeCursor), targetID == id { return .home }
            if homeCursor == "/" { break }
            homeCursor = URL(fileURLWithPath: homeCursor).deletingLastPathComponent().standardized.path
        }

        // Collect (dev, ino) sets for protected prefixes, protected folders, and selfBundle.
        var prefixIDs: [(DevIno, String)] = []
        for prefix in protectedPrefixes {
            if let id = DevIno.statPath(prefix) { prefixIDs.append((id, prefix)) }
        }
        var selfIDs: Set<DevIno> = []
        for selfPath in selfPaths {
            if let id = DevIno.statPath(selfPath) { selfIDs.insert(id) }
        }

        // Direct target match against protected prefixes, protected folders, or selfBundle.
        if let match = prefixIDs.first(where: { $0.0 == targetID }) {
            return .protectedSystemPath(match.1)
        }
        for folder in protectedFolders {
            if let id = DevIno.statPath(folder), targetID == id {
                return .protectedFolder(folder)
            }
        }
        for rel in protectedHomeFolders {
            let full = home + "/" + rel
            if let id = DevIno.statPath(full), targetID == id {
                return .protectedFolder(full)
            }
        }
        if selfIDs.contains(targetID) { return .runningApplication }

        // Walk real ancestors from resolvedParent up to `/` to ensure the target
        // is not inside any protected prefix tree or inside Tessera itself, and
        // is not an ancestor of Tessera itself.
        var ancestor = resolvedParent
        var depth = 0
        while depth < 256 {
            if let ancID = DevIno.statPath(ancestor) {
                if let match = prefixIDs.first(where: { $0.0 == ancID }) {
                    return .protectedSystemPath(match.1)
                }
                if selfIDs.contains(ancID) {
                    return .runningApplication
                }
            }
            if ancestor == "/" || ancestor.isEmpty { break }
            let next = URL(fileURLWithPath: ancestor).deletingLastPathComponent().standardized.path
            if next == ancestor { break }
            ancestor = next
            depth += 1
        }

        // Ensure target is not an ancestor of selfBundle.
        for selfPath in selfPaths {
            var cursor = URL(fileURLWithPath: selfPath).deletingLastPathComponent().standardized.path
            var steps = 0
            while steps < 256 {
                if let id = DevIno.statPath(cursor), id == targetID {
                    return .runningApplication
                }
                if cursor == "/" || cursor.isEmpty { break }
                let next = URL(fileURLWithPath: cursor).deletingLastPathComponent().standardized.path
                if next == cursor { break }
                cursor = next
                steps += 1
            }
        }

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
    /// exact same protected-path & identity checks and write-ahead audit logging.
    func permanentlyDeleteItems(_ targets: [TrashTarget]) async -> TrashBatchReport {
        await execute(targets, action: "delete.permanent", permanent: true)
    }

    private func execute(
        _ targets: [TrashTarget], action: String, permanent: Bool
    ) async -> TrashBatchReport {
        struct Pending {
            let index: Int
            let target: TrashTarget
            let operationID: String
            let verifiedIdentity: FileIdentity
        }

        var report = TrashBatchReport()
        var outcomes: [TrashItemResult] = targets.map {
            TrashItemResult(path: $0.url.path, name: $0.name, bytes: $0.bytes, error: nil)
        }
        var ready: [Pending] = []

        func recordAuditError(_ error: Error) {
            if report.auditLogError == nil {
                report.auditLogError = error.localizedDescription
            }
        }

        func writeLog(
            operationID: String, phase: String, target: TrashTarget, result: String, error: String?
        ) throws {
            try log.append(
                OperationLogEntry(
                    timestamp: Self.timestamp(),
                    operationID: operationID,
                    phase: phase,
                    action: action,
                    path: target.url.path,
                    bytes: target.bytes,
                    result: result,
                    error: error
                ))
        }

        // Phase 1: Validate every target, quit running apps, re-verify protection &
        // file identity immediately after quitting, and persist write-ahead intent.
        for (index, target) in targets.enumerated() {
            let operationID = UUID().uuidString
            let path = target.url.path

            if let rejection = rejection(for: target.url, resolveLinks: true) {
                outcomes[index].error = rejection.message
                do {
                    try writeLog(
                        operationID: operationID, phase: "result", target: target, result: "rejected",
                        error: rejection.message)
                } catch { recordAuditError(error) }
                continue
            }
            guard let initialID = FileIdentity.capture(atPath: path) else {
                let message = TrashRejection.notFound.message
                outcomes[index].error = message
                do {
                    try writeLog(
                        operationID: operationID, phase: "result", target: target, result: "rejected",
                        error: message)
                } catch { recordAuditError(error) }
                continue
            }
            if let expected = target.expectedIdentity, expected != initialID {
                let message = TrashRejection.identityChanged.message
                outcomes[index].error = message
                do {
                    try writeLog(
                        operationID: operationID, phase: "result", target: target, result: "rejected",
                        error: message)
                } catch { recordAuditError(error) }
                continue
            }

            // Ask matching running applications to quit before re-verifying.
            let running = Self.runningApplications(for: target)
            if !running.isEmpty, !(await quit(running)) {
                let message = L10n.string("trash.error.stillRunning")
                outcomes[index].error = message
                do {
                    try writeLog(
                        operationID: operationID, phase: "result", target: target, result: "failed",
                        error: message)
                } catch { recordAuditError(error) }
                continue
            }

            // Re-verify protection and identity after any async wait (e.g. app quit).
            if let rejection = rejection(for: target.url, resolveLinks: true) {
                outcomes[index].error = rejection.message
                do {
                    try writeLog(
                        operationID: operationID, phase: "result", target: target, result: "rejected",
                        error: rejection.message)
                } catch { recordAuditError(error) }
                continue
            }
            guard let verifiedID = FileIdentity.capture(atPath: path) else {
                let message = TrashRejection.notFound.message
                outcomes[index].error = message
                do {
                    try writeLog(
                        operationID: operationID, phase: "result", target: target, result: "rejected",
                        error: message)
                } catch { recordAuditError(error) }
                continue
            }
            if verifiedID != (target.expectedIdentity ?? initialID) {
                let message = TrashRejection.identityChanged.message
                outcomes[index].error = message
                do {
                    try writeLog(
                        operationID: operationID, phase: "result", target: target, result: "rejected",
                        error: message)
                } catch { recordAuditError(error) }
                continue
            }

            // Write-ahead intent: if the audit log cannot be written, fail closed and DO NOT delete.
            do {
                try writeLog(
                    operationID: operationID, phase: "intent", target: target, result: "pending", error: nil)
            } catch {
                recordAuditError(error)
                outcomes[index].error = L10n.format("trash.error.logWriteFailed", error.localizedDescription)
                continue
            }

            ready.append(
                Pending(index: index, target: target, operationID: operationID, verifiedIdentity: verifiedID))
        }

        // Phase 2: Execute verified deletions and immediately persist each result.
        if !permanent, let batch = recycleBatch, ready.count > 1 {
            // Re-check all identities immediately before the batch call.
            var batchReady: [Pending] = []
            for item in ready {
                if let rejection = rejection(for: item.target.url, resolveLinks: true) {
                    outcomes[item.index].error = rejection.message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: rejection.message)
                    } catch { recordAuditError(error) }
                } else if FileIdentity.capture(atPath: item.target.url.path) != item.verifiedIdentity {
                    let message = TrashRejection.identityChanged.message
                    outcomes[item.index].error = message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: message)
                    } catch { recordAuditError(error) }
                } else {
                    batchReady.append(item)
                }
            }

            if !batchReady.isEmpty {
                do {
                    try await batch(batchReady.map(\.target.url))
                    for item in batchReady {
                        do {
                            try writeLog(
                                operationID: item.operationID, phase: "result", target: item.target,
                                result: "success", error: nil)
                        } catch { recordAuditError(error) }
                    }
                } catch {
                    if Self.isUserCancelled(error) {
                        let message = Self.describeError(error)
                        for item in batchReady {
                            outcomes[item.index].error = message
                            do {
                                try writeLog(
                                    operationID: item.operationID, phase: "result", target: item.target,
                                    result: "failed", error: message)
                            } catch { recordAuditError(error) }
                        }
                    } else {
                        for item in batchReady {
                            let path = item.target.url.path
                            let currentID = FileIdentity.capture(atPath: path)
                            if currentID == nil {
                                // Already moved by Finder before the batch threw.
                                do {
                                    try writeLog(
                                        operationID: item.operationID, phase: "result", target: item.target,
                                        result: "success", error: nil)
                                } catch { recordAuditError(error) }
                                continue
                            }
                            if currentID != item.verifiedIdentity {
                                let message = TrashRejection.identityChanged.message
                                outcomes[item.index].error = message
                                do {
                                    try writeLog(
                                        operationID: item.operationID, phase: "result", target: item.target,
                                        result: "rejected", error: message)
                                } catch { recordAuditError(error) }
                                continue
                            }
                            do {
                                try await recycle(item.target.url)
                                do {
                                    try writeLog(
                                        operationID: item.operationID, phase: "result", target: item.target,
                                        result: "success", error: nil)
                                } catch { recordAuditError(error) }
                            } catch {
                                let message = Self.describeError(error)
                                outcomes[item.index].error = message
                                do {
                                    try writeLog(
                                        operationID: item.operationID, phase: "result", target: item.target,
                                        result: "failed", error: message)
                                } catch { recordAuditError(error) }
                            }
                        }
                    }
                }
            }
        } else {
            for item in ready {
                if let rejection = rejection(for: item.target.url, resolveLinks: true) {
                    outcomes[item.index].error = rejection.message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: rejection.message)
                    } catch { recordAuditError(error) }
                    continue
                }
                if FileIdentity.capture(atPath: item.target.url.path) != item.verifiedIdentity {
                    let message = TrashRejection.identityChanged.message
                    outcomes[item.index].error = message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: message)
                    } catch { recordAuditError(error) }
                    continue
                }
                do {
                    if permanent {
                        try await removePermanently(item.target.url, item.verifiedIdentity)
                    } else {
                        try await recycle(item.target.url)
                    }
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "success", error: nil)
                    } catch { recordAuditError(error) }
                } catch {
                    let message = Self.describeError(error)
                    outcomes[item.index].error = message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "failed", error: message)
                    } catch { recordAuditError(error) }
                }
            }
        }

        report.items = outcomes
        return report
    }

    static func timestamp(_ date: Date = Date()) -> String {
        Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(date)
    }
}
