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

    /// Whether this process has Full Disk Access: the user TCC database is
    /// readable only with it. Read-only probe; nothing is written.
    static func hasFullDiskAccess() -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let probes = [
            "\(home)/Library/Application Support/com.apple.TCC/TCC.db",
            "/Library/Application Support/com.apple.TCC/TCC.db",
        ]
        for path in probes {
            let descriptor = open(path, O_RDONLY)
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

    @MainActor
    static func openFullDiskAccessSettings() {
        NSWorkspace.shared.open(fullDiskAccessSettingsURL)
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
