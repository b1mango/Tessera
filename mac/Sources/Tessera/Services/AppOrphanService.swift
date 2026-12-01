import AppKit
import Darwin
import Foundation

struct OrphanItem: Sendable, Identifiable, Hashable {
    var id: String { path }
    var path: String
    var name: String
    var identifier: String
    var kind: LeftoverKind
    var sizeBytes: UInt64
    var modifiedDate: Date?
    var reasonKey: String
    var reasonDetail: String?
    var requiresAdmin: Bool
    /// Only explicitly rebuildable/transient locations (Caches, Saved Application State,
    /// HTTPStorages, WebKit, Logs, CrashReporter, sharedfilelist, ~/.cache) are eligible
    /// for Finder Trash from the orphan scanner. Persistent data roots (Application Support,
    /// Preferences, Containers, Group Containers, ~/.dotdirs) and name-inferred configs
    /// remain read-only so users never lose retained app data or standalone CLI settings.
    var canTrash: Bool = false
    /// Scan-time POSIX identity frozen when the orphan was validated (excluding symlinks).
    var fileIdentity: FileIdentity?

    var url: URL { URL(fileURLWithPath: path) }
    var defaultSelected: Bool { false }
    var reasonText: String {
        if let reasonDetail { return L10n.format(reasonKey, reasonDetail) }
        return L10n.string(reasonKey)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.name == rhs.name && lhs.identifier == rhs.identifier
            && lhs.kind == rhs.kind && lhs.sizeBytes == rhs.sizeBytes
            && lhs.modifiedDate == rhs.modifiedDate && lhs.reasonKey == rhs.reasonKey
            && lhs.reasonDetail == rhs.reasonDetail && lhs.requiresAdmin == rhs.requiresAdmin
            && lhs.canTrash == rhs.canTrash && lhs.fileIdentity == rhs.fileIdentity
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(path)
        hasher.combine(identifier)
        hasher.combine(kind)
        hasher.combine(canTrash)
    }
}

struct OrphanScanReport: Sendable, Equatable {
    var items: [OrphanItem] = []
    var totalBytes: UInt64 = 0
    var skippedProtectedLocations = false
}

/// Shared read-only metadata and path checks for the two Library scanners.
struct LibraryScanPaths: Sendable {
    let home: String
    let hasFullDiskAccess: Bool

    static func standardized(_ path: String) -> String {
        // Foundation's file-URL standardization can fold `/private/var` back
        // to `/var` depending on existence, undoing POSIX link resolution.
        var components: [Substring] = []
        for component in path.split(separator: "/") {
            switch component {
            case ".": continue
            case "..": if !components.isEmpty { components.removeLast() }
            default: components.append(component)
            }
        }
        return "/" + components.joined(separator: "/")
    }

    static func metadata(_ path: String) -> stat? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        let type = info.st_mode & S_IFMT
        return type == S_IFDIR || type == S_IFREG ? info : nil
    }

    /// For paths whose symlinks may be followed (e.g. a launchd executable),
    /// inspect links component by component before touching their targets.
    func canInspect(_ path: String, recursively: Bool = false) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { return false }
        guard !hasFullDiskAccess else { return true }
        // A parent traversal after a symlink cannot safely be collapsed lexically.
        guard !path.split(separator: "/").contains("..") else { return false }
        // ProtectedLocations uses a non-root home when joining relative paths.
        let compatibilityHome = home == "/" ? "" : home
        var target = Self.standardized(path)
        for _ in 0..<40 {
            let protected = recursively
                ? ProtectedLocations.intersects(target, home: compatibilityHome)
                : ProtectedLocations.contains(target, home: compatibilityHome)
            guard !protected else { return false }
            let parts = target.split(separator: "/")
            var current = "/"
            var redirected = false
            for (index, part) in parts.enumerated() {
                let next = ZapRuleCatalog.joinPath(current, String(part))
                guard !ProtectedLocations.contains(next, home: compatibilityHome) else { return false }
                if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: next) {
                    guard !destination.split(separator: "/").contains("..") else { return false }
                    let absolute = destination.hasPrefix("/") ? destination : ZapRuleCatalog.joinPath(current, destination)
                    let suffix = parts.dropFirst(index + 1).joined(separator: "/")
                    target = Self.standardized(suffix.isEmpty ? absolute : ZapRuleCatalog.joinPath(absolute, suffix))
                    redirected = true
                    break
                }
                current = next
            }
            if !redirected {
                return !AppInventoryService.leadsIntoProtectedLocation(URL(fileURLWithPath: target), home: compatibilityHome)
            }
        }
        return false
    }

    func isUnredirected(_ path: String, under root: String) -> Bool {
        let foundationRoot = URL(fileURLWithPath: root).standardizedFileURL.path
        // Use the same spelling for both arguments to the shared helper.
        let expected = ZapRuleCatalog.expectedCanonicalPath(for: foundationRoot, under: foundationRoot)
        guard canInspect(path), let rootInfo = Self.metadata(root), rootInfo.st_mode & S_IFMT == S_IFDIR,
            CoreTree.canonicalPath(root) == expected
        else { return false }
        if path == root { return true }
        guard path.hasPrefix(root + "/") else { return false }
        var cursor = root
        for component in path.dropFirst(root.count + 1).split(separator: "/") {
            cursor = ZapRuleCatalog.joinPath(cursor, String(component))
            guard Self.metadata(cursor) != nil else { return false }
        }
        return true
    }

    func children(of directory: String, under root: String) -> [String] {
        guard !Task.isCancelled, isUnredirected(directory, under: root),
            let info = Self.metadata(directory), info.st_mode & S_IFMT == S_IFDIR,
            let names = try? FileManager.default.contentsOfDirectory(atPath: directory)
        else { return [] }
        return names.map { ZapRuleCatalog.joinPath(directory, $0) }
    }

    func plist(at path: String, under root: String) -> [String: Any]? {
        guard !Task.isCancelled, isUnredirected(path, under: root),
            let info = Self.metadata(path), info.st_mode & S_IFMT == S_IFREG,
            let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
            let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        else { return nil }
        return plist as? [String: Any]
    }

    func bundleInfo(at bundle: String) -> [String: Any]? {
        plist(at: ZapRuleCatalog.joinPath(bundle, "Contents/Info.plist"), under: bundle)
    }

    /// Fast `fts_open(FTS_PHYSICAL | FTS_NOCHDIR)` size calculation that never follows
    /// symlinks, respects cancellation, and skips protected subtrees when FDA is off.
    func allocatedSize(of path: String) -> UInt64 {
        guard !Task.isCancelled, canInspect(path, recursively: true), let rootInfo = Self.metadata(path) else {
            return 0
        }
        guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            return UInt64(max(0, rootInfo.st_blocks)) &* 512
        }
        let compatibilityHome = home == "/" ? "" : home
        let checkProtected = !hasFullDiskAccess
        return path.withCString { cPath -> UInt64 in
            var argv: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: cPath), nil]
            guard let fts = fts_open(&argv, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { return 0 }
            defer { fts_close(fts) }
            var total: UInt64 = 0
            var visited = 0
            while let entry = fts_read(fts) {
                visited &+= 1
                if (visited & 0x3FF) == 0 && Task.isCancelled { break }
                let kind = Int32(entry.pointee.fts_info)
                if kind == FTS_D {
                    if checkProtected && entry.pointee.fts_level > 0,
                        let rawPath = entry.pointee.fts_path
                    {
                        let childPath = String(cString: rawPath)
                        if ProtectedLocations.intersects(childPath, home: compatibilityHome) {
                            fts_set(fts, entry, FTS_SKIP)
                            continue
                        }
                    }
                    if let statPtr = entry.pointee.fts_statp {
                        total &+= UInt64(max(0, statPtr.pointee.st_blocks)) &* 512
                    }
                } else if kind == FTS_F || kind == FTS_SL || kind == FTS_SLNONE || kind == FTS_DEFAULT {
                    if checkProtected && entry.pointee.fts_level > 0,
                        let rawPath = entry.pointee.fts_path,
                        ProtectedLocations.intersects(String(cString: rawPath), home: compatibilityHome)
                    {
                        continue
                    }
                    if let statPtr = entry.pointee.fts_statp {
                        total &+= UInt64(max(0, statPtr.pointee.st_blocks)) &* 512
                    }
                }
            }
            return total
        }
    }

    func isExcludedData(_ path: String) -> Bool {
        AppLeftoverService.isUserContentPath(path, home: home)
            || AppLeftoverService.isNonAutoCleanUserDataPath(path, home: home)
            || AppLeftoverService.isReceiptDatabasePath(path)
    }

    /// Runs `body(index)` across `0..<count` using strided worker chunks on a
    /// bounded `OperationQueue` so parallel disk/process work never starves Swift's
    /// cooperative pool or triggers nested GCD global-queue contention.
    static func parallelForEach(
        count: Int,
        minParallel: Int = 4,
        maxWorkers: Int = min(8, ProcessInfo.processInfo.activeProcessorCount),
        body: @escaping @Sendable (Int) -> Void
    ) {
        guard count > 0 else { return }
        if count < minParallel || maxWorkers <= 1 {
            for index in 0..<count { body(index) }
            return
        }
        let workers = min(maxWorkers, count)
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = workers
        let ops = (0..<workers).map { worker in
            BlockOperation {
                var index = worker
                while index < count {
                    body(index)
                    index += workers
                }
            }
        }
        queue.addOperations(ops, waitUntilFinished: true)
    }
}

struct AppOrphanService: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser.path
    var systemLibraryRoot = "/Library"
    var zapCatalog = ZapRuleCatalog.bundled
    var selfBundle = Bundle.main.bundleURL
    var auditLogURL: URL? = OperationLog().fileURL
    var hasFullDiskAccess = true
    var extraBundleIDs: Set<String> = []
    var runningBundleIDsProvider: (@Sendable () -> Set<String>)?
    var isBundleIDRegistered: (@Sendable (String) -> Bool)?
    var registeredApplicationURLsProvider: @Sendable (String) -> [URL] = Self.registeredApplicationURLs
    var systemAppRoots = ["/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities", "/System/Library/CoreServices"]
    var caskrooms = HomebrewCaskInfo.defaultCaskrooms
    var cellarRoots = ["/opt/homebrew/Cellar", "/usr/local/Cellar"]

    private static let userKinds: [(String, LeftoverKind)] = [
        ("Application Support", .applicationSupport), ("Caches", .caches), ("Preferences", .preferences),
        ("Saved Application State", .savedState), ("Containers", .containers), ("HTTPStorages", .httpStorages),
        ("WebKit", .webKit), ("Logs", .logs),
    ]
    private static func isIdentifier(_ id: String) -> Bool {
        id.wholeMatch(of: #/[a-zA-Z0-9-]+\.[a-zA-Z0-9-]+(\.[a-zA-Z0-9_-]+)+/#) != nil
    }
    static let embeddedRoots: [(String, String)] = [
        ("Contents/Library/LoginItems", "app"), ("Contents/PlugIns", "appex"), ("Contents/XPCServices", "xpc"),
        ("Contents/Helpers", "app"), ("Contents/Frameworks", "app"),
    ]

    private struct Candidate {
        let kind: LeftoverKind
        let identifier: String
        let reasonKey: String
        let requiresAdmin: Bool
        let canTrash: Bool
        let info: stat
        let identity: FileIdentity?
    }

    /// Determines whether an orphan path is strictly a rebuildable/transient
    /// artifact safe for one-click Finder Trash from the orphan scanner.
    /// Persistent user-data roots (`~/.orbstack`, `~/Library/Application Support/Steam`,
    /// `~/Library/Group Containers/...`, `~/Library/Preferences/...`, `~/Library/Containers/...`)
    /// stay read-only (`canTrash == false`) and are surfaced for manual inspection only.
    static func isTrashableOrphanPath(
        _ path: String,
        kind: LeftoverKind,
        home: String,
        systemLibrary: String
    ) -> Bool {
        let canonical = CoreTree.canonicalPath(path)
        let userLibrary = CoreTree.canonicalPath(ZapRuleCatalog.joinPath(home, "Library"))
        let sysLibrary = CoreTree.canonicalPath(systemLibrary)
        let canonicalHome = CoreTree.canonicalPath(home)

        // Rebuildable transient directories under ~/Library or /Library.
        let transientUserContainers = [
            "Caches",
            "Saved Application State",
            "HTTPStorages",
            "WebKit",
            "Logs",
            "Application Support/CrashReporter",
            "Application Support/com.apple.sharedfilelist",
        ]
        for rel in transientUserContainers {
            let root = ZapRuleCatalog.joinPath(userLibrary, rel)
            if canonical != root && ProtectedLocations.isSameOrInside(canonical, root) {
                return true
            }
        }
        let systemCaches = ZapRuleCatalog.joinPath(sysLibrary, "Caches")
        if canonical != systemCaches && ProtectedLocations.isSameOrInside(canonical, systemCaches) {
            return true
        }
        let xdgCache = ZapRuleCatalog.joinPath(canonicalHome, ".cache")
        if canonical != xdgCache && ProtectedLocations.isSameOrInside(canonical, xdgCache) {
            return true
        }
        // Everything else (Preferences, Application Support roots, Containers,
        // Group Containers, ~/.dotdirs, ~/.config, etc.) stays read-only.
        _ = kind
        return false
    }

    func scan(installedApps: [AppRecord]) -> OrphanScanReport {
        let home = LibraryScanPaths.standardized(home)
        let paths = LibraryScanPaths(home: home, hasFullDiskAccess: hasFullDiskAccess)
        let userLibrary = ZapRuleCatalog.joinPath(home, "Library")
        let systemLibrary = LibraryScanPaths.standardized(systemLibraryRoot)
        var report = OrphanScanReport()
        guard !Task.isCancelled else { return report }
        let owners = ownership(installedApps: installedApps, paths: paths)
        var registrationCache: [String: Bool] = [:]
        var candidates: [String: Candidate] = [:]
        var installedZapPaths: Set<String> = []

        func isLive(_ raw: String) -> Bool {
            let id = raw.lowercased()
            guard !id.isEmpty else { return false }
            if Self.isExcludedIdentifier(id) || owners.matchesIdentifier(id) { return true }
            let stem = id.hasPrefix("group.") ? String(id.dropFirst("group.".count)) : id
            let parts = stem.split(separator: ".")
            // An installed app also owns service, helper and shared-group domains
            // under its registered identifier, even when absent from the Apps table.
            let prefixes = parts.count >= 3 ? (3...parts.count).reversed().map { parts.prefix($0).joined(separator: ".") } : []
            for id in [id] + prefixes {
                if Task.isCancelled { return true }
                let registered = registrationCache[id] ?? (isBundleIDRegistered?(id) ?? isRegistered(id, paths: paths))
                registrationCache[id] = registered
                if registered { return true }
            }
            return false
        }

        func add(_ path: String, kind: LeftoverKind, identifier: String, reason: String, admin: Bool) {
            guard !Task.isCancelled, !paths.isExcludedData(path) else { return }
            guard paths.canInspect(path, recursively: true) else {
                report.skippedProtectedLocations = true
                return
            }
            let url = URL(fileURLWithPath: path)
            guard let info = LibraryScanPaths.metadata(path),
                TrashService.rejection(for: url, home: home, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil
            else { return }
            let canonical = CoreTree.canonicalPath(path)
            guard !paths.isExcludedData(canonical), candidates[canonical] == nil else { return }
            let identity = FileIdentity.capture(atPath: canonical)
            let isTrashable =
                identity != nil && identity?.isSymlink == false
                && Self.isTrashableOrphanPath(canonical, kind: kind, home: home, systemLibrary: systemLibrary)
            candidates[canonical] = Candidate(
                kind: kind,
                identifier: identifier,
                reasonKey: reason,
                requiresAdmin: admin,
                canTrash: isTrashable,
                info: info,
                identity: identity
            )
        }

        for (library, kinds, admin) in [(userLibrary, Self.userKinds, false), (systemLibrary, Array(Self.userKinds.prefix(3)), true)] {
            for (container, kind) in kinds {
                if Task.isCancelled { return report }
                let directory = ZapRuleCatalog.joinPath(library, container)
                guard paths.canInspect(directory) else {
                    report.skippedProtectedLocations = true
                    continue
                }
                for path in paths.children(of: directory, under: library) {
                    if Task.isCancelled { return report }
                    let stem = Self.stem((path as NSString).lastPathComponent)
                    guard Self.isIdentifier(stem), !isLive(stem), !owners.matchesNamedIdentifier(stem) else { continue }
                    add(path, kind: kind, identifier: stem.lowercased(), reason: "orphan.reason.bundleID", admin: admin)
                }
            }
        }

        for rule in zapCatalog.rules {
            if Task.isCancelled { return report }
            let live = isLive(rule.token) || owners.matchesName(rule.token)
                || rule.bundleIDs.contains(where: isLive)
                || rule.appNames.contains { owners.matchesName($0) || isLive(Self.appNameStem($0)) }
            for raw in rule.trash {
                if Task.isCancelled { return report }
                if !hasFullDiskAccess, raw.hasPrefix("~/") || raw.hasPrefix("/") {
                    let location: String
                    if raw.hasPrefix("~/") {
                        location = ZapRuleCatalog.joinPath(home, String(raw.dropFirst(2)))
                    } else if raw.hasPrefix("/Library/") {
                        location = ZapRuleCatalog.joinPath(systemLibrary, String(raw.dropFirst("/Library/".count)))
                    } else {
                        location = raw
                    }
                    if !paths.canInspect(location, recursively: true) {
                        report.skippedProtectedLocations = true
                        continue
                    }
                }
                for path in ZapRuleCatalog.expandedPaths(
                    for: raw, home: home, systemLibraryRoot: systemLibrary, selfBundle: selfBundle,
                    auditLogURL: auditLogURL, hasFullDiskAccess: hasFullDiskAccess
                ) {
                    if Task.isCancelled { return report }
                    if live {
                        installedZapPaths.insert(CoreTree.canonicalPath(path))
                        continue
                    }
                    // Reject shared vendor/product containers and items inside them.
                    let library = ProtectedLocations.isSameOrInside(path, userLibrary) ? userLibrary
                        : (ProtectedLocations.isSameOrInside(path, systemLibrary) ? systemLibrary : home)
                    let components = path.dropFirst(library.count).split(separator: "/")
                    guard !components.contains(where: {
                        let stem = Self.stem(String($0))
                        return isLive(stem) || owners.matchesContainer(stem) || owners.matchesNamedIdentifier(stem)
                    }) else { continue }
                    add(path, kind: .zapRule, identifier: rule.token.lowercased(), reason: "orphan.reason.zapRule",
                        admin: library == systemLibrary && library != userLibrary)
                }
            }
        }

        var selectedDirectories: Set<String> = []
        var keptEntries: [(path: String, candidate: Candidate)] = []
        for path in candidates.keys.sorted(by: { $0.count == $1.count ? $0 < $1 : $0.count < $1.count }) {
            if Task.isCancelled { break }
            guard let candidate = candidates[path],
                !installedZapPaths.contains(where: { ProtectedLocations.isSameOrInside(path, $0) || ProtectedLocations.isSameOrInside($0, path) })
            else { continue }
            var ancestor = (path as NSString).deletingLastPathComponent
            while ancestor != "/" && !selectedDirectories.contains(ancestor) {
                ancestor = (ancestor as NSString).deletingLastPathComponent
            }
            guard !selectedDirectories.contains(ancestor) else { continue }
            if candidate.info.st_mode & S_IFMT == S_IFDIR { selectedDirectories.insert(path) }
            keptEntries.append((path, candidate))
        }

        // Compute allocated disk sizes concurrently across deduplicated leftover entries.
        final class SizeTable: @unchecked Sendable {
            private let lock = NSLock()
            var values: [UInt64]
            init(count: Int) { values = [UInt64](repeating: 0, count: count) }
            func set(_ index: Int, _ bytes: UInt64) { lock.withLock { values[index] = bytes } }
        }
        let sizeTable = SizeTable(count: keptEntries.count)
        let entriesSnapshot = keptEntries
        LibraryScanPaths.parallelForEach(count: entriesSnapshot.count, minParallel: 8) { index in
            sizeTable.set(index, paths.allocatedSize(of: entriesSnapshot[index].path))
        }
        if Task.isCancelled { return report }

        for (index, entry) in keptEntries.enumerated() {
            let bytes = sizeTable.values[index]
            report.totalBytes &+= bytes
            report.items.append(OrphanItem(
                path: entry.path, name: (entry.path as NSString).lastPathComponent, identifier: entry.candidate.identifier,
                kind: entry.candidate.kind, sizeBytes: bytes,
                modifiedDate: Date(timeIntervalSince1970: Double(entry.candidate.info.st_mtimespec.tv_sec) + Double(entry.candidate.info.st_mtimespec.tv_nsec) / 1e9),
                reasonKey: entry.candidate.reasonKey, reasonDetail: entry.candidate.identifier,
                requiresAdmin: entry.candidate.requiresAdmin, canTrash: entry.candidate.canTrash,
                fileIdentity: entry.candidate.identity))
        }
        report.items.sort { $0.sizeBytes == $1.sizeBytes ? $0.path < $1.path : $0.sizeBytes > $1.sizeBytes }
        return report
    }

    private static func appNameStem(_ name: String) -> String {
        name.lowercased().hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    private static func stem(_ name: String) -> String {
        for suffix in [".plist", ".savedstate", ".binarycookies"] where name.lowercased().hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return name
    }

    static func isTesseraIdentifier(_ value: String) -> Bool {
        let id = value.lowercased()
        let stem = id.hasPrefix("group.") ? String(id.dropFirst("group.".count)) : id
        return stem == "com.b1mango.tessera" || stem.hasPrefix("com.b1mango.tessera.")
    }

    private static func isExcludedIdentifier(_ id: String) -> Bool {
        let stem = id.hasPrefix("group.") ? String(id.dropFirst("group.".count)) : id
        return isTesseraIdentifier(id) || stem == "com.docker.docker" || stem.hasPrefix("com.docker.docker.")
            || stem == "loginwindow" || stem == "pbs"
            || ["com.apple.", "org.apple.", "net.apple.", "apple.", "system.", "com.macromates.", "org.freedesktop.", "com.openssh."].contains {
                stem.hasPrefix($0)
            }
    }

    private struct Ownership {
        var bundleIDs: Set<String> = []
        var teamIDs: Set<String> = []
        var names: Set<String> = []
        var vendors: Set<String> = []
        var brewNames: Set<String> = []
        var products: [String: Set<String>] = [:]

        static func normalizedName(_ raw: String) -> String {
            let name = AppOrphanService.appNameStem(raw)
            return String(name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber })
        }

        mutating func add(bundleID: String, appNames: [String] = []) {
            let id = bundleID.lowercased()
            let normalized = appNames.map(Self.normalizedName).filter { !$0.isEmpty }
            names.formUnion(normalized)
            guard !id.isEmpty else { return }
            bundleIDs.insert(id)
            let parts = id.split(separator: ".")
            guard parts.count >= 3 else { return }
            let vendor = parts.prefix(2).joined(separator: ".")
            vendors.insert(Self.normalizedName(String(parts[1])))
            products[vendor, default: []].formUnion(normalized + [Self.normalizedName(String(parts[2]))])
        }

        func matchesIdentifier(_ raw: String) -> Bool {
            let id = raw.lowercased()
            let isSharedGroup = id.hasPrefix("group.")
            let stem = isSharedGroup ? String(id.dropFirst("group.".count)) : id
            for value in [id, stem] {
                let parts = value.split(separator: ".", omittingEmptySubsequences: false)
                if let first = parts.first, teamIDs.contains(String(first)) { return true }
                for count in parts.indices.map({ $0 + 1 }) where bundleIDs.contains(parts.prefix(count).joined(separator: ".")) {
                    return true
                }
                if parts.count >= 2 {
                    let vendor = parts.prefix(2).joined(separator: ".")
                    // Protect shared App Group domains (`group.com.vendor.*`) whenever
                    // any app from that vendor is installed or running.
                    if isSharedGroup, products[vendor] != nil { return true }
                    if parts.count >= 3, let vendorProducts = products[vendor],
                        vendorProducts.contains(Self.normalizedName(String(parts[2])))
                    {
                        return true
                    }
                }
            }
            return false
        }

        func matchesName(_ raw: String) -> Bool {
            let name = Self.normalizedName(raw)
            return names.contains(name) || brewNames.contains(name)
        }

        func matchesNamedIdentifier(_ raw: String) -> Bool {
            let stem = raw.lowercased().hasPrefix("group.") ? String(raw.dropFirst("group.".count)) : raw
            let parts = stem.split(separator: ".")
            guard parts.count >= 3 else { return false }
            return brewNames.contains(Self.normalizedName(String(parts[2])))
        }

        func matchesContainer(_ raw: String) -> Bool {
            let stem = raw.lowercased().hasPrefix("group.") ? String(raw.dropFirst("group.".count)) : raw
            let name = Self.normalizedName(stem)
            return vendors.contains(name) || products[stem.lowercased()] != nil
                || matchesName(stem)
                || names.contains(where: { $0.count >= 3 && name.hasPrefix($0) })
                || bundleIDs.contains(where: { $0.hasPrefix(stem.lowercased() + ".") })
        }
    }

    private func ownership(installedApps: [AppRecord], paths: LibraryScanPaths) -> Ownership {
        var owners = Ownership()
        for id in extraBundleIDs {
            if Task.isCancelled { return owners }
            owners.add(bundleID: id)
        }
        if let runningBundleIDsProvider {
            for id in runningBundleIDsProvider() {
                if Task.isCancelled { return owners }
                owners.add(bundleID: id)
            }
        } else {
            for app in NSWorkspace.shared.runningApplications {
                if Task.isCancelled { return owners }
                let names = [app.localizedName, app.bundleURL?.lastPathComponent].compactMap { $0 }
                owners.add(bundleID: app.bundleIdentifier ?? "", appNames: names)
            }
            for bundle in Self.runningProcessBundles() {
                if Task.isCancelled { return owners }
                let info = paths.bundleInfo(at: bundle)
                owners.add(bundleID: info?["CFBundleIdentifier"] as? String ?? "", appNames: [(bundle as NSString).lastPathComponent])
            }
        }
        // Collect embedded bundle IDs for installed apps & system apps concurrently.
        final class IDCollector: @unchecked Sendable {
            private let lock = NSLock()
            var ids: [(bundleID: String, appNames: [String])] = []
            func append(_ id: String, appNames: [String] = []) {
                lock.withLock { ids.append((id, appNames)) }
            }
        }
        @Sendable func collectEmbedded(in bundle: String, into collector: IDCollector) {
            guard paths.canInspect(bundle) else { return }
            let bundle = CoreTree.canonicalPath(bundle)
            for (relative, ext) in Self.embeddedRoots {
                if Task.isCancelled { return }
                let directory = ZapRuleCatalog.joinPath(bundle, relative)
                for item in paths.children(of: directory, under: bundle) where (item as NSString).pathExtension.lowercased() == ext {
                    if Task.isCancelled { return }
                    guard let info = paths.bundleInfo(at: item), let id = info["CFBundleIdentifier"] as? String else { continue }
                    collector.append(id)
                }
            }
        }
        let collector = IDCollector()
        for app in installedApps {
            if Task.isCancelled { return owners }
            owners.add(bundleID: app.bundleID, appNames: [app.name, app.url.lastPathComponent, app.caskToken ?? ""])
            if !app.teamID.isEmpty { owners.teamIDs.insert(app.teamID.lowercased()) }
        }
        let systemBundles: [String] = systemAppRoots.flatMap { rawRoot -> [String] in
            let root = LibraryScanPaths.standardized(rawRoot)
            return paths.children(of: root, under: root).filter { ($0 as NSString).pathExtension.lowercased() == "app" }
        }
        let appPaths = installedApps.map(\.path)
        LibraryScanPaths.parallelForEach(count: appPaths.count + systemBundles.count, minParallel: 8) { idx in
            if idx < appPaths.count {
                collectEmbedded(in: appPaths[idx], into: collector)
            } else {
                let item = systemBundles[idx - appPaths.count]
                guard let info = paths.bundleInfo(at: item), let id = info["CFBundleIdentifier"] as? String else { return }
                collector.append(id, appNames: [(item as NSString).lastPathComponent])
                collectEmbedded(in: item, into: collector)
            }
        }
        for entry in collector.ids {
            owners.add(bundleID: entry.bundleID, appNames: entry.appNames)
        }
        let readableCaskrooms = caskrooms.filter {
            let root = $0.standardizedFileURL.path
            return paths.canInspect(root, recursively: true) && paths.isUnredirected(root, under: root)
        }
        if !Task.isCancelled && !readableCaskrooms.isEmpty {
            let caskInfo = HomebrewCaskInfo(
                caskrooms: readableCaskrooms,
                canReadPath: { itemPath, rootPath in
                    paths.canInspect(itemPath) && paths.isUnredirected(itemPath, under: rootPath)
                },
                resolveTargetPaths: false
            )
            owners.brewNames.formUnion(caskInfo.appNames.map(Ownership.normalizedName))
        }
        for rawRoot in readableCaskrooms.map(\.path) + cellarRoots {
            let root = LibraryScanPaths.standardized(rawRoot)
            for item in paths.children(of: root, under: root) {
                if Task.isCancelled { return owners }
                guard let info = LibraryScanPaths.metadata(item), info.st_mode & S_IFMT == S_IFDIR else { continue }
                owners.brewNames.insert(Ownership.normalizedName((item as NSString).lastPathComponent))
            }
        }
        // Protect labels & associated bundle IDs of non-broken LaunchAgents / LaunchDaemons
        // so standalone CLI tools and background agents are never flagged as orphans.
        let launchdService = StartupItemsService(
            home: paths.home,
            systemLibraryRoot: LibraryScanPaths.standardized(systemLibraryRoot),
            selfBundle: selfBundle,
            auditLogURL: auditLogURL,
            hasFullDiskAccess: hasFullDiskAccess
        )
        for item in launchdService.scanLaunchdItems(installedApps: installedApps, paths: paths) where item.health != .broken {
            if Task.isCancelled { return owners }
            let fileStem = ((item.path as NSString).lastPathComponent as NSString).deletingPathExtension
            owners.add(bundleID: item.label)
            owners.add(bundleID: fileStem)
            for assoc in item.associatedBundleIDs {
                owners.add(bundleID: assoc)
            }
        }
        return owners
    }

    static func registeredApplicationURLs(for id: String) -> [URL] {
        NSWorkspace.shared.urlsForApplications(withBundleIdentifier: id)
    }

    private func isRegistered(_ id: String, paths: LibraryScanPaths) -> Bool {
        guard Self.isIdentifier(id) else { return false }
        func isInTrash(_ path: String) -> Bool {
            path.split(separator: "/").contains { [".trash", ".trashes"].contains($0.lowercased()) }
        }
        return registeredApplicationURLsProvider(id).contains { url in
            guard url.isFileURL, !isInTrash(url.standardizedFileURL.path) else { return false }
            // Preserve data when consent prevents verification of the registered URL.
            guard paths.canInspect(url.path) else { return true }
            return FileManager.default.fileExists(atPath: url.path) && !isInTrash(CoreTree.canonicalPath(url.path))
        }
    }

    static func runningProcessBundles(extensions: Set<String> = ["app"]) -> Set<String> {
        let estimated = proc_listallpids(nil, 0)
        guard estimated > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimated) + 128)
        let count = pids.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard count > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: 4096) // PROC_PIDPATHINFO_MAXSIZE
        var bundles: Set<String> = []
        for pid in pids.prefix(Int(count)) where pid > 0 {
            if Task.isCancelled { break }
            let length = buffer.withUnsafeMutableBufferPointer { proc_pidpath(pid, $0.baseAddress, UInt32($0.count)) }
            guard length > 0 else { continue }
            let executable = buffer.withUnsafeBufferPointer { pointer in
                pointer.baseAddress.map { String(cString: $0) } ?? ""
            }
            var current = (executable as NSString).deletingLastPathComponent
            while !current.isEmpty && current != "/" {
                if extensions.contains((current as NSString).pathExtension.lowercased()) { bundles.insert(current) }
                current = (current as NSString).deletingLastPathComponent
            }
        }
        return bundles
    }
}
