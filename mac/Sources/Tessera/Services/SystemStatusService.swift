import AppKit
import Darwin
import Foundation
import os

/// Capacity of one mounted volume.
struct VolumeSnapshot: Sendable, Equatable {
    var name: String
    var totalBytes: UInt64
    /// Free right now, excluding purgeable space.
    var availableBytes: UInt64
    /// Free for important use, including purgeable space the system can reclaim.
    var importantAvailableBytes: UInt64

    var usedBytes: UInt64 { totalBytes > availableBytes ? totalBytes - availableBytes : 0 }
    var purgeableBytes: UInt64 {
        importantAvailableBytes > availableBytes ? importantAvailableBytes - availableBytes : 0
    }
    var usedFraction: Double { totalBytes == 0 ? 0 : Double(usedBytes) / Double(totalBytes) }
}

/// Read-only system facts: volume capacity and Full Disk Access.
enum SystemStatusService {
    /// Capacity of the volume containing `url` (the startup disk by default).
    static func volume(containing url: URL = URL(fileURLWithPath: "/")) -> VolumeSnapshot? {
        let keys: Set<URLResourceKey> = [
            .volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeAvailableCapacityForImportantUsageKey,
        ]
        guard let values = try? url.resourceValues(forKeys: keys), let total = values.volumeTotalCapacity else {
            return nil
        }
        let available = UInt64(max(0, values.volumeAvailableCapacity ?? 0))
        let important = UInt64(max(0, values.volumeAvailableCapacityForImportantUsage ?? Int64(available)))
        return VolumeSnapshot(
            name: values.volumeLocalizedName ?? "Macintosh HD",
            totalBytes: UInt64(max(0, total)),
            availableBytes: available,
            importantAvailableBytes: max(important, available)
        )
    }

    /// Opens `path` strictly component-by-component with `O_NOFOLLOW`, rejecting
    /// any symbolic link anywhere along the path (including intermediate parents)
    /// and validating the opened file type via `fstat`. Returns `-1` on rejection.
    static func openNoFollow(path: String, expectDirectory: Bool) -> Int32 {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            errno = EINVAL
            return -1
        }
        let rawParts = path.split(separator: "/", omittingEmptySubsequences: false)
        var components: [String] = []
        for part in rawParts {
            if part.isEmpty { continue }
            if part == "." || part == ".." {
                errno = EINVAL
                return -1
            }
            components.append(String(part))
        }
        if components.isEmpty {
            guard expectDirectory else {
                errno = EISDIR
                return -1
            }
            return open("/", O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC)
        }
        var dirFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { return -1 }
        for component in components.dropLast() {
            let nextFD = openat(dirFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let savedErr = errno
            close(dirFD)
            guard nextFD >= 0 else {
                errno = savedErr
                return -1
            }
            dirFD = nextFD
        }
        let leaf = components[components.count - 1]
        let flags = (expectDirectory ? (O_RDONLY | O_DIRECTORY) : O_RDONLY) | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd = openat(dirFD, leaf, flags)
        let savedErr = errno
        close(dirFD)
        guard fd >= 0 else {
            errno = savedErr
            return -1
        }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let statErr = errno
            close(fd)
            errno = statErr
            return -1
        }
        let expectedType: mode_t = expectDirectory ? S_IFDIR : S_IFREG
        guard (info.st_mode & S_IFMT) == expectedType else {
            close(fd)
            errno = expectDirectory ? ENOTDIR : EPERM
            return -1
        }
        return fd
    }

    private struct FullDiskAccessProbe: Sendable {
        let path: String
        let expectDirectory: Bool
    }

    private static let systemTCCDirectoryProbe = FullDiskAccessProbe(
        path: "/Library/Application Support/com.apple.TCC",
        expectDirectory: true
    )

    private static var userFullDiskAccessProbes: [FullDiskAccessProbe] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            FullDiskAccessProbe(path: "\(home)/Library/Safari/Bookmarks.plist", expectDirectory: false),
            FullDiskAccessProbe(path: "\(home)/Library/Safari", expectDirectory: true),
            FullDiskAccessProbe(path: "\(home)/Library/Mail", expectDirectory: true),
            FullDiskAccessProbe(path: "\(home)/Library/Messages", expectDirectory: true),
        ]
    }

    /// Whether this process has Full Disk Access. Primarily verifies the root-owned
    /// system TCC directory itself (`/Library/Application Support/com.apple.TCC`)
    /// component-by-component with `O_NOFOLLOW` so user-folder symlinks or spoofed
    /// directories can never produce a false positive or trigger per-folder prompts.
    /// Never opens `TCC.db`.
    static func hasFullDiskAccess() -> Bool {
        let sysFD = openNoFollow(
            path: systemTCCDirectoryProbe.path,
            expectDirectory: systemTCCDirectoryProbe.expectDirectory
        )
        if sysFD >= 0 {
            var info = stat()
            let validRootOwned = fstat(sysFD, &info) == 0 && info.st_uid == 0
            close(sysFD)
            return validRootOwned
        }
        // If the system TCC directory exists and denied access (`EPERM`/`EACCES`)
        // or failed symlink validation, do NOT fall back to user-writable paths.
        if errno != ENOENT {
            return false
        }
        for probe in userFullDiskAccessProbes {
            let descriptor = openNoFollow(path: probe.path, expectDirectory: probe.expectDirectory)
            if descriptor >= 0 {
                close(descriptor)
                return true
            }
        }
        return false
    }

    /// System Settings › Privacy & Security › Full Disk Access.
    static let fullDiskAccessSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!

    /// Files and directories that only Full Disk Access can open (never `TCC.db`
    /// itself). Opened strictly via component-by-component `O_NOFOLLOW` so a
    /// symlink inside `~/Library` can never redirect a probe to a per-folder
    /// prompted location or a world-readable target.
    static var fullDiskAccessRegistrationProbes: [String] {
        [systemTCCDirectoryProbe.path] + userFullDiskAccessProbes.map(\.path)
    }

    /// Read-only `O_NOFOLLOW` touch of every registration probe. Returns how many opened.
    @discardableResult
    static func touchFullDiskAccessProbes(_ paths: [String] = fullDiskAccessRegistrationProbes) -> Int {
        let expectDirByPath = Dictionary(
            uniqueKeysWithValues: ([systemTCCDirectoryProbe] + userFullDiskAccessProbes).map {
                ($0.path, $0.expectDirectory)
            }
        )
        var opened = 0
        for path in paths {
            let expectDir = expectDirByPath[path] ?? !path.hasSuffix(".plist")
            let descriptor = openNoFollow(path: path, expectDirectory: expectDir)
            if descriptor >= 0 {
                close(descriptor)
                opened += 1
            }
        }
        return opened
    }

    /// Whether stale Full Disk Access entries for `bundleID` should be cleared
    /// before opening System Settings. Only true when access is currently NOT
    /// working and we are running inside the Tessera bundle (never in tests or
    /// when a valid grant is already active).
    static func shouldResetStaleFullDiskAccess(hasAccess: Bool, bundleID: String?) -> Bool {
        !hasAccess && bundleID == "com.b1mango.tessera"
    }

    /// Clears a broken stale TCC entry left by an earlier ad-hoc signed build.
    /// Otherwise System Settings keeps showing Tessera toggled ON with the old
    /// binary's CDHash, and dragging the new build into the list will not update
    /// it. Safe because it only runs when `hasFullDiskAccess()` is false.
    @discardableResult
    static func resetStaleFullDiskAccessIfNeeded(
        bundleID: String? = Bundle.main.bundleIdentifier
    ) -> Bool {
        guard shouldResetStaleFullDiskAccess(hasAccess: hasFullDiskAccess(), bundleID: bundleID),
            let bundleID
        else { return false }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
        process.arguments = ["reset", "SystemPolicyAllFiles", bundleID]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    /// Clears any stale broken FDA entry, probes once so `tccd` records the
    /// current binary's signature, then opens the Full Disk Access pane.
    @MainActor
    static func openFullDiskAccessSettings() {
        Task {
            await Task.detached(priority: .userInitiated) {
                resetStaleFullDiskAccessIfNeeded()
                touchFullDiskAccessProbes()
            }.value
            NSWorkspace.shared.open(fullDiskAccessSettingsURL)
        }
    }

    /// The running application bundle (what the user drags into the list).
    /// Resolves symlinks (e.g. a Desktop shortcut pointing to `~/Applications`)
    /// so dragging `public.file-url` targets the non-TCC real bundle directly.
    static var applicationBundleURL: URL { Bundle.main.bundleURL.resolvingSymlinksInPath() }

    @MainActor
    static func revealApplicationInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([applicationBundleURL])
    }
}

/// User folders guarded by per-folder privacy consent (TCC). Without Full
/// Disk Access, merely listing them makes macOS show one prompt per folder,
/// so automatic work must not touch them. Matching is purely lexical.
enum ProtectedLocations {
    static let homeRelative = [
        "Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music",
        "Library/Mobile Documents", "Library/Mail", "Library/Messages", "Library/Safari",
        "Library/Containers", "Library/Group Containers", "Library/Calendars",
        "Library/Application Support/AddressBook", "Library/Application Support/CallHistoryDB",
        "Library/HomeKit", "Library/Cookies",
    ]

    /// Removable and network volumes have their own consent prompt.
    static let absolute = ["/Volumes"]

    /// Whether `path` is one of the guarded folders or lies inside one.
    static func contains(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        let path = URL(fileURLWithPath: path).standardized.path
        let homes = [home, "/System/Volumes/Data" + home]
        for base in homes {
            for relative in homeRelative where isSameOrInside(path, base + "/" + relative) {
                return true
            }
        }
        return absolute.contains { isSameOrInside(path, $0) }
    }

    /// Whether scanning `path` recursively would enter any guarded folder
    /// (either `path` lies inside one, or is an ancestor of one such as
    /// `~/Library` or `~/Library/Application Support`).
    static func intersects(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        let path = URL(fileURLWithPath: path).standardized.path
        let homes = [home, "/System/Volumes/Data" + home]
        for base in homes {
            for relative in homeRelative {
                let guarded = base + "/" + relative
                if isSameOrInside(path, guarded) || isSameOrInside(guarded, path) {
                    return true
                }
            }
        }
        return absolute.contains { isSameOrInside(path, $0) || isSameOrInside($0, path) }
    }

    /// Component-aware, case-insensitive prefix test (matches default APFS
    /// semantics and is strictly safer on case-sensitive volumes):
    /// `/a/b` is inside `/a`, `/ab` is not.
    static func isSameOrInside(_ path: String, _ base: String) -> Bool {
        let lhs = normalizedForComparison(path)
        let rhs = normalizedForComparison(base)
        if rhs == "/" { return lhs.hasPrefix("/") }
        return lhs == rhs || lhs.hasPrefix(rhs + "/")
    }

    private static func normalizedForComparison(_ raw: String) -> String {
        var normalized = URL(fileURLWithPath: raw).standardized.path
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized.lowercased()
    }
}

/// Locations of space snapshots under `~/Library/Caches/com.b1mango.tessera/`.
enum ScanCache {
    static var directory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.b1mango.tessera", isDirectory: true)
    }

    /// One snapshot file per scanned root, named by a stable FNV-1a hash.
    static func url(forRoot path: String, in directory: URL = ScanCache.directory) -> URL {
        directory.appendingPathComponent("space-\(stableHash(path)).tscache")
    }

    static func stableHash(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x0000_0100_0000_01B3
        }
        return String(hash, radix: 16)
    }

    static func modificationDate(of url: URL) -> Date? {
        (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}

/// Synchronous lock-protected epoch for scan cache clears so callers can bind
/// a tree snapshot to the current clear epoch BEFORE scheduling an async save task.
enum ScanCacheClearEpoch {
    private static let state = OSAllocatedUnfairLock<UInt64>(initialState: 0)

    static func current() -> UInt64 {
        state.withLock { $0 }
    }

    @discardableResult
    static func advance() -> UInt64 {
        state.withLock { value in
            value &+= 1
            return value
        }
    }
}

/// Serializes cache writes and clears per canonical root path and drops stale
/// snapshots so a slow background save from an earlier scan can never overwrite
/// a newer cache or race with «Clear Cache».
actor ScanCacheCoordinator {
    static let shared = ScanCacheCoordinator()
    private var latestGeneration: [String: UInt64] = [:]

    func currentClearEpoch() -> UInt64 {
        ScanCacheClearEpoch.current()
    }

    @discardableResult
    func saveIfLatest(
        tree: CoreTree,
        rootPath: String,
        generation: UInt64,
        expectedClearEpoch: UInt64? = nil
    ) -> Bool {
        if let expectedClearEpoch, expectedClearEpoch != ScanCacheClearEpoch.current() {
            return false
        }
        let key = CoreTree.canonicalPath(rootPath)
        if let current = latestGeneration[key], generation < current {
            return false
        }
        latestGeneration[key] = generation
        return tree.saveCache(to: ScanCache.url(forRoot: rootPath))
    }

    static func isManagedCacheFileName(_ name: String) -> Bool {
        guard name.hasPrefix("space-"), name.hasSuffix(".tscache") else { return false }
        let middle = name.dropFirst("space-".count).dropLast(".tscache".count)
        guard !middle.isEmpty, middle.count <= 16 else { return false }
        return middle.unicodeScalars.allSatisfy { scalar in
            (scalar >= "0" && scalar <= "9") || (scalar >= "a" && scalar <= "f")
        }
    }

    /// Measures only Tessera-managed regular `.tscache` files inside a verified
    /// non-symlink cache directory descriptor.
    func measureSize(in directory: URL = ScanCache.directory) -> UInt64 {
        let dirFD = SystemStatusService.openNoFollow(path: directory.path, expectDirectory: true)
        guard dirFD >= 0 else { return 0 }
        guard let dir = fdopendir(dirFD) else {
            close(dirFD)
            return 0
        }
        defer { closedir(dir) }
        var total: UInt64 = 0
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            guard Self.isManagedCacheFileName(name) else { continue }
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                (st.st_mode & S_IFMT) == S_IFREG
            else { continue }
            total &+= UInt64(max(0, st.st_blocks)) * 512
        }
        return total
    }

    /// Serialized, symlink-safe removal of Tessera-managed regular `.tscache` files only.
    func clearAll(in directory: URL = ScanCache.directory) throws -> Int {
        let dirFD = SystemStatusService.openNoFollow(path: directory.path, expectDirectory: true)
        if dirFD < 0 {
            if errno == ENOENT {
                ScanCacheClearEpoch.advance()
                latestGeneration.removeAll()
                return 0
            }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        guard let dir = fdopendir(dirFD) else {
            let err = errno
            close(dirFD)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        defer { closedir(dir) }

        var names: [String] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if Self.isManagedCacheFileName(name) {
                names.append(name)
            }
        }
        var removed = 0
        for name in names {
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            // Strictly refuse non-regular files (directories, symlinks, FIFOs).
            guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
            if unlinkat(dirFD, name, 0) != 0 {
                if errno == ENOENT { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            removed += 1
        }
        // Only invalidate prior generations after the clear itself succeeds, and reset
        // tracked generations cleanly so future scans save normally.
        ScanCacheClearEpoch.advance()
        latestGeneration.removeAll()
        return removed
    }
}

/// Finder actions shared by both sections. Read-only: nothing is deleted.
@MainActor
enum FinderService {
    static func reveal(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    static func copyPath(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}
