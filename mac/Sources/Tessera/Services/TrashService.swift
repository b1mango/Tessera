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
    case protectedAuditLog
    case runningApplication
    case notFound
    case identityChanged
    case unverifiedIdentity
    case crossesMountPoint
    case reviewRejected(String)
    case stagingCleanupFailed(String, String)

    var message: String {
        switch self {
        case .notAbsolute: L10n.string("trash.reject.notAbsolute")
        case .root: L10n.string("trash.reject.root")
        case .home: L10n.string("trash.reject.home")
        case .protectedSystemPath(let base): L10n.format("trash.reject.system", base)
        case .protectedFolder(let path): L10n.format("trash.reject.folder", path)
        case .protectedAuditLog: L10n.string("trash.reject.auditLog")
        case .runningApplication: L10n.string("trash.reject.self")
        case .notFound: L10n.string("trash.reject.notFound")
        case .identityChanged: L10n.string("trash.reject.identityChanged")
        case .unverifiedIdentity: L10n.string("trash.reject.unverifiedIdentity")
        case .crossesMountPoint: L10n.string("trash.reject.crossesMountPoint")
        case .reviewRejected(let message): message
        case .stagingCleanupFailed(let stagedPath, let detail):
            L10n.format("trash.error.stagingIncomplete", stagedPath, detail)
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
    var isSymlink: Bool = false
    var parentDevice: dev_t
    var parentInode: ino_t

    enum Presence: Equatable, Sendable {
        case present(FileIdentity)
        case absent
        case inaccessible(Int32)
    }

    static func probe(atPath path: String) -> Presence {
        let standardized = LibraryScanPaths.standardized(path)
        var st = stat()
        if lstat(standardized, &st) != 0 {
            let err = errno
            return (err == ENOENT || err == ENOTDIR) ? .absent : .inaccessible(err)
        }
        return probe(standardized: standardized, metadata: st)
    }

    fileprivate static func probe(standardized: String, metadata st: stat) -> Presence {
        let parentPath = (standardized as NSString).deletingLastPathComponent
        var pst = stat()
        if stat(parentPath.isEmpty ? "/" : parentPath, &pst) != 0 {
            let err = errno
            return (err == ENOENT || err == ENOTDIR) ? .absent : .inaccessible(err)
        }
        let kind = st.st_mode & S_IFMT
        return .present(
            FileIdentity(
                device: st.st_dev,
                inode: st.st_ino,
                isDirectory: kind == S_IFDIR,
                isSymlink: kind == S_IFLNK,
                parentDevice: pst.st_dev,
                parentInode: pst.st_ino
            )
        )
    }

    static func capture(atPath path: String) -> FileIdentity? {
        if case .present(let id) = probe(atPath: path) { return id }
        return nil
    }
}

/// Frozen regular-file size and nanosecond mtime used to detect in-place content
/// rewrites even when POSIX `(dev, ino)` remains unchanged.
struct FileContentVersion: Equatable, Sendable {
    var logicalSize: UInt64
    var mtimeSeconds: Int64
    var mtimeNanoseconds: UInt32
}

/// One application, file or folder to move to the Trash or permanently delete.
struct TrashTarget: Sendable, Equatable {
    var url: URL
    var name: String
    var bundleID: String
    var bytes: UInt64
    /// Captured when marked or frozen for review; verified right before deletion.
    var expectedIdentity: FileIdentity?
    /// Optional content version verified right before deletion (and after atomic
    /// staging during permanent deletion, rolling back on mismatch).
    var expectedVersion: FileContentVersion?

    init(
        url: URL,
        name: String,
        bundleID: String = "",
        bytes: UInt64 = 0,
        expectedIdentity: FileIdentity? = nil,
        expectedVersion: FileContentVersion? = nil
    ) {
        self.url = url
        self.name = name
        self.bundleID = bundleID
        self.bytes = bytes
        self.expectedIdentity = expectedIdentity
        self.expectedVersion = expectedVersion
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
        try appendBatch([entry])
    }

    /// Atomically appends multiple operation log records with a single `open`/`write`/`fsync`,
    /// preserving write-ahead durability while avoiding O(N) SSD cache flushes on large batches.
    func appendBatch(_ entries: [OperationLogEntry]) throws {
        guard !entries.isEmpty else { return }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var payload = Data()
        payload.reserveCapacity(entries.count * 220)
        for entry in entries {
            payload.append(try encoder.encode(entry))
            payload.append(0x0A)
        }

        // Open with O_CREAT | O_APPEND so both initial creation and subsequent
        // appends go through the same fsync'd durability path before deletion.
        let fd = open(fileURL.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        defer { close(fd) }

        try payload.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < rawBuffer.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuffer.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                written += n
            }
        }
        if fsync(fd) != 0 {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    /// Every record, oldest first (tests and diagnostics).
    func entries() throws -> [OperationLogEntry] {
        let text = try String(contentsOf: fileURL, encoding: .utf8)
        let decoder = JSONDecoder()
        return try text.split(separator: "\n").map { try decoder.decode(OperationLogEntry.self, from: Data($0.utf8)) }
    }
}

/// Live progress snapshot emitted during Trash / permanent deletion batches.
struct TrashProgress: Equatable, Sendable {
    let completed: Int
    let total: Int
    let freedBytes: UInt64
    let currentName: String
}

/// The only place that deletes anything. Every target is validated against
/// protected-path rules (lexical case-insensitive, resolved parent symlinks,
/// and POSIX device+inode identity), file identity is verified before mutation,
/// write-ahead intent records are persisted before any deletion, running apps
/// are asked to quit gracefully, and every outcome is logged immediately.
@MainActor
struct TrashService {
    enum PreExecutePhase { case intentPreflight, beforeExecute }
    typealias PreExecuteCheck = @MainActor (TrashTarget, PreExecutePhase) async -> String?
    typealias PostStageCheck = @Sendable (TrashTarget, URL) -> String?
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
    /// for standard user-writable items).
    var recycleBatch: BatchRecycler?
    /// Elevated recycler used when `NSWorkspace.recycle` fails with a permission
    /// error (e.g. `root:wheel` App Store / `.pkg` apps in `/Applications`).
    /// Defaults to Finder AppleScript `delete`, which prompts Touch ID / admin
    /// password once for the batch and preserves Finder «Put Back» metadata.
    var recycleElevated: BatchRecycler?
    var removePermanently: Remover
    private var usesDefaultPermanentRemover: Bool

    init(
        log: OperationLog = OperationLog(),
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        selfBundle: URL = Bundle.main.bundleURL,
        quitTimeout: Duration = .seconds(6),
        recycle: Recycler? = nil,
        recycleBatch: BatchRecycler? = nil,
        recycleElevated: BatchRecycler? = nil,
        removePermanently: Remover? = nil
    ) {
        self.log = log
        self.home = home
        self.selfBundle = selfBundle
        self.quitTimeout = quitTimeout
        self.recycle = recycle ?? TrashService.recycleWithWorkspace
        self.recycleBatch = recycleBatch ?? (recycle == nil ? TrashService.recycleBatchWithWorkspace : nil)
        self.recycleElevated =
            recycleElevated ?? (recycle == nil && recycleBatch == nil ? TrashService.recycleWithFinder : nil)
        self.usesDefaultPermanentRemover = (removePermanently == nil)
        self.removePermanently = removePermanently ?? TrashService.removeItemPermanentlyVerified
    }

    static func recycleWithWorkspace(_ url: URL) async throws {
        _ = try await NSWorkspace.shared.recycle([url])
    }

    static func recycleBatchWithWorkspace(_ urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        _ = try await NSWorkspace.shared.recycle(urls)
    }

    /// Moves permission-protected items (e.g. `root:wheel` apps in `/Applications`)
    /// to the Trash via Finder so macOS shows its native Touch ID / administrator
    /// prompt once for the batch and keeps Finder «Put Back» metadata intact.
    /// Paths are passed strictly via `argv` (never interpolated into AppleScript).
    static func recycleWithFinder(_ urls: [URL]) async throws {
        guard !urls.isEmpty else { return }
        let paths = urls.map(\.path)
        try await Task.detached(priority: .userInitiated) {
            let script = """
                on run argv
                    set itemsToTrash to {}
                    repeat with p in argv
                        set end of itemsToTrash to (POSIX file (contents of p) as alias)
                    end repeat
                    tell application "Finder"
                        delete itemsToTrash
                    end tell
                end run
                """
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script, "--"] + paths
            let errPipe = Pipe()
            process.standardOutput = FileHandle.nullDevice
            process.standardError = errPipe
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                if errText.contains("(-128)") || errText.localizedCaseInsensitiveContains("user canceled") {
                    throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
                }
                if errText.contains("(-1743)") {
                    throw NSError(
                        domain: "com.b1mango.tessera.trash", code: -1743,
                        userInfo: [NSLocalizedDescriptionKey: L10n.string("trash.error.finderAutomationDenied")])
                }
                throw NSError(
                    domain: "com.b1mango.tessera.trash", code: Int(process.terminationStatus),
                    userInfo: [
                        NSLocalizedDescriptionKey: errText.isEmpty
                            ? L10n.string("trash.error.finderFailed") : errText
                    ])
            }
        }.value
    }

    /// Pinned-directory permanent deletion:
    /// 1. Opens the parent directory once and verifies its `(dev, ino)`.
    /// 2. Verifies target `(dev, ino)` with `fstatat(..., AT_SYMLINK_NOFOLLOW)`.
    /// 3. Atomically stages BOTH files and directories to a unique hidden name
    ///    inside the pinned parent via `renameatx_np(..., RENAME_EXCL)` and
    ///    re-verifies the staged object's `(dev, ino)` (on the opened directory
    ///    FD for directories). Any mismatch triggers an atomic rollback before
    ///    a single byte is unlinked.
    /// 4. For directories, runs a read-only mountpoint preflight walk across the
    ///    staged tree BEFORE unlinking anything; if any subdirectory crosses a
    ///    filesystem boundary (`st_dev != expected.device`), atomically restores
    ///    the staged directory to its original name and rejects the deletion.
    /// 5. Performs recursive `openat(O_NOFOLLOW)` + `fstat` device-check +
    ///    `unlinkat` deletion using the already-verified directory FD.
    static func removeItemPermanentlyVerified(_ url: URL, expected: FileIdentity) async throws {
        try await removeItemPermanentlyVerified(url, expected: expected, expectedVersion: nil)
    }

    static func removeItemPermanentlyVerified(
        _ url: URL,
        expected: FileIdentity,
        expectedVersion: FileContentVersion?,
        postStageVerify: (@Sendable (URL) -> String?)? = nil
    ) async throws {
        try await Task.detached(priority: .userInitiated) {
            try removePinnedItem(url, expected: expected, expectedVersion: expectedVersion, postStageVerify: postStageVerify)
        }.value
    }

    private nonisolated static func removePinnedItem(
        _ url: URL, expected: FileIdentity, expectedVersion: FileContentVersion?,
        postStageVerify: (@Sendable (URL) -> String?)?
    ) throws {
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

        // Stage into a unique unguessable sibling name inside the pinned parent.
        let stagingName = ".tessera-rm-\(UUID().uuidString)"
        let stagedFullPath = parentPath == "/" ? "/\(stagingName)" : "\(parentPath)/\(stagingName)"
        guard renameatx_np(parentFD, leafName, parentFD, stagingName, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        /// Attempts atomic rollback back to `leafName`. If the original name was
        /// already reclaimed or rollback fails, surfaces the exact `stagedFullPath`
        /// so neither user nor audit log loses track of the staged item.
        func rollbackOrReport(_ cause: Error) -> Error {
            if renameatx_np(parentFD, stagingName, parentFD, leafName, UInt32(RENAME_EXCL)) == 0 {
                return cause
            }
            return TrashRejection.stagingCleanupFailed(stagedFullPath, describeError(cause))
        }

        func verifyStaged() throws {
            guard let postStageVerify else { return }
            // Bind pathname-based validators to the pinned parent and staged inode.
            let stagedURL = URL(fileURLWithPath: stagedFullPath)
            guard FileIdentity.capture(atPath: stagedFullPath) == expected else {
                throw TrashRejection.identityChanged
            }
            if let rejection = postStageVerify(stagedURL) { throw TrashRejection.reviewRejected(rejection) }
            guard FileIdentity.capture(atPath: stagedFullPath) == expected else {
                throw TrashRejection.identityChanged
            }
        }

        if !isDir {
            var stagedStat = stat()
            guard fstatat(parentFD, stagingName, &stagedStat, AT_SYMLINK_NOFOLLOW) == 0,
                stagedStat.st_dev == expected.device,
                stagedStat.st_ino == expected.inode,
                (stagedStat.st_mode & S_IFMT) != S_IFDIR
            else {
                throw rollbackOrReport(TrashRejection.identityChanged)
            }
            if let expectedVersion {
                guard (stagedStat.st_mode & S_IFMT) == S_IFREG,
                    stagedStat.st_size >= 0,
                    UInt64(stagedStat.st_size) == expectedVersion.logicalSize,
                    stagedStat.st_mtimespec.tv_sec == expectedVersion.mtimeSeconds,
                    stagedStat.st_mtimespec.tv_nsec == expectedVersion.mtimeNanoseconds
                else {
                    throw rollbackOrReport(TrashRejection.identityChanged)
                }
            }
            do { try verifyStaged() } catch { throw rollbackOrReport(error) }
            if unlinkat(parentFD, stagingName, 0) != 0 {
                let err = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                throw rollbackOrReport(err)
            }
            return
        }

        // Open the staged directory first, then verify `fstat(stagedFD)` on the
        // opened descriptor itself so no name swap can redirect traversal.
        var stagedFD = openat(parentFD, stagingName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard stagedFD >= 0 else {
            let err = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            throw rollbackOrReport(err)
        }
        defer {
            if stagedFD >= 0 { close(stagedFD) }
        }

        var stagedStat = stat()
        guard fstat(stagedFD, &stagedStat) == 0,
            stagedStat.st_dev == expected.device,
            stagedStat.st_ino == expected.inode
        else {
            close(stagedFD)
            stagedFD = -1
            throw rollbackOrReport(TrashRejection.identityChanged)
        }

        // Preflight read-only walk: reject BEFORE unlinking anything if any
        // nested subdirectory crosses onto another mounted volume or cannot be read.
        do {
            try verifySameFilesystem(dirFD: stagedFD, expectedDevice: expected.device)
            try verifyStaged()
        } catch {
            close(stagedFD)
            stagedFD = -1
            throw rollbackOrReport(error)
        }

        do {
            try removeDirectoryContents(dirFD: stagedFD, expectedDevice: expected.device)
            close(stagedFD)
            stagedFD = -1
            if unlinkat(parentFD, stagingName, AT_REMOVEDIR) != 0 {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } catch {
            // Surface the exact staged path if partial removal left remnants under the staging name.
            throw TrashRejection.stagingCleanupFailed(stagedFullPath, describeError(error))
        }
    }

    /// Read-only preflight verifying no descendant directory crosses onto another volume.
    private nonisolated static func verifySameFilesystem(dirFD: Int32, expectedDevice: dev_t) throws {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard let dir = fdopendir(dupFD) else {
            let err = errno
            close(dupFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        defer { closedir(dir) }
        rewinddir(dir)

        while true {
            errno = 0
            guard let entryPtr = readdir(dir) else {
                let err = errno
                if err != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(err)) }
                break
            }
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
            if childStat.st_dev != expectedDevice {
                throw TrashRejection.crossesMountPoint
            }
            if (childStat.st_mode & S_IFMT) == S_IFDIR {
                let childFD = openat(dirFD, entryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                defer { close(childFD) }
                var openStat = stat()
                guard fstat(childFD, &openStat) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard openStat.st_dev == expectedDevice else {
                    throw TrashRejection.crossesMountPoint
                }
                try verifySameFilesystem(dirFD: childFD, expectedDevice: expectedDevice)
            }
        }
    }

    /// Recursively removes contents of an already-opened, device-verified directory FD.
    /// Does not close `dirFD` (caller closes it).
    private nonisolated static func removeDirectoryContents(dirFD: Int32, expectedDevice: dev_t) throws {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        guard let dir = fdopendir(dupFD) else {
            let err = errno
            close(dupFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        defer { closedir(dir) }
        rewinddir(dir)

        while true {
            errno = 0
            guard let entryPtr = readdir(dir) else {
                let err = errno
                if err != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(err)) }
                break
            }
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
            guard childStat.st_dev == expectedDevice else {
                throw TrashRejection.crossesMountPoint
            }
            if (childStat.st_mode & S_IFMT) == S_IFDIR {
                let childFD = openat(dirFD, entryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard childFD >= 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                defer { close(childFD) }
                var openStat = stat()
                guard fstat(childFD, &openStat) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                guard openStat.st_dev == expectedDevice else {
                    throw TrashRejection.crossesMountPoint
                }
                try removeDirectoryContents(dirFD: childFD, expectedDevice: expectedDevice)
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

    /// True when the parent directory or target itself is not writable by the
    /// current user (e.g. `root:wheel` `.pkg` / App Store apps in `/Applications`),
    /// so Finder may prompt for Touch ID / administrator authentication.
    nonisolated static func mayRequireElevation(for url: URL) -> Bool {
        let fm = FileManager.default
        let parent = url.deletingLastPathComponent().path
        return !fm.isWritableFile(atPath: parent) || !fm.isWritableFile(atPath: url.path)
    }

    nonisolated static func isPermissionError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain
            && (nsError.code == NSFileWriteNoPermissionError || nsError.code == NSFileReadNoPermissionError)
        {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EACCES) || nsError.code == Int(EPERM)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isPermissionError(underlying)
        }
        return false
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
        "/Library/Application Support", "/Library/Caches", "/Library/Preferences", "/Library/LaunchAgents",
        "/Library/LaunchDaemons", "/Library/PrivilegedHelperTools", "/var/db", "/private/var/db",
        "/var/db/receipts", "/private/var/db/receipts",
    ]

    nonisolated static let protectedHomeFolders = [
        "Applications", "Library", "Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music",
        "Library/Application Support", "Library/Caches", "Library/Preferences", "Library/Preferences/ByHost",
        "Library/Containers", "Library/Group Containers", "Library/Saved Application State", "Library/LaunchAgents",
        "Library/Logs", "Library/WebKit", "Library/HTTPStorages", "Library/Cookies", "Library/Application Scripts",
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
        forPath path: String, home: String, selfPaths: Set<String>, auditLogPaths: Set<String>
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
        // Protect the audit log file and every ancestor directory holding it.
        for auditPath in auditLogPaths
        where ProtectedLocations.isSameOrInside(auditPath, path) || ProtectedLocations.isSameOrInside(path, auditPath) {
            return .protectedAuditLog
        }
        return nil
    }

    /// Pure validation; `nil` means the path may be moved to the Trash or deleted.
    /// `resolveLinks: false` keeps it strictly lexical (safe for table rendering).
    /// `resolveLinks: true` also resolves intermediate directory symlinks, checks
    /// case-insensitive aliases, protects the audit log and its ancestors, and
    /// verifies POSIX `(dev, ino)` identity of the target and its real ancestors
    /// against protected roots/trees.
    nonisolated static func rejection(
        for url: URL,
        home: String,
        selfBundle: URL,
        auditLogURL: URL? = nil,
        resolveLinks: Bool = true
    ) -> TrashRejection? {
        let raw = url.path
        guard raw.hasPrefix("/") else { return .notAbsolute }
        let path = URL(fileURLWithPath: raw).standardized.path
        let home = URL(fileURLWithPath: home).standardized.path
        var selfPaths = Set([selfBundle.standardizedFileURL.path])
        var auditPaths: Set<String> = []
        if let auditLogURL {
            let std = auditLogURL.standardizedFileURL.path
            auditPaths.insert(std)
            if resolveLinks {
                let parentResolved = auditLogURL.deletingLastPathComponent().resolvingSymlinksInPath()
                    .standardizedFileURL.path
                auditPaths.insert(
                    parentResolved == "/"
                        ? "/\(auditLogURL.lastPathComponent)"
                        : "\(parentResolved)/\(auditLogURL.lastPathComponent)")
                // Also resolve `operations.jsonl` itself if it is a symlink so its target
                // file and every ancestor directory of the target are protected too.
                let fullyResolved = auditLogURL.resolvingSymlinksInPath().standardizedFileURL.path
                auditPaths.insert(fullyResolved)
            }
        }
        if resolveLinks {
            selfPaths.insert(selfBundle.resolvingSymlinksInPath().standardizedFileURL.path)
        }

        if let rejection = lexicalRejection(
            forPath: path, home: home, selfPaths: selfPaths, auditLogPaths: auditPaths)
        {
            return rejection
        }
        guard resolveLinks else { return nil }

        // Resolve ONLY intermediate parent directories first (leaving a leaf symlink intact).
        let parentURL = URL(fileURLWithPath: path).deletingLastPathComponent()
        let leafName = URL(fileURLWithPath: path).lastPathComponent
        let resolvedParent = parentURL.resolvingSymlinksInPath().standardizedFileURL.path
        let effectivePath =
            resolvedParent == "/" ? "/\(leafName)" : "\(resolvedParent)/\(leafName)"
        if effectivePath != path,
            let rejection = lexicalRejection(
                forPath: effectivePath, home: home, selfPaths: selfPaths, auditLogPaths: auditPaths)
        {
            return rejection
        }

        // Check if a leaf symlink points directly to Tessera itself or the audit log.
        let resolvedLeaf = url.resolvingSymlinksInPath().standardizedFileURL.path
        if resolvedLeaf != effectivePath {
            for selfPath in selfPaths
            where ProtectedLocations.isSameOrInside(resolvedLeaf, selfPath)
                || ProtectedLocations.isSameOrInside(selfPath, resolvedLeaf)
            {
                return .runningApplication
            }
            for auditPath in auditPaths
            where ProtectedLocations.isSameOrInside(auditPath, resolvedLeaf)
                || ProtectedLocations.isSameOrInside(resolvedLeaf, auditPath)
            {
                return .protectedAuditLog
            }
        }

        // POSIX (dev, ino) verification against protected roots, prefixes, folders,
        // selfBundle and the audit log + its ancestors.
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

        // Ensure target is neither the audit log itself nor any existing ancestor of it.
        for auditPath in auditPaths {
            var cursor = auditPath
            var steps = 0
            while steps < 256 {
                if let id = DevIno.statPath(cursor), id == targetID {
                    return .protectedAuditLog
                }
                if cursor == "/" || cursor.isEmpty { break }
                let next = URL(fileURLWithPath: cursor).deletingLastPathComponent().standardized.path
                if next == cursor { break }
                cursor = next
                steps += 1
            }
        }

        // Walk real ancestors from resolvedParent up to `/` to ensure the target
        // is not inside any protected prefix tree or inside Tessera itself.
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
        Self.rejection(
            for: url, home: home, selfBundle: selfBundle, auditLogURL: log.fileURL, resolveLinks: resolveLinks)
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

    /// Non-GUI helper/background PIDs whose executable lives inside `target.url`
    /// (for example `CrossDesk.app/Contents/MacOS/crossdesk_updater`).
    static func runningPIDsInsideBundle(of target: TrashTarget) -> [pid_t] {
        let path = target.url.standardizedFileURL.path
        let resolved = target.url.resolvingSymlinksInPath().standardizedFileURL.path
        let canonical = CoreTree.canonicalPath(path)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimated) + 128)
        let count = pids.withUnsafeMutableBytes { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listallpids(base, Int32(buf.count))
        }
        guard count > 0 else { return [] }
        // `PROC_PIDPATHINFO_MAXSIZE` is 4 * MAXPATHLEN (4096).
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        var matches: [pid_t] = []
        for index in 0..<min(Int(count), pids.count) {
            let pid = pids[index]
            guard pid > 0, pid != ownPID else { continue }
            let len = pathBuffer.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return 0 }
                return proc_pidpath(pid, base, UInt32(buf.count))
            }
            guard len > 0 else { continue }
            let execPath = pathBuffer.withUnsafeBufferPointer { buf -> String in
                guard let base = buf.baseAddress else { return "" }
                return String(cString: base)
            }
            if ProtectedLocations.isSameOrInside(execPath, path)
                || ProtectedLocations.isSameOrInside(execPath, resolved)
                || ProtectedLocations.isSameOrInside(execPath, canonical)
            {
                matches.append(pid)
            }
        }
        return matches
    }

    /// One-shot snapshot of running GUI applications and non-GUI process executable paths,
    /// avoiding O(N × P) `proc_listallpids` / `proc_pidpath` scans across large batches.
    struct RunningProcessSnapshot {
        let bundlePaths: Set<String>
        let bundleIDsWithoutURL: Set<String>
        let execPaths: [String]

        @MainActor static func capture() -> Self {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            var bundlePaths = Set<String>()
            var bundleIDsWithoutURL = Set<String>()
            for app in NSWorkspace.shared.runningApplications {
                guard app.processIdentifier != ownPID, !app.isTerminated else { continue }
                if let url = app.bundleURL {
                    let std = url.standardizedFileURL.path
                    bundlePaths.insert(std)
                    let res = url.resolvingSymlinksInPath().standardizedFileURL.path
                    bundlePaths.insert(res)
                } else if let bid = app.bundleIdentifier, !bid.isEmpty {
                    bundleIDsWithoutURL.insert(bid)
                }
            }
            var execPaths: [String] = []
            let estimated = proc_listallpids(nil, 0)
            if estimated > 0 {
                var pids = [pid_t](repeating: 0, count: Int(estimated) + 128)
                let count = pids.withUnsafeMutableBytes { buf -> Int32 in
                    guard let base = buf.baseAddress else { return 0 }
                    return proc_listallpids(base, Int32(buf.count))
                }
                if count > 0 {
                    var pathBuffer = [CChar](repeating: 0, count: 4096)
                    execPaths.reserveCapacity(Int(count))
                    for index in 0..<min(Int(count), pids.count) {
                        let pid = pids[index]
                        guard pid > 0, pid != ownPID else { continue }
                        let len = pathBuffer.withUnsafeMutableBufferPointer { buf -> Int32 in
                            guard let base = buf.baseAddress else { return 0 }
                            return proc_pidpath(pid, base, UInt32(buf.count))
                        }
                        if len > 0 {
                            let execPath = pathBuffer.withUnsafeBufferPointer { buf -> String in
                                guard let base = buf.baseAddress else { return "" }
                                return String(cString: base)
                            }
                            if !execPath.isEmpty {
                                execPaths.append(execPath)
                                if execPath.hasPrefix("/private/") {
                                    execPaths.append(String(execPath.dropFirst("/private".count)))
                                }
                            }
                        }
                    }
                }
            }
            return Self(bundlePaths: bundlePaths, bundleIDsWithoutURL: bundleIDsWithoutURL, execPaths: execPaths)
        }

        func isRunning(_ target: TrashTarget) -> Bool {
            let path = target.url.standardizedFileURL.path
            if bundlePaths.contains(path) { return true }
            if !target.bundleID.isEmpty && bundleIDsWithoutURL.contains(target.bundleID) { return true }
            // Fast-path: check against pre-captured executable paths without re-querying the kernel.
            let prefix = path.hasSuffix("/") ? path : path + "/"
            if execPaths.contains(where: { $0 == path || $0.hasPrefix(prefix) }) { return true }
            // Only resolve symlinks when the path isn't already canonical under /Users or /Applications.
            let resolved = target.url.resolvingSymlinksInPath().standardizedFileURL.path
            if resolved != path {
                if bundlePaths.contains(resolved) { return true }
                let resolvedPrefix = resolved.hasSuffix("/") ? resolved : resolved + "/"
                if execPaths.contains(where: { $0 == resolved || $0.hasPrefix(resolvedPrefix) }) { return true }
            }
            return false
        }
    }

    /// True if any GUI app or background helper inside `target` is running.
    static func isRunning(_ target: TrashTarget) -> Bool {
        !runningApplications(for: target).isEmpty || !runningPIDsInsideBundle(of: target).isEmpty
    }

    /// Paths of `targets` that are running right now (single kernel process snapshot).
    static func runningPaths(of targets: [TrashTarget]) -> Set<String> {
        guard !targets.isEmpty else { return [] }
        let snapshot = RunningProcessSnapshot.capture()
        return Set(targets.filter { snapshot.isRunning($0) }.map(\.url.path))
    }

    /// Stops every GUI app and helper process belonging to `target`. Always tries
    /// graceful termination (`terminate()` / `SIGTERM`) first; only escalates to
    /// `forceTerminate()` / `SIGKILL` when `forceStop == true` (after explicit
    /// user confirmation) AND `shouldContinue` still permits the batch.
    func stopRunningProcesses(
        for target: TrashTarget,
        forceStop: Bool,
        shouldContinue: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        if let shouldContinue, !shouldContinue() { return false }
        let initialApps = Self.runningApplications(for: target)
        let initialPIDs = Self.runningPIDsInsideBundle(of: target)
        guard !initialApps.isEmpty || !initialPIDs.isEmpty else { return true }

        let guiPIDs = Set(initialApps.map(\.processIdentifier))
        initialApps.forEach { $0.terminate() }
        for pid in initialPIDs where !guiPIDs.contains(pid) {
            _ = kill(pid, SIGTERM)
        }

        let clock = ContinuousClock()
        let gracefulBudget = forceStop ? min(quitTimeout, .seconds(3)) : quitTimeout
        let gracefulDeadline = clock.now.advanced(by: gracefulBudget)
        while clock.now < gracefulDeadline {
            if !Self.isRunning(target) { return true }
            if let shouldContinue, !shouldContinue() { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if !Self.isRunning(target) { return true }
        guard forceStop else { return false }
        if let shouldContinue, !shouldContinue() { return false }

        // User explicitly confirmed stopping running apps: force-stop stubborn menu-bar/helper processes.
        let remainingApps = Self.runningApplications(for: target)
        let remainingPIDs = Self.runningPIDsInsideBundle(of: target)
        let remainingGUIPIDs = Set(remainingApps.map(\.processIdentifier))
        remainingApps.forEach { $0.forceTerminate() }
        for pid in remainingPIDs where !remainingGUIPIDs.contains(pid) {
            _ = kill(pid, SIGKILL)
        }

        let forceDeadline = clock.now.advanced(by: min(quitTimeout, .seconds(2)))
        while clock.now < forceDeadline {
            if !Self.isRunning(target) { return true }
            if let shouldContinue, !shouldContinue() { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return !Self.isRunning(target)
    }

    // MARK: Execution

    /// Moves each application to the Trash. Rejected and failed items are logged too.
    func trashApplications(
        _ targets: [TrashTarget], requireIdentity: Bool = false, forceStopRunning: Bool = false
    ) async -> TrashBatchReport {
        await execute(
            targets, action: "trash.application", permanent: false, requireIdentity: requireIdentity,
            forceStopRunning: forceStopRunning)
    }

    /// Moves arbitrary files or folders (from Space or M6 maintenance) to the Trash
    /// via Finder (`NSWorkspace.recycle`, escalating to Finder Trash on permission errors)
    /// so Finder keeps «Put Back» metadata. Optional `shouldContinue` is checked before
    /// every dispatch point (batch, per-item fallback, and elevated Finder retry) so an
    /// FDA epoch change halts undispatched items cleanly while preserving audit logs.
    func trashItems(
        _ targets: [TrashTarget],
        requireIdentity: Bool = false,
        forceStopRunning: Bool = false,
        shouldContinue: (@MainActor () -> Bool)? = nil,
        preExecuteCheck: PreExecuteCheck? = nil,
        chunkedBatchFilter: (@Sendable (TrashTarget) -> Bool)? = nil,
        onProgress: (@MainActor (TrashProgress) -> Void)? = nil
    ) async -> TrashBatchReport {
        await execute(
            targets, action: "trash.item", permanent: false, requireIdentity: requireIdentity,
            forceStopRunning: forceStopRunning, shouldContinue: shouldContinue,
            preExecuteCheck: preExecuteCheck, chunkedBatchFilter: chunkedBatchFilter, onProgress: onProgress)
    }

    /// Permanently removes items after explicit double confirmation. Always
    /// requires a previously captured `expectedIdentity` so no unverified or
    /// replaced object can ever be permanently deleted.
    func permanentlyDeleteItems(
        _ targets: [TrashTarget],
        forceStopRunning: Bool = false,
        shouldContinue: (@MainActor () -> Bool)? = nil,
        preExecuteCheck: PreExecuteCheck? = nil,
        postStageCheck: PostStageCheck? = nil,
        onProgress: (@MainActor (TrashProgress) -> Void)? = nil
    ) async -> TrashBatchReport {
        await execute(
            targets, action: "delete.permanent", permanent: true, requireIdentity: true,
            forceStopRunning: forceStopRunning, shouldContinue: shouldContinue,
            preExecuteCheck: preExecuteCheck, postStageCheck: postStageCheck, onProgress: onProgress)
    }

    private func execute(
        _ targets: [TrashTarget],
        action: String,
        permanent: Bool,
        requireIdentity: Bool,
        forceStopRunning: Bool,
        shouldContinue: (@MainActor () -> Bool)? = nil,
        preExecuteCheck: PreExecuteCheck? = nil,
        postStageCheck: PostStageCheck? = nil,
        chunkedBatchFilter: (@Sendable (TrashTarget) -> Bool)? = nil,
        onProgress: (@MainActor (TrashProgress) -> Void)? = nil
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
        var completedCount = 0
        var freedBytes: UInt64 = 0
        let totalCount = targets.count

        func emitProgress(name: String) {
            onProgress?(TrashProgress(completed: completedCount, total: totalCount, freedBytes: freedBytes, currentName: name))
        }

        func recordAuditError(_ error: Error) {
            if report.auditLogError == nil {
                report.auditLogError = error.localizedDescription
            }
        }

        func makeLogEntry(
            operationID: String, phase: String, target: TrashTarget, result: String, error: String?
        ) -> OperationLogEntry {
            OperationLogEntry(
                timestamp: Self.timestamp(),
                operationID: operationID,
                phase: phase,
                action: action,
                path: target.url.path,
                bytes: target.bytes,
                result: result,
                error: error
            )
        }

        func writeLog(
            operationID: String, phase: String, target: TrashTarget, result: String, error: String?
        ) throws {
            try log.append(makeLogEntry(operationID: operationID, phase: phase, target: target, result: result, error: error))
        }

        func flushLogBatch(_ entries: [OperationLogEntry]) {
            guard !entries.isEmpty else { return }
            do {
                try log.appendBatch(entries)
            } catch {
                recordAuditError(error)
            }
        }

        emitProgress(name: targets.first?.name ?? "")

        // Phase 1: Validate every target with a single kernel process snapshot,
        // stop running apps if needed, and persist write-ahead intent records in batches.
        var processSnapshot = RunningProcessSnapshot.capture()
        var phase1RejectedLogs: [OperationLogEntry] = []
        var pendingIntents: [(pending: Pending, entry: OperationLogEntry)] = []

        func flushPendingIntents() {
            guard !pendingIntents.isEmpty else { return }
            let entries = pendingIntents.map(\.entry)
            do {
                try log.appendBatch(entries)
                for pair in pendingIntents {
                    ready.append(pair.pending)
                }
            } catch {
                recordAuditError(error)
                let msg = L10n.format("trash.error.logWriteFailed", error.localizedDescription)
                for pair in pendingIntents {
                    outcomes[pair.pending.index].error = msg
                    completedCount += 1
                }
            }
            pendingIntents.removeAll(keepingCapacity: true)
        }

        for (index, target) in targets.enumerated() {
            if index > 0 && index % 64 == 0 {
                flushLogBatch(phase1RejectedLogs)
                phase1RejectedLogs.removeAll(keepingCapacity: true)
                flushPendingIntents()
                await Task.yield()
            }

            let operationID = UUID().uuidString
            let path = target.url.path

            if let shouldContinue, !shouldContinue() {
                let message = L10n.string("trash.error.permissionChanged")
                outcomes[index].error = message
                phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: message))
                completedCount += 1
                continue
            }

            if let rejection = rejection(for: target.url, resolveLinks: true) {
                outcomes[index].error = rejection.message
                phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: rejection.message))
                completedCount += 1
                continue
            }
            if requireIdentity && target.expectedIdentity == nil {
                let message = TrashRejection.unverifiedIdentity.message
                outcomes[index].error = message
                phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: message))
                completedCount += 1
                continue
            }
            guard let initialID = FileIdentity.capture(atPath: path) else {
                let message = TrashRejection.notFound.message
                outcomes[index].error = message
                phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: message))
                completedCount += 1
                continue
            }
            if let expected = target.expectedIdentity, expected != initialID {
                let message = TrashRejection.identityChanged.message
                outcomes[index].error = message
                phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: message))
                completedCount += 1
                continue
            }

            var verifiedID = initialID
            if processSnapshot.isRunning(target) {
                let stopped = await stopRunningProcesses(for: target, forceStop: forceStopRunning, shouldContinue: shouldContinue)
                processSnapshot = RunningProcessSnapshot.capture()
                if !stopped {
                    let aborted = (shouldContinue != nil && !shouldContinue!())
                    let message = aborted
                        ? L10n.string("trash.error.permissionChanged")
                        : L10n.string("trash.error.stillRunning")
                    outcomes[index].error = message
                    phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: aborted ? "rejected" : "failed", error: message))
                    completedCount += 1
                    continue
                }
                if let shouldContinue, !shouldContinue() {
                    let message = L10n.string("trash.error.permissionChanged")
                    outcomes[index].error = message
                    phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: message))
                    completedCount += 1
                    continue
                }
                if let rejection = rejection(for: target.url, resolveLinks: true) {
                    outcomes[index].error = rejection.message
                    phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: rejection.message))
                    completedCount += 1
                    continue
                }
                guard let recheckedID = FileIdentity.capture(atPath: path) else {
                    let message = TrashRejection.notFound.message
                    outcomes[index].error = message
                    phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: message))
                    completedCount += 1
                    continue
                }
                if recheckedID != (target.expectedIdentity ?? initialID) {
                    let message = TrashRejection.identityChanged.message
                    outcomes[index].error = message
                    phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: message))
                    completedCount += 1
                    continue
                }
                verifiedID = recheckedID
            }

            if let rejectionMessage = await preExecuteCheck?(target, .intentPreflight) {
                outcomes[index].error = rejectionMessage
                phase1RejectedLogs.append(makeLogEntry(operationID: operationID, phase: "result", target: target, result: "rejected", error: rejectionMessage))
                completedCount += 1
                continue
            }

            let pending = Pending(index: index, target: target, operationID: operationID, verifiedIdentity: verifiedID)
            let intentEntry = makeLogEntry(operationID: operationID, phase: "intent", target: target, result: "pending", error: nil)
            pendingIntents.append((pending, intentEntry))
        }

        flushLogBatch(phase1RejectedLogs)
        flushPendingIntents()

        // Phase 2: Execute verified deletions and immediately persist each result.
        var needsElevation: [Pending] = []

        func executeBatchChunk(_ chunk: [Pending], using batch: BatchRecycler) async {
            var batchReady: [Pending] = []
            var chunkLogs: [OperationLogEntry] = []
            for item in chunk {
                if let shouldContinue, !shouldContinue() {
                    let message = L10n.string("trash.error.permissionChanged")
                    outcomes[item.index].error = message
                    chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "rejected", error: message))
                    completedCount += 1
                    continue
                }
                if let rejection = rejection(for: item.target.url, resolveLinks: true) {
                    outcomes[item.index].error = rejection.message
                    chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "rejected", error: rejection.message))
                    completedCount += 1
                    continue
                }
                if FileIdentity.capture(atPath: item.target.url.path) != item.verifiedIdentity {
                    let message = TrashRejection.identityChanged.message
                    outcomes[item.index].error = message
                    chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "rejected", error: message))
                    completedCount += 1
                    continue
                }
                if let rejectionMessage = await preExecuteCheck?(item.target, .beforeExecute) {
                    outcomes[item.index].error = rejectionMessage
                    chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "rejected", error: rejectionMessage))
                    completedCount += 1
                    continue
                }
                batchReady.append(item)
            }
            flushLogBatch(chunkLogs)
            chunkLogs.removeAll(keepingCapacity: true)

            guard !batchReady.isEmpty else {
                emitProgress(name: chunk.last?.target.name ?? "")
                return
            }
            if let shouldContinue, !shouldContinue() {
                let message = L10n.string("trash.error.permissionChanged")
                for item in batchReady {
                    outcomes[item.index].error = message
                    chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "rejected", error: message))
                    completedCount += 1
                }
                flushLogBatch(chunkLogs)
                emitProgress(name: batchReady.last?.target.name ?? "")
                return
            }

            do {
                try await batch(batchReady.map(\.target.url))
                for item in batchReady {
                    chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "success", error: nil))
                    completedCount += 1
                    freedBytes &+= item.target.bytes
                }
                flushLogBatch(chunkLogs)
                emitProgress(name: batchReady.last?.target.name ?? "")
            } catch {
                if Self.isUserCancelled(error) {
                    let message = Self.describeError(error)
                    for item in batchReady {
                        outcomes[item.index].error = message
                        chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "failed", error: message))
                        completedCount += 1
                    }
                    flushLogBatch(chunkLogs)
                    emitProgress(name: batchReady.last?.target.name ?? "")
                } else {
                    for item in batchReady {
                        let path = item.target.url.path
                        let currentID: FileIdentity
                        switch FileIdentity.probe(atPath: path) {
                        case .absent:
                            chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "success", error: nil))
                            completedCount += 1
                            freedBytes &+= item.target.bytes
                            continue
                        case .inaccessible(let err):
                            let message = Self.describeError(NSError(domain: NSPOSIXErrorDomain, code: Int(err)))
                            outcomes[item.index].error = message
                            chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "failed", error: message))
                            completedCount += 1
                            continue
                        case .present(let id):
                            currentID = id
                        }
                        if let shouldContinue, !shouldContinue() {
                            let message = L10n.string("trash.error.permissionChanged")
                            outcomes[item.index].error = message
                            chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "rejected", error: message))
                            completedCount += 1
                            continue
                        }
                        if currentID != item.verifiedIdentity {
                            let message = TrashRejection.identityChanged.message
                            outcomes[item.index].error = message
                            chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "rejected", error: message))
                            completedCount += 1
                            continue
                        }
                        do {
                            try await recycle(item.target.url)
                            chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "success", error: nil))
                            completedCount += 1
                            freedBytes &+= item.target.bytes
                        } catch {
                            if recycleElevated != nil && Self.isPermissionError(error) {
                                needsElevation.append(item)
                            } else {
                                let message = Self.describeError(error)
                                outcomes[item.index].error = message
                                chunkLogs.append(makeLogEntry(operationID: item.operationID, phase: "result", target: item.target, result: "failed", error: message))
                                completedCount += 1
                            }
                        }
                    }
                    flushLogBatch(chunkLogs)
                    emitProgress(name: batchReady.last?.target.name ?? "")
                }
            }
        }

        func executeSerial(_ items: [Pending]) async {
            for item in items {
                if let shouldContinue, !shouldContinue() {
                    let message = L10n.string("trash.error.permissionChanged")
                    outcomes[item.index].error = message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: message)
                    } catch { recordAuditError(error) }
                    completedCount += 1
                    emitProgress(name: item.target.name)
                    continue
                }
                if let rejection = rejection(for: item.target.url, resolveLinks: true) {
                    outcomes[item.index].error = rejection.message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: rejection.message)
                    } catch { recordAuditError(error) }
                    completedCount += 1
                    emitProgress(name: item.target.name)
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
                    completedCount += 1
                    emitProgress(name: item.target.name)
                    continue
                }
                if let rejectionMessage = await preExecuteCheck?(item.target, .beforeExecute) {
                    outcomes[item.index].error = rejectionMessage
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: rejectionMessage)
                    } catch { recordAuditError(error) }
                    completedCount += 1
                    emitProgress(name: item.target.name)
                    continue
                }
                do {
                    if permanent {
                        let target = item.target
                        if usesDefaultPermanentRemover {
                            try await Self.removeItemPermanentlyVerified(
                                target.url, expected: item.verifiedIdentity, expectedVersion: target.expectedVersion,
                                postStageVerify: { staged in postStageCheck?(target, staged) })
                        } else {
                            if let rejection = postStageCheck?(target, target.url) {
                                throw TrashRejection.reviewRejected(rejection)
                            }
                            try await removePermanently(item.target.url, item.verifiedIdentity)
                        }
                    } else {
                        try await recycle(item.target.url)
                    }
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "success", error: nil)
                    } catch { recordAuditError(error) }
                    completedCount += 1
                    freedBytes &+= item.target.bytes
                    emitProgress(name: item.target.name)
                } catch {
                    if !permanent && recycleElevated != nil && Self.isPermissionError(error) {
                        needsElevation.append(item)
                    } else {
                        let message = Self.describeError(error)
                        outcomes[item.index].error = message
                        do {
                            try writeLog(
                                operationID: item.operationID, phase: "result", target: item.target,
                                result: "failed", error: message)
                        } catch { recordAuditError(error) }
                        completedCount += 1
                        emitProgress(name: item.target.name)
                    }
                }
            }
        }

        if !permanent, let batch = recycleBatch, ready.count > 1 {
            if preExecuteCheck == nil {
                await executeBatchChunk(ready, using: batch)
            } else if let chunkedBatchFilter, ready.count > 8 {
                // Chunk non-duplicate safe Trash items (64 per Finder IPC round-trip)
                // while keeping duplicate-bearing items strictly 1-by-1.
                let batchable = ready.filter { chunkedBatchFilter($0.target) }
                let serial = ready.filter { !chunkedBatchFilter($0.target) }
                let chunkSize = 64
                var offset = 0
                while offset < batchable.count {
                    let end = min(offset + chunkSize, batchable.count)
                    await executeBatchChunk(Array(batchable[offset..<end]), using: batch)
                    offset = end
                }
                if !serial.isEmpty {
                    await executeSerial(serial)
                }
            } else {
                await executeSerial(ready)
            }
        } else {
            await executeSerial(ready)
        }

        // Phase 2b: Escalate permission-blocked Trash items through Finder.
        // When `preExecuteCheck` is supplied, submit one item at a time so each
        // item is re-verified immediately before Finder acts on it; otherwise batch
        // so Touch ID / administrator authentication prompts once.
        if !permanent, let elevated = recycleElevated, !needsElevation.isEmpty {
            if let preExecuteCheck {
                for item in needsElevation {
                    if let shouldContinue, !shouldContinue() {
                        let message = L10n.string("trash.error.permissionChanged")
                        outcomes[item.index].error = message
                        do {
                            try writeLog(
                                operationID: item.operationID, phase: "result", target: item.target,
                                result: "rejected", error: message)
                        } catch { recordAuditError(error) }
                        continue
                    }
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
                    if let rejectionMessage = await preExecuteCheck(item.target, .beforeExecute) {
                        outcomes[item.index].error = rejectionMessage
                        do {
                            try writeLog(
                                operationID: item.operationID, phase: "result", target: item.target,
                                result: "rejected", error: rejectionMessage)
                        } catch { recordAuditError(error) }
                        continue
                    }
                    do {
                        try await elevated([item.target.url])
                        do {
                            try writeLog(
                                operationID: item.operationID, phase: "result", target: item.target,
                                result: "success", error: nil)
                        } catch { recordAuditError(error) }
                    } catch {
                        let message = Self.describeError(error)
                        switch FileIdentity.probe(atPath: item.target.url.path) {
                        case .absent:
                            do {
                                try writeLog(
                                    operationID: item.operationID, phase: "result", target: item.target,
                                    result: "success", error: nil)
                            } catch { recordAuditError(error) }
                        case .present:
                            outcomes[item.index].error = message
                            do {
                                try writeLog(
                                    operationID: item.operationID, phase: "result", target: item.target,
                                    result: "failed", error: message)
                            } catch { recordAuditError(error) }
                        case .inaccessible(let err):
                            let probeMessage = Self.describeError(
                                NSError(domain: NSPOSIXErrorDomain, code: Int(err)))
                            outcomes[item.index].error = probeMessage
                            do {
                                try writeLog(
                                    operationID: item.operationID, phase: "result", target: item.target,
                                    result: "failed", error: probeMessage)
                            } catch { recordAuditError(error) }
                        }
                    }
                }
            } else if let shouldContinue, !shouldContinue() {
                let message = L10n.string("trash.error.permissionChanged")
                for item in needsElevation {
                    outcomes[item.index].error = message
                    do {
                        try writeLog(
                            operationID: item.operationID, phase: "result", target: item.target,
                            result: "rejected", error: message)
                    } catch { recordAuditError(error) }
                }
            } else {
                var elevatedReady: [Pending] = []
                for item in needsElevation {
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
                        elevatedReady.append(item)
                    }
                }

                if !elevatedReady.isEmpty {
                    do {
                        try await elevated(elevatedReady.map(\.target.url))
                        for item in elevatedReady {
                            do {
                                try writeLog(
                                    operationID: item.operationID, phase: "result", target: item.target,
                                    result: "success", error: nil)
                            } catch { recordAuditError(error) }
                        }
                    } catch {
                        let message = Self.describeError(error)
                        for item in elevatedReady {
                            switch FileIdentity.probe(atPath: item.target.url.path) {
                            case .absent:
                                do {
                                    try writeLog(
                                        operationID: item.operationID, phase: "result", target: item.target,
                                        result: "success", error: nil)
                                } catch { recordAuditError(error) }
                            case .present:
                                outcomes[item.index].error = message
                                do {
                                    try writeLog(
                                        operationID: item.operationID, phase: "result", target: item.target,
                                        result: "failed", error: message)
                                } catch { recordAuditError(error) }
                            case .inaccessible(let err):
                                let probeMessage = Self.describeError(
                                    NSError(domain: NSPOSIXErrorDomain, code: Int(err)))
                                outcomes[item.index].error = probeMessage
                                do {
                                    try writeLog(
                                        operationID: item.operationID, phase: "result", target: item.target,
                                        result: "failed", error: probeMessage)
                                } catch { recordAuditError(error) }
                            }
                        }
                    }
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

extension TrashService {
    /// Freeze immutable policy inputs on the main actor, then validate audit rows off it.
    struct ValidationContext: Sendable {
        let home: String
        let selfBundle, auditLog: URL
    }
    var validationContext: ValidationContext { .init(home: home, selfBundle: selfBundle, auditLog: log.fileURL) }

    nonisolated static func validate(_ path: String, context: ValidationContext) -> FileIdentity? {
        let standardized = LibraryScanPaths.standardized(path)
        // metadata accepts only regular files/directories from a single no-follow lstat.
        // Full rejection also compares protected inodes and resolves the audit log itself.
        guard let metadata = LibraryScanPaths.metadata(path), metadata.st_flags & UInt32(SF_DATALESS) == 0,
            case .present(let id) = FileIdentity.probe(standardized: standardized, metadata: metadata),
            CoreTree.strictCanonicalPath(path) == standardized,
            rejection(for: URL(fileURLWithPath: path), home: context.home, selfBundle: context.selfBundle,
                      auditLogURL: context.auditLog) == nil,
            FileIdentity.capture(atPath: path) == id else { return nil }
        return id
    }
}
