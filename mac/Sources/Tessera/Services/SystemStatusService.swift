import AppKit
import Darwin
import Foundation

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

    /// Whether this process has Full Disk Access: probes standard FDA-only user
    /// locations (`Safari`, `Mail`, `Messages`) and falls back to the system TCC
    /// directory itself (`O_DIRECTORY`) without ever opening `TCC.db`. Read-only;
    /// nothing is written and no per-folder consent dialog is triggered.
    static func hasFullDiskAccess() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let fileProbes = [
            "\(home)/Library/Safari/Bookmarks.plist",
        ]
        for path in fileProbes {
            let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
            if descriptor >= 0 {
                close(descriptor)
                return true
            }
        }
        let dirProbes = [
            "\(home)/Library/Safari",
            "\(home)/Library/Mail",
            "\(home)/Library/Messages",
            "/Library/Application Support/com.apple.TCC",
        ]
        for path in dirProbes {
            let descriptor = open(path, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC)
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
    /// itself). Opening them read-only and closing immediately makes `tccd` record
    /// a denial for this app without raising per-folder consent prompts.
    static var fullDiskAccessRegistrationProbes: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "\(home)/Library/Safari/Bookmarks.plist",
            "\(home)/Library/Safari",
            "\(home)/Library/Mail",
            "\(home)/Library/Messages",
        ]
    }

    /// Read-only touch of every registration probe. Returns how many opened.
    @discardableResult
    static func touchFullDiskAccessProbes(_ paths: [String] = fullDiskAccessRegistrationProbes) -> Int {
        var opened = 0
        for path in paths {
            let descriptor = open(path, O_RDONLY | O_NONBLOCK)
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
    static var applicationBundleURL: URL { Bundle.main.bundleURL }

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

/// Serializes cache writes per canonical root path and drops stale snapshots so
/// a slow background save from an earlier scan can never overwrite a newer cache.
actor ScanCacheCoordinator {
    static let shared = ScanCacheCoordinator()
    private var latestGeneration: [String: UInt64] = [:]

    @discardableResult
    func saveIfLatest(tree: CoreTree, rootPath: String, generation: UInt64) -> Bool {
        let key = CoreTree.canonicalPath(rootPath)
        if let current = latestGeneration[key], generation < current {
            return false
        }
        latestGeneration[key] = generation
        return tree.saveCache(to: ScanCache.url(forRoot: rootPath))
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
