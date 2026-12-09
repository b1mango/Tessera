import AppKit
import Darwin
import Foundation
import SQLite3

enum TCCDatabaseScope: String, Sendable, CaseIterable, Identifiable {
    case user, system

    var id: String { rawValue }
}

enum TCCAuthState: String, Sendable, CaseIterable, Comparable {
    case allowed, limited, denied, unknown

    private var sortOrder: Int {
        switch self {
        case .allowed: 0
        case .limited: 1
        case .denied: 2
        case .unknown: 3
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.sortOrder < rhs.sortOrder }
}

enum TCCServiceCategory: String, Sendable, CaseIterable, Identifiable {
    case highRisk, hardware, files, personal, automation, other

    var id: String { rawValue }
}

struct TCCServiceDescriptor: Sendable, Hashable, Identifiable {
    let rawService: String
    let resetName: String?
    let titleKey: String
    let category: TCCServiceCategory
    let isHighRisk: Bool
    let settingsAnchor: String

    var id: String { rawService }
    var title: String {
        let localized = L10n.string(titleKey)
        if resetName != nil && localized != titleKey { return localized }
        let name = rawService.hasPrefix(Self.prefix) ? String(rawService.dropFirst(Self.prefix.count)) : rawService
        return name.isEmpty ? localized : name
    }
    var settingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?\(settingsAnchor)")!
    }

    var symbolName: String {
        switch resetName {
        case "SystemPolicyAllFiles": "externaldrive.badge.checkmark"
        case "Accessibility", "PostEvent": "accessibility"
        case "ScreenCapture": "rectangle.dashed.badge.record"
        case "ListenEvent": "keyboard"
        case "SystemPolicyAppBundles": "app.badge"
        case "DeveloperTool": "hammer"
        case "AppleEvents": "gearshape.2"
        case "Camera": "camera"
        case "Microphone": "mic"
        case "BluetoothAlways": "dot.radiowaves.left.and.right"
        case "SystemPolicyDesktopFolder", "SystemPolicyDocumentsFolder", "SystemPolicyDownloadsFolder",
            "SystemPolicyRemovableVolumes", "SystemPolicyNetworkVolumes", "SystemPolicySysAdminFiles":
            "folder"
        case "AddressBook": "person.crop.circle"
        case "Calendar": "calendar"
        case "Reminders": "checklist"
        case "Photos", "PhotosAdd": "photo"
        case "MediaLibrary": "music.note"
        default: "lock.shield"
        }
    }

    var plainSummary: String {
        if let resetName {
            let key = "tcc.summary.\(resetName)"
            let localized = L10n.string(key)
            if localized != key { return localized }
        }
        return L10n.string("tcc.summary.category.\(category.rawValue)")
    }

    private static let prefix = "kTCCService"
    private static let known: [String: TCCServiceDescriptor] = {
        let services: [(String, TCCServiceCategory, String)] = [
            ("SystemPolicyAllFiles", .highRisk, "Privacy_AllFiles"),
            ("Accessibility", .highRisk, "Privacy_Accessibility"),
            ("ScreenCapture", .highRisk, "Privacy_ScreenCapture"),
            ("ListenEvent", .highRisk, "Privacy_ListenEvent"),
            ("PostEvent", .highRisk, "Privacy_Accessibility"),
            ("SystemPolicyAppBundles", .highRisk, "Privacy_AppBundles"),
            ("DeveloperTool", .highRisk, "Privacy_DevTools"),
            ("AppleEvents", .automation, "Privacy_Automation"),
            ("Camera", .hardware, "Privacy_Camera"),
            ("Microphone", .hardware, "Privacy_Microphone"),
            ("BluetoothAlways", .hardware, "Privacy_Bluetooth"),
            ("SystemPolicyDesktopFolder", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyDocumentsFolder", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyDownloadsFolder", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyRemovableVolumes", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicyNetworkVolumes", .files, "Privacy_FilesAndFolders"),
            ("SystemPolicySysAdminFiles", .files, "Privacy_FilesAndFolders"),
            ("AddressBook", .personal, "Privacy_Contacts"),
            ("Calendar", .personal, "Privacy_Calendars"),
            ("Reminders", .personal, "Privacy_Reminders"),
            ("Photos", .personal, "Privacy_Photos"),
            ("PhotosAdd", .personal, "Privacy_Photos"),
            ("MediaLibrary", .personal, "Privacy_Media"),
        ]
        return Dictionary(uniqueKeysWithValues: services.map { name, category, anchor in
            let rawService = prefix + name
            return (rawService, TCCServiceDescriptor(
                rawService: rawService, resetName: name, titleKey: "tcc.service.\(name)",
                category: category, isHighRisk: category == .highRisk, settingsAnchor: anchor))
        })
    }()

    /// True for keyboard/mouse/event-tap control services where revoking an active
    /// utility can immediately interrupt input tools. Never auto-selected in batch revokes.
    var isInputControl: Bool {
        guard let resetName else { return false }
        return Self.blockedWholeServiceResets.contains(resetName)
    }

    /// Whole-service resets for HID / event-tap services (`Accessibility`, `ListenEvent`,
    /// `PostEvent`) simultaneously strip permissions from every active input helper on macOS
    /// and can wedge the global mouse/keyboard event stream until reboot. Never allow them.
    static let blockedWholeServiceResets: Set<String> = [
        "Accessibility", "ListenEvent", "PostEvent",
    ]

    static let allowedResetServices: Set<String> = Set(known.values.compactMap(\.resetName))

    static func forService(_ rawService: String) -> Self {
        known[rawService] ?? Self(
            rawService: rawService, resetName: nil, titleKey: "tcc.service.unknown",
            category: .other, isHighRisk: false, settingsAnchor: "Privacy")
    }
}

enum TCCClientStatus: String, Sendable, CaseIterable {
    case installed, orphan, unverified
}

struct TCCEntry: Sendable, Identifiable, Hashable {
    let id: String
    let scope: TCCDatabaseScope
    let rawService: String
    let descriptor: TCCServiceDescriptor
    let client: String
    let clientType: Int
    let authState: TCCAuthState
    let lastModified: Date?
    let indirectObject: String?
    let appName: String?
    let appPath: String?
    let appLastUsedDate: Date?
    let clientStatus: TCCClientStatus
    let isHighRiskDormant: Bool
    let isApple: Bool
    let isTessera: Bool

    var isOrphan: Bool { clientStatus == .orphan }
    var isUnverified: Bool { clientStatus == .unverified }

    var canResetClient: Bool {
        clientType == 0 && TCCAuditService.validBundleID(client)
            && clientStatus == .installed && !isApple && !isTessera && descriptor.resetName != nil
    }
}

struct TCCAuditReport: Sendable, Equatable {
    var entries: [TCCEntry] = []
    var requiresFullDiskAccess = false
    var userDatabaseError: String?
    var systemDatabaseError: String?
    var scannedAt = Date()
}

struct TCCAuditService: Sendable {
    var userDatabasePath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db").path
    var systemDatabasePath = "/Library/Application Support/com.apple.TCC/TCC.db"
    var hasFullDiskAccess: Bool
    var systemAppRoots = [
        "/System/Applications", "/System/Applications/Utilities", "/Applications/Utilities",
        "/System/Library/CoreServices", "/System/Library/CoreServices/Applications",
    ]
    var runningBundleIDsProvider: (@Sendable () -> Set<String>)?
    var isBundleIDRegistered: (@Sendable (String) -> Bool)?
    var registeredApplicationURLsProvider: @Sendable (String) -> [URL] = AppOrphanService.registeredApplicationURLs
    var mountedVolumeRootsProvider: @Sendable () -> Set<String>? = TCCAuditService.currentMountedVolumeRoots
    var dormantThresholdDays: Double = 30
    var now: @Sendable () -> Date = Date.init

    func scan(installedApps: [AppRecord]) -> TCCAuditReport {
        let scannedAt = now()
        let empty = TCCAuditReport(scannedAt: scannedAt)
        guard hasFullDiskAccess else {
            return TCCAuditReport(requiresFullDiskAccess: true, scannedAt: scannedAt)
        }
        var report = empty
        var rows: [(TCCDatabaseScope, Row)] = []
        for (scope, path) in [(TCCDatabaseScope.user, userDatabasePath), (.system, systemDatabasePath)] {
            guard !Task.isCancelled else { return empty }
            do {
                rows += try Self.readDatabase(at: path).map { (scope, $0) }
            } catch DatabaseError.notFound where scope == .user {
                continue
            } catch {
                if Task.isCancelled { return empty }
                let message = error.localizedDescription
                switch scope {
                case .user: report.userDatabaseError = message
                case .system: report.systemDatabaseError = message
                }
            }
        }
        guard !Task.isCancelled else { return empty }
        guard !rows.isEmpty else { return report }

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = LibraryScanPaths(home: home, hasFullDiskAccess: hasFullDiskAccess)
        let registrationPaths = LibraryScanPaths(home: home, hasFullDiskAccess: false)
        let mountedRoots = mountedVolumeRootsProvider()
        let apps = appIndex(installedApps: installedApps, paths: paths)
        guard !Task.isCancelled else { return empty }
        let running = Set((runningBundleIDsProvider?() ?? Self.runningBundleIDs(paths: paths)).map { $0.lowercased() })
        let cutoff = scannedAt.addingTimeInterval(-dormantThresholdDays * 86_400)
        var registrations: [String: TCCClientStatus] = [:]
        var occurrences: [String: Int] = [:]
        for (scope, row) in rows {
            guard !Task.isCancelled else { return empty }
            let descriptor = TCCServiceDescriptor.forService(row.service)
            let key = row.client.lowercased()
            let app = switch row.clientType {
            case 0: apps.byID[key]
            case 1: apps.owner(ofExecutable: row.client, paths: paths)
            default: Optional<AppMatch>.none
            }
            let isApple = Self.isAppleClient(row.client, appIsApple: app?.installed?.isApple == true)
                || Self.isAppleClient(app?.bundleID ?? "", appIsApple: false)
            let isTessera = Self.isTesseraClient(row.client) || Self.isTesseraClient(app?.bundleID ?? "")
            let isRunning =
                running.contains(key)
                || (app.map { running.contains($0.bundleID.lowercased()) } ?? false)
            let clientStatus: TCCClientStatus
            switch row.clientType {
            case 0:
                if isApple || isTessera || app != nil || isRunning {
                    clientStatus = .installed
                } else if let cached = registrations[key] {
                    clientStatus = cached
                } else {
                    let status = registrationStatus(
                        row.client, paths: registrationPaths, home: home, mountedRoots: mountedRoots)
                    registrations[key] = status
                    clientStatus = status
                }
            case 1:
                if isApple || isTessera {
                    // Never classify Apple/system or Tessera binaries as orphans (even if relocated).
                    clientStatus =
                        Self.pathStatus(row.client, paths: paths, mountedRoots: mountedRoots) == .installed
                        ? .installed : .unverified
                } else {
                    clientStatus = Self.pathStatus(row.client, paths: paths, mountedRoots: mountedRoots)
                }
            default:
                // Unknown client types cannot be reliably verified or reset by bundle ID.
                clientStatus = .unverified
            }
            // Only flag as high-risk dormant when we have an explicit Spotlight lastUsedDate
            // older than the cutoff AND the app is NOT currently running.
            let dormant: Bool = {
                guard descriptor.isHighRisk,
                    row.authState == .allowed,
                    clientStatus == .installed,
                    !isApple,
                    !isTessera,
                    !isRunning,
                    let lastUsed = app?.installed?.lastUsedDate
                else { return false }
                return lastUsed < cutoff
            }()
            // Scope and indirect target distinguish independent Apple Events grants.
            // Length-prefix fields keep delimiters in clients/targets from colliding.
            let identity = [scope.rawValue, row.service, row.client, String(row.clientType), row.indirectObject ?? ""]
                .map { "\($0.utf8.count):\($0)" }.joined()
            let occurrence = occurrences[identity, default: 0]
            occurrences[identity] = occurrence + 1
            report.entries.append(TCCEntry(
                id: "\(identity):\(occurrence)", scope: scope, rawService: row.service, descriptor: descriptor,
                client: row.client, clientType: row.clientType, authState: row.authState,
                lastModified: row.lastModified, indirectObject: row.indirectObject, appName: app?.name,
                appPath: app?.path, appLastUsedDate: app?.installed?.lastUsedDate,
                clientStatus: clientStatus, isHighRiskDormant: dormant, isApple: isApple, isTessera: isTessera))
        }
        guard !Task.isCancelled else { return empty }
        let titles = Dictionary(
            Set(report.entries.map(\.descriptor)).map { ($0.rawService, $0.title) }, uniquingKeysWith: { first, _ in first })
        report.entries.sort { lhs, rhs in
            if lhs.isHighRiskDormant != rhs.isHighRiskDormant { return lhs.isHighRiskDormant }
            if lhs.isOrphan != rhs.isOrphan { return lhs.isOrphan }
            if lhs.authState != rhs.authState { return lhs.authState < rhs.authState }
            let serviceOrder = (titles[lhs.rawService] ?? "").localizedStandardCompare(titles[rhs.rawService] ?? "")
            if serviceOrder != .orderedSame { return serviceOrder == .orderedAscending }
            let clientOrder = (lhs.appName ?? lhs.client).localizedStandardCompare(rhs.appName ?? rhs.client)
            if clientOrder != .orderedSame { return clientOrder == .orderedAscending }
            return lhs.id < rhs.id
        }
        return Task.isCancelled ? empty : report
    }

    @MainActor
    static func openPrivacySettings(for descriptor: TCCServiceDescriptor) {
        NSWorkspace.shared.open(descriptor.settingsURL)
    }

    static func validBundleID(_ value: String) -> Bool {
        guard !value.isEmpty, !value.hasPrefix("-"),
            value.wholeMatch(of: #/[A-Za-z0-9._-]+/#) != nil
        else { return false }
        let segments = value.split(separator: ".", omittingEmptySubsequences: false)
        return segments.count >= 2 && segments.allSatisfy { !$0.isEmpty }
    }

    static func isAppleClient(_ client: String, appIsApple: Bool) -> Bool {
        if appIsApple { return true }
        if client.hasPrefix("/") {
            return ProtectedLocations.isSameOrInside(client, "/System")
                || ProtectedLocations.isSameOrInside(client, "/usr")
                || ProtectedLocations.isSameOrInside(client, "/bin")
                || ProtectedLocations.isSameOrInside(client, "/sbin")
                || ProtectedLocations.isSameOrInside(client, "/Library/Apple")
        }
        let id = client.lowercased()
        let stem = id.hasPrefix("group.") ? String(id.dropFirst("group.".count)) : id
        return ["com.apple", "org.apple", "net.apple", "apple"].contains { stem == $0 || stem.hasPrefix($0 + ".") }
    }

    static func isTesseraClient(_ client: String) -> Bool {
        AppOrphanService.isTesseraIdentifier(client)
    }

    private struct AppMatch {
        let bundleID: String
        let name: String
        let path: String
        let installed: AppRecord?
    }

    private struct AppIndex {
        var byID: [String: AppMatch] = [:]
        var byPath: [String: AppMatch] = [:]

        mutating func add(_ app: AppMatch) {
            let key = app.bundleID.lowercased()
            if !key.isEmpty && byID[key] == nil { byID[key] = app }
            byPath[app.path] = app
        }

        func owner(ofExecutable path: String, paths: LibraryScanPaths) -> AppMatch? {
            guard paths.canInspect(path) else { return nil }
            var directory = (CoreTree.canonicalPath(path) as NSString).deletingLastPathComponent
            while directory != "/" && !directory.isEmpty {
                if let owner = byPath[directory] { return owner }
                directory = (directory as NSString).deletingLastPathComponent
            }
            return nil
        }
    }

    private func appIndex(installedApps: [AppRecord], paths: LibraryScanPaths) -> AppIndex {
        var index = AppIndex()
        func addEmbedded(in root: String, owner: AppMatch) {
            var pending = [root]
            while !Task.isCancelled, let bundle = pending.popLast() {
                for (relative, ext) in AppOrphanService.embeddedRoots {
                    let directory = ZapRuleCatalog.joinPath(bundle, relative)
                    for child in paths.children(of: directory, under: bundle)
                    where (child as NSString).pathExtension.lowercased() == ext {
                        if Task.isCancelled { return }
                        guard let id = paths.bundleInfo(at: child)?["CFBundleIdentifier"] as? String else { continue }
                        index.add(AppMatch(bundleID: id, name: owner.name, path: child, installed: owner.installed))
                        pending.append(child)
                    }
                }
            }
        }
        // Prefer a direct bundle match and the most recent use among duplicate installs.
        let sortedApps = installedApps.sorted { lhs, rhs in
            if lhs.isApple != rhs.isApple { return lhs.isApple }
            let lhsDate = lhs.lastUsedDate ?? .distantPast
            let rhsDate = rhs.lastUsedDate ?? .distantPast
            return lhsDate == rhsDate ? lhs.path < rhs.path : lhsDate > rhsDate
        }
        var installed: [AppMatch] = []
        for app in sortedApps {
            if Task.isCancelled { return index }
            let path = paths.canInspect(app.path) ? CoreTree.canonicalPath(app.path) : app.path
            let match = AppMatch(bundleID: app.bundleID, name: app.name, path: path, installed: app)
            index.add(match)
            installed.append(match)
        }
        for app in installed { addEmbedded(in: app.path, owner: app) }
        for root in systemAppRoots {
            if Task.isCancelled { return index }
            for child in paths.children(of: root, under: root) where (child as NSString).pathExtension.lowercased() == "app" {
                if Task.isCancelled { return index }
                guard let bundleID = paths.bundleInfo(at: child)?["CFBundleIdentifier"] as? String else { continue }
                let app = AppMatch(bundleID: bundleID, name: URL(fileURLWithPath: child).deletingPathExtension().lastPathComponent,
                                   path: child, installed: nil)
                index.add(app)
                addEmbedded(in: child, owner: app)
            }
        }
        return index
    }

    private static func runningBundleIDs(paths: LibraryScanPaths) -> Set<String> {
        var ids = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
        let extensions = Set(AppOrphanService.embeddedRoots.map { $0.1 })
        for bundle in AppOrphanService.runningProcessBundles(extensions: extensions) {
            if Task.isCancelled { break }
            if let id = paths.bundleInfo(at: bundle)?["CFBundleIdentifier"] as? String { ids.insert(id) }
        }
        return ids
    }

    private func registrationStatus(
        _ bundleID: String,
        paths: LibraryScanPaths,
        home: String,
        mountedRoots: Set<String>?
    ) -> TCCClientStatus {
        guard Self.validBundleID(bundleID) else { return .unverified }
        if let isBundleIDRegistered { return isBundleIDRegistered(bundleID) ? .installed : .orphan }
        var sawUnverified = false
        for url in registeredApplicationURLsProvider(bundleID) {
            if Task.isCancelled { return .unverified }
            guard url.isFileURL else { continue }
            let stdPath = LibraryScanPaths.standardized(url.path)
            // Enforce lexical/FDA policy BEFORE checking Trash or probing any volume path.
            guard paths.canInspect(stdPath) else {
                sawUnverified = true
                continue
            }
            if Self.isOnUnmountedVolume(stdPath, mountedRoots: mountedRoots) {
                sawUnverified = true
                continue
            }
            if Self.isConfirmedSystemTrash(stdPath, home: home, mountedRoots: mountedRoots, scanPaths: paths) { continue }
            guard let canonical = CoreTree.strictCanonicalPath(stdPath) else {
                if case .absent = FileIdentity.probe(atPath: stdPath) { continue }
                sawUnverified = true
                continue
            }
            guard paths.canInspect(canonical) else {
                sawUnverified = true
                continue
            }
            if Self.isConfirmedSystemTrash(canonical, home: home, mountedRoots: mountedRoots, scanPaths: paths) {
                continue
            }
            switch Self.pathStatus(stdPath, paths: paths, mountedRoots: mountedRoots) {
            case .installed: return .installed
            case .unverified: sawUnverified = true
            case .orphan: continue
            }
        }
        return sawUnverified ? .unverified : .orphan
    }

    /// Queries the live kernel mount table via `getfsstat` and returns standardized
    /// mount point roots preserving original case (e.g. `"/"`, `"/Volumes/External"`).
    /// Returns `nil` if the mount table cannot be read (callers must fail closed).
    static func currentMountedVolumeRoots() -> Set<String>? {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return nil }
        var buffers = Array<Darwin.statfs>(repeating: Darwin.statfs(), count: Int(count) + 8)
        let byteSize = Int32(buffers.count * MemoryLayout<Darwin.statfs>.stride)
        let actual = buffers.withUnsafeMutableBufferPointer { ptr in
            getfsstat(ptr.baseAddress, byteSize, MNT_NOWAIT)
        }
        guard actual > 0 else { return nil }
        var roots = Set<String>()
        roots.reserveCapacity(Int(actual))
        for index in 0..<Int(actual) {
            var mnt = buffers[index].f_mntonname
            let path = withUnsafePointer(to: &mnt) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                    String(cString: $0)
                }
            }
            roots.insert(LibraryScanPaths.standardized(path))
        }
        return roots
    }

    /// Returns true ONLY when `candidatePath` lexically lies under `trashRoot`,
    /// `trashRoot` is a verified symlink-free directory opened with `openNoFollow`,
    /// every relative component below the pinned `rootFD` has no symlinks (using
    /// relative `openat`/`fstatat` on `rootFD`), and `trashRoot` still resolves
    /// to the exact same `(dev, ino)` right before granting exemption.
    private static func isInsideVerifiedRealDirectory(
        _ stdCandidate: String,
        root trashRoot: String,
        scanPaths: LibraryScanPaths?
    ) -> Bool {
        let stdRoot = LibraryScanPaths.standardized(trashRoot)
        let prefix = stdRoot == "/" ? "/" : stdRoot + "/"
        // Pure lexical pre-filter BEFORE any filesystem probe: never touch unrelated roots/volumes.
        let relative: String
        if stdCandidate.hasPrefix(prefix) {
            relative = String(stdCandidate.dropFirst(prefix.count))
        } else if let canonRoot = CoreTree.strictCanonicalPath(stdRoot) {
            let canonPrefix = canonRoot == "/" ? "/" : canonRoot + "/"
            guard stdCandidate.hasPrefix(canonPrefix) else { return false }
            relative = String(stdCandidate.dropFirst(canonPrefix.count))
        } else {
            return false
        }
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !components.isEmpty,
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return false }

        // Respect FDA/protected-location policy on the actual Trash root we are about to open.
        if let scanPaths, !scanPaths.canInspect(stdRoot) {
            return false
        }

        let rootFD = SystemStatusService.openNoFollow(path: stdRoot, expectDirectory: true)
        guard rootFD >= 0 else { return false }
        defer { close(rootFD) }

        var initialRootStat = stat()
        guard fstat(rootFD, &initialRootStat) == 0,
            (initialRootStat.st_mode & S_IFMT) == S_IFDIR
        else { return false }

        // Walk relative components strictly through the pinned `rootFD` with `O_NOFOLLOW`.
        var currentFD = rootFD
        var ownedFD: Int32 = -1
        defer { if ownedFD >= 0 { close(ownedFD) } }

        for (index, rawComponent) in components.enumerated() {
            let component = String(rawComponent)
            let isLast = (index == components.count - 1)
            var st = stat()
            if fstatat(currentFD, component, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                // Only a clean `ENOENT` means no symlink redirect exists along the remaining tail.
                if errno == ENOENT { break }
                return false
            }
            let type = st.st_mode & S_IFMT
            if type == S_IFLNK { return false }
            if !isLast {
                guard type == S_IFDIR else { return false }
                let nextFD = openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard nextFD >= 0 else { return false }
                if ownedFD >= 0 { close(ownedFD) }
                ownedFD = nextFD
                currentFD = nextFD
            }
        }

        // Re-verify that `stdRoot` STILL resolves to the exact same `(dev, ino)` before granting exemption.
        let verifyFD = SystemStatusService.openNoFollow(path: stdRoot, expectDirectory: true)
        guard verifyFD >= 0 else { return false }
        defer { close(verifyFD) }
        var finalRootStat = stat()
        guard fstat(verifyFD, &finalRootStat) == 0,
            (finalRootStat.st_mode & S_IFMT) == S_IFDIR,
            finalRootStat.st_dev == initialRootStat.st_dev,
            finalRootStat.st_ino == initialRootStat.st_ino
        else { return false }

        return true
    }

    /// True ONLY when `path` resides strictly inside a verified real macOS system Trash
    /// (`~/.Trash` or `<verified-mounted-root>/.Trashes`) with no symlink redirection.
    /// Pre-filters candidates by path components BEFORE probing any volume so unrelated
    /// external/network volumes are never touched.
    static func isConfirmedSystemTrash(
        _ path: String,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path,
        mountedRoots: Set<String>? = currentMountedVolumeRoots(),
        scanPaths: LibraryScanPaths? = nil
    ) -> Bool {
        let stdPath = LibraryScanPaths.standardized(path)
        let components = stdPath.split(separator: "/")
        let hasTrashSegment = components.contains { $0 == ".Trash" || $0 == ".Trashes" }
        guard hasTrashSegment else { return false }

        let stdHome = LibraryScanPaths.standardized(home)
        let userTrash = ZapRuleCatalog.joinPath(stdHome, ".Trash")
        if stdPath.hasPrefix(userTrash + "/")
            && isInsideVerifiedRealDirectory(stdPath, root: userTrash, scanPaths: scanPaths)
        {
            return true
        }
        guard let mountedRoots else { return false }
        for root in mountedRoots {
            let volTrashes = ZapRuleCatalog.joinPath(root, ".Trashes")
            let prefix = volTrashes + "/"
            guard stdPath.hasPrefix(prefix) else { continue }
            if isInsideVerifiedRealDirectory(stdPath, root: volTrashes, scanPaths: scanPaths) {
                return true
            }
        }
        return false
    }

    /// Verifies `/Volumes/<name>` against the live kernel mount table (preserving
    /// original case and matching by real `(dev, ino)` identity on case-insensitive
    /// volumes) instead of trusting an empty leftover mount directory. Returns `true`
    /// (fail-closed) when the mount table is unavailable or the volume is not mounted.
    static func isOnUnmountedVolume(
        _ path: String,
        mountedRoots: Set<String>? = currentMountedVolumeRoots()
    ) -> Bool {
        let std = LibraryScanPaths.standardized(path)
        let parts = std.split(separator: "/")
        guard parts.count >= 2, parts[0].lowercased() == "volumes" else { return false }
        guard let mountedRoots else { return true }
        let volumeName = String(parts[1])
        let exactMountRoot = "/\(parts[0])/\(volumeName)"
        if mountedRoots.contains(exactMountRoot) { return false }
        // Startup disk alias `/Volumes/<StartupDisk> -> /` is a symlink to `/` rather than a separate mount entry.
        if mountedRoots.contains("/") {
            var linkStat = stat()
            if lstat(exactMountRoot, &linkStat) == 0,
                (linkStat.st_mode & S_IFMT) == S_IFLNK,
                let target = try? FileManager.default.destinationOfSymbolicLink(atPath: exactMountRoot),
                LibraryScanPaths.standardized(target) == "/"
            {
                return false
            }
        }
        // On case-insensitive volumes, only accept a differently-cased spelling if
        // its physical `(dev, ino)` matches a real mounted root in `mountedRoots`.
        var candidateStat = stat()
        if lstat(exactMountRoot, &candidateStat) == 0, (candidateStat.st_mode & S_IFMT) == S_IFDIR {
            for mounted in mountedRoots where mounted.caseInsensitiveCompare(exactMountRoot) == .orderedSame {
                var mountedStat = stat()
                if stat(mounted, &mountedStat) == 0,
                    mountedStat.st_dev == candidateStat.st_dev,
                    mountedStat.st_ino == candidateStat.st_ino
                {
                    return false
                }
            }
        }
        return true
    }

    private static func pathStatus(
        _ path: String,
        paths: LibraryScanPaths,
        mountedRoots: Set<String>?
    ) -> TCCClientStatus {
        guard path.hasPrefix("/") else { return .unverified }
        let std = LibraryScanPaths.standardized(path)
        // Lexical/FDA policy check MUST precede any volume or filesystem probe.
        guard paths.canInspect(std) else { return .unverified }
        if isOnUnmountedVolume(std, mountedRoots: mountedRoots) { return .unverified }
        var info = stat()
        if stat(std, &info) == 0 { return .installed }
        let err = errno
        return (err == ENOENT || err == ENOTDIR) ? .orphan : .unverified
    }

    private struct Row {
        let service: String
        let client: String
        let clientType: Int
        let authState: TCCAuthState
        let lastModified: Date?
        let indirectObject: String?
    }

    private enum DatabaseError: LocalizedError {
        case notFound, invalidFile, unsupportedSchema, concurrentModification, sqlite(Int32)

        var errorDescription: String? {
            switch self {
            case .notFound, .invalidFile: L10n.string("tcc.error.databaseFile")
            case .unsupportedSchema: L10n.string("tcc.error.databaseSchema")
            case .concurrentModification: L10n.string("tcc.error.databaseBusy")
            case .sqlite(let code): L10n.format("tcc.error.databaseRead", Int(code))
            }
        }
    }

    private struct FileFingerprint: Equatable {
        var dev: dev_t
        var ino: ino_t
        var size: off_t
        var mtimeSec: Int
        var mtimeNsec: Int
        var ctimeSec: Int
        var ctimeNsec: Int

        init(_ st: stat) {
            dev = st.st_dev
            ino = st.st_ino
            size = st.st_size
            mtimeSec = st.st_mtimespec.tv_sec
            mtimeNsec = st.st_mtimespec.tv_nsec
            ctimeSec = st.st_ctimespec.tv_sec
            ctimeNsec = st.st_ctimespec.tv_nsec
        }
    }

    private enum SidecarState {
        case absent
        case regular(FileFingerprint)
        case invalid
    }

    private static let maxSnapshotBytes = 256 * 1024 * 1024

    /// Walks `path`'s parent directory strictly component-by-component with `O_NOFOLLOW`,
    /// rejecting any symbolic link in any ancestor directory and pinning the parent FD.
    private static func openPinnedParentNoFollow(forFilePath path: String) throws -> (dirFD: Int32, fileName: String) {
        guard path.hasPrefix("/"), !path.utf8.contains(0), !path.hasSuffix("/") else {
            throw DatabaseError.invalidFile
        }
        let rawParts = path.split(separator: "/", omittingEmptySubsequences: false)
        var components: [String] = []
        for part in rawParts {
            if part.isEmpty { continue }
            if part == "." || part == ".." { throw DatabaseError.invalidFile }
            components.append(String(part))
        }
        guard let fileName = components.last, !fileName.isEmpty else {
            throw DatabaseError.invalidFile
        }
        var dirFD = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard dirFD >= 0 else { throw DatabaseError.invalidFile }
        for component in components.dropLast() {
            let nextFD = openat(dirFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard nextFD >= 0 else {
                let error: DatabaseError = errno == ENOENT ? .notFound : .invalidFile
                close(dirFD)
                throw error
            }
            close(dirFD)
            dirFD = nextFD
        }
        return (dirFD, fileName)
    }

    /// Strict `fstatat(AT_SYMLINK_NOFOLLOW)` inside a pinned directory FD.
    /// ONLY an explicit `ENOENT` is treated as `.absent`; symlinks, non-regular
    /// files, and every other `errno` fail closed as `.invalid`.
    private static func statRegularAt(dirFD: Int32, name: String) -> SidecarState {
        var info = stat()
        if fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            return errno == ENOENT ? .absent : .invalid
        }
        guard (info.st_mode & S_IFMT) == S_IFREG else { return .invalid }
        return .regular(FileFingerprint(info))
    }

    /// Reads a regular non-symlink file inside `dirFD` strictly into memory via
    /// `openat(O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)` (so FIFOs never
    /// block before `fstat` rejects them) and returns its before/after `fstat`.
    private static func readRegularFileInMemory(
        dirFD: Int32,
        name: String,
        maxBytes: Int = maxSnapshotBytes
    ) throws -> (bytes: [UInt8], before: FileFingerprint, after: FileFingerprint) {
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw errno == ENOENT ? DatabaseError.notFound : DatabaseError.invalidFile }
        defer { close(fd) }
        var beforeStat = stat()
        guard fstat(fd, &beforeStat) == 0, (beforeStat.st_mode & S_IFMT) == S_IFREG else {
            throw DatabaseError.invalidFile
        }
        guard beforeStat.st_size >= 0, beforeStat.st_size <= off_t(maxBytes) else {
            throw DatabaseError.invalidFile
        }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(beforeStat.st_size))
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            try Task.checkCancellation()
            let n = chunk.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                if errno == EINTR { continue }
                throw DatabaseError.sqlite(SQLITE_IOERR)
            }
            if n == 0 { break }
            guard bytes.count + n <= maxBytes else { throw DatabaseError.invalidFile }
            bytes.append(contentsOf: chunk[0..<n])
        }
        var afterStat = stat()
        guard fstat(fd, &afterStat) == 0 else { throw DatabaseError.sqlite(SQLITE_IOERR) }
        return (bytes, FileFingerprint(beforeStat), FileFingerprint(afterStat))
    }

    /// Reads a TCC database strictly into memory WITHOUT ever writing to the source
    /// directory OR staging any plaintext file on disk:
    /// 1. Pins the parent directory via component-by-component `openat(O_NOFOLLOW)`.
    /// 2. Reads `TCC.db` (and `TCC.db-wal` if present) strictly into memory via `openat`.
    /// 3. Brackets the final sidecar checks (`-journal`, `-wal`, strict `ENOENT`-only)
    ///    with a final DB fingerprint check so rollback races are rejected fail-closed.
    /// 4. Applies verified committed WAL frames strictly in memory and queries via
    ///    `sqlite3_deserialize(..., SQLITE_DESERIALIZE_READONLY)`.
    private static func readDatabase(at path: String) throws -> [Row] {
        try Task.checkCancellation()
        let (dirFD, fileName) = try openPinnedParentNoFollow(forFilePath: path)
        defer { close(dirFD) }

        let walName = fileName + "-wal"
        let journalName = fileName + "-journal"

        var capturedDB: [UInt8] = []
        var capturedWAL: [UInt8]?
        var observedMainDB = false
        var stable = false

        for _ in 0..<3 {
            try Task.checkCancellation()

            // Pre-check rollback journal: reject symlinks/errors, retry on active journal.
            switch statRegularAt(dirFD: dirFD, name: journalName) {
            case .invalid:
                throw DatabaseError.invalidFile
            case .regular(let j) where j.size > 0:
                continue
            case .absent, .regular:
                break
            }

            let dbRead: (bytes: [UInt8], before: FileFingerprint, after: FileFingerprint)
            do {
                dbRead = try readRegularFileInMemory(dirFD: dirFD, name: fileName)
                observedMainDB = true
            } catch DatabaseError.notFound where observedMainDB {
                throw DatabaseError.concurrentModification
            }
            var walRead: (bytes: [UInt8], before: FileFingerprint, after: FileFingerprint)?
            switch statRegularAt(dirFD: dirFD, name: walName) {
            case .invalid:
                throw DatabaseError.invalidFile
            case .absent:
                walRead = nil
            case .regular:
                do {
                    walRead = try readRegularFileInMemory(dirFD: dirFD, name: walName)
                } catch DatabaseError.notFound {
                    // WAL may have been checkpointed and unlinked mid-copy; retry cleanly if absent.
                    if case .absent = statRegularAt(dirFD: dirFD, name: walName) { continue }
                    throw DatabaseError.invalidFile
                }
            }

            // Post-read consistency check: inspect sidecars first (strict ENOENT-only),
            // then wrap with the final DB fingerprint check so any rollback between
            // DB read and journal check changes the DB fingerprint and is rejected.
            let journalQuiet: Bool
            switch statRegularAt(dirFD: dirFD, name: journalName) {
            case .invalid:
                throw DatabaseError.invalidFile
            case .absent:
                journalQuiet = true
            case .regular(let j):
                journalQuiet = (j.size == 0)
            }

            let walStable: Bool
            switch statRegularAt(dirFD: dirFD, name: walName) {
            case .invalid:
                throw DatabaseError.invalidFile
            case .absent:
                walStable = (walRead == nil)
            case .regular(let postWAL):
                if let walRead {
                    walStable = (walRead.before == walRead.after && postWAL == walRead.before)
                } else {
                    walStable = false
                }
            }

            let dbStable: Bool
            switch statRegularAt(dirFD: dirFD, name: fileName) {
            case .absent:
                continue
            case .invalid:
                throw DatabaseError.invalidFile
            case .regular(let postDB):
                dbStable = (dbRead.before == dbRead.after && postDB == dbRead.before)
            }

            if journalQuiet && walStable && dbStable {
                capturedDB = dbRead.bytes
                capturedWAL = walRead?.bytes
                stable = true
                break
            }
        }
        guard stable else { throw DatabaseError.concurrentModification }

        var image = try applyCommittedWAL(dbBytes: capturedDB, walBytes: capturedWAL)
        defer {
            image.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
            capturedDB.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
            capturedWAL?.withUnsafeMutableBytes { raw in
                if let base = raw.baseAddress, raw.count > 0 {
                    _ = memset_s(base, raw.count, 0, raw.count)
                }
            }
        }
        return try readInMemoryDatabase(image: image)
    }

    private static func readBE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        (UInt32(bytes[offset]) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])
    }

    private static func walChecksum(
        _ bytes: [UInt8],
        range: Range<Int>,
        bigEndian: Bool,
        initial: (UInt32, UInt32)
    ) -> (UInt32, UInt32) {
        var s0 = initial.0
        var s1 = initial.1
        var i = range.lowerBound
        while i + 8 <= range.upperBound {
            let x0: UInt32
            let x1: UInt32
            if bigEndian {
                x0 = readBE32(bytes, at: i)
                x1 = readBE32(bytes, at: i + 4)
            } else {
                x0 = UInt32(bytes[i])
                    | (UInt32(bytes[i + 1]) << 8)
                    | (UInt32(bytes[i + 2]) << 16)
                    | (UInt32(bytes[i + 3]) << 24)
                x1 = UInt32(bytes[i + 4])
                    | (UInt32(bytes[i + 5]) << 8)
                    | (UInt32(bytes[i + 6]) << 16)
                    | (UInt32(bytes[i + 7]) << 24)
            }
            s0 = s0 &+ x0 &+ s1
            s1 = s1 &+ x1 &+ s0
            i += 8
        }
        return (s0, s1)
    }

    /// Merges all salt- and checksum-verified committed SQLite WAL transactions
    /// onto an in-memory database image, discarding any uncommitted trailing frames.
    private static func applyCommittedWAL(dbBytes: [UInt8], walBytes: [UInt8]?) throws -> [UInt8] {
        let sqliteMagic: [UInt8] = Array("SQLite format 3\0".utf8)
        guard dbBytes.count >= 100, Array(dbBytes[0..<16]) == sqliteMagic else {
            throw DatabaseError.invalidFile
        }
        let rawPageSize = (Int(dbBytes[16]) << 8) | Int(dbBytes[17])
        let pageSize = rawPageSize == 1 ? 65_536 : rawPageSize
        guard pageSize >= 512, pageSize <= 65_536, (pageSize & (pageSize - 1)) == 0 else {
            throw DatabaseError.invalidFile
        }

        var image = dbBytes
        if let walBytes, !walBytes.isEmpty {
            guard walBytes.count >= 32 else { throw DatabaseError.invalidFile }
            let magic = readBE32(walBytes, at: 0)
            let bigEndian: Bool
            switch magic {
            case 0x377f_0682: bigEndian = false
            case 0x377f_0683: bigEndian = true
            default: throw DatabaseError.invalidFile
            }
            let formatVersion = readBE32(walBytes, at: 4)
            let walPageSize = Int(readBE32(walBytes, at: 8))
            guard formatVersion == 3_007_000, walPageSize == pageSize else {
                throw DatabaseError.invalidFile
            }
            let walSalt1 = readBE32(walBytes, at: 16)
            let walSalt2 = readBE32(walBytes, at: 20)
            let expectedHeaderSum1 = readBE32(walBytes, at: 24)
            let expectedHeaderSum2 = readBE32(walBytes, at: 28)
            var runningSum = walChecksum(walBytes, range: 0..<24, bigEndian: bigEndian, initial: (0, 0))
            guard runningSum.0 == expectedHeaderSum1 && runningSum.1 == expectedHeaderSum2 else {
                throw DatabaseError.invalidFile
            }

            let frameStride = 24 + pageSize
            var offset = 32
            var pendingPages: [UInt32: Range<Int>] = [:]

            while offset + frameStride <= walBytes.count {
                try Task.checkCancellation()
                let pageNumber = readBE32(walBytes, at: offset)
                let dbSizeInPages = readBE32(walBytes, at: offset + 4)
                let frameSalt1 = readBE32(walBytes, at: offset + 8)
                let frameSalt2 = readBE32(walBytes, at: offset + 12)
                let frameSum1 = readBE32(walBytes, at: offset + 16)
                let frameSum2 = readBE32(walBytes, at: offset + 20)

                // Mismatched salt marks the end of valid frames in the current WAL generation.
                if frameSalt1 != walSalt1 || frameSalt2 != walSalt2 || pageNumber == 0 {
                    break
                }
                var nextSum = walChecksum(
                    walBytes, range: offset..<(offset + 8), bigEndian: bigEndian, initial: runningSum)
                nextSum = walChecksum(
                    walBytes, range: (offset + 24)..<(offset + frameStride), bigEndian: bigEndian, initial: nextSum)
                // Invalid checksum stops replay cleanly (truncated or uninitialized tail).
                if nextSum.0 != frameSum1 || nextSum.1 != frameSum2 {
                    break
                }
                runningSum = nextSum
                pendingPages[pageNumber] = (offset + 24)..<(offset + frameStride)

                // Commit frame: apply all buffered pages in this transaction atomically.
                if dbSizeInPages > 0 {
                    let targetBytes = Int(dbSizeInPages) * pageSize
                    guard targetBytes > 0, targetBytes <= maxSnapshotBytes else {
                        throw DatabaseError.invalidFile
                    }
                    if image.count < targetBytes {
                        image.append(contentsOf: repeatElement(0, count: targetBytes - image.count))
                    } else if image.count > targetBytes {
                        image.removeSubrange(targetBytes..<image.count)
                    }
                    for (pgno, pageRange) in pendingPages where pgno <= dbSizeInPages {
                        let destStart = Int(pgno - 1) * pageSize
                        image.replaceSubrange(destStart..<(destStart + pageSize), with: walBytes[pageRange])
                    }
                    pendingPages.removeAll(keepingCapacity: true)
                }
                offset += frameStride
            }
        }

        // Convert WAL header format bytes (2, 2) to rollback-mode (1, 1) strictly in memory
        // so `sqlite3_deserialize` opens the self-contained image without probing any disk WAL.
        if image.count >= 100 && image[18] == 2 && image[19] == 2 {
            image[18] = 1
            image[19] = 1
        }
        return image
    }

    /// Opens an in-memory SQLite database from `image` via `sqlite3_deserialize` with
    /// `SQLITE_DESERIALIZE_READONLY`, creating zero files on disk.
    private static func readInMemoryDatabase(image: [UInt8]) throws -> [Row] {
        try Task.checkCancellation()
        guard !image.isEmpty else { throw DatabaseError.invalidFile }

        var db: OpaquePointer?
        let opened = sqlite3_open_v2(":memory:", &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
        defer { if let db { sqlite3_close(db) } }
        guard opened == SQLITE_OK, let db else { throw DatabaseError.sqlite(opened) }

        guard let rawBuffer = sqlite3_malloc64(UInt64(image.count)) else {
            throw DatabaseError.sqlite(SQLITE_NOMEM)
        }
        image.withUnsafeBytes { src in
            if let base = src.baseAddress {
                memcpy(rawBuffer, base, image.count)
            }
        }
        let flags = UInt32(SQLITE_DESERIALIZE_FREEONCLOSE | SQLITE_DESERIALIZE_READONLY)
        let rc = sqlite3_deserialize(
            db, "main",
            rawBuffer.assumingMemoryBound(to: UInt8.self),
            sqlite3_int64(image.count),
            sqlite3_int64(image.count),
            flags
        )
        if rc != SQLITE_OK {
            // `SQLITE_DESERIALIZE_FREEONCLOSE` guarantees SQLite frees `rawBuffer`
            // even on error before returning; do NOT call `sqlite3_free(rawBuffer)`.
            throw DatabaseError.sqlite(rc)
        }
        // Note: SQLite's `memdb` reports `sqlite3_db_readonly == 0` for `:memory:` handles
        // even when `SQLITE_DESERIALIZE_READONLY` enforces `SQLITE_READONLY` on all writes;
        // enforce `PRAGMA query_only = ON`, `trusted_schema = OFF`, and `temp_store = MEMORY`
        // so SQLite never spills any temp sort/index data to disk.
        sqlite3_extended_result_codes(db, 1)
        sqlite3_progress_handler(db, 1_000, { _ in Task.isCancelled ? 1 : 0 }, nil)
        let pragma = sqlite3_exec(
            db, "PRAGMA query_only = ON; PRAGMA trusted_schema = OFF; PRAGMA temp_store = MEMORY;",
            nil, nil, nil
        )
        guard pragma == SQLITE_OK else { throw DatabaseError.sqlite(pragma) }
        var tempStoreValue: Int?
        try eachRow(db, "PRAGMA temp_store") { statement in
            tempStoreValue = integer(statement, 0)
        }
        guard tempStoreValue == 2 else { throw DatabaseError.sqlite(SQLITE_MISUSE) }

        var columns = Set<String>()
        try eachRow(db, "PRAGMA table_info(access)") { statement in
            if let name = text(statement, 1) { columns.insert(name.lowercased()) }
        }
        let modern = columns.contains("auth_value")
        guard columns.isSuperset(of: ["service", "client", "client_type"]), modern || columns.contains("allowed") else {
            throw DatabaseError.unsupportedSchema
        }
        let auth = modern ? "auth_value" : "allowed"
        let modified = columns.contains("last_modified") ? "last_modified" : "NULL"
        let indirect = columns.contains("indirect_object_identifier") ? "indirect_object_identifier" : "NULL"
        // Select only fixed, known columns without SQL `ORDER BY` (sort strictly in memory
        // using exact SQLite `BINARY` raw-byte and nullable-value ordering so SQLite never
        // allocates temporary B-trees or spills to disk).
        let query = "SELECT service, client, client_type, \(auth), \(modified), \(indirect) FROM access"
        struct SortableRow {
            let row: Row
            let serviceBytes: [UInt8]
            let clientBytes: [UInt8]
            let rawClientType: Int64?
            let rawIndirectBytes: [UInt8]?
            let rawModified: Int64?
            let rawAuth: Int64?
        }
        var rawRows: [SortableRow] = []
        try eachRow(db, query) { statement in
            // Strictly validate ALL 6 columns' SQLite storage classes BEFORE skipping
            // empty/NULL service or client rows so malformed types never slip past.
            let serviceBytes = try strictNullableTextBytes(statement, 0)
            let clientBytes = try strictNullableTextBytes(statement, 1)
            let rawClientType = try strictNullableInt64(statement, 2)
            let rawAuth = try strictNullableInt64(statement, 3)
            let rawModified = try strictNullableInt64(statement, 4)
            let rawIndirectBytes = try strictNullableTextBytes(statement, 5)
            guard let serviceBytes, !serviceBytes.isEmpty,
                let service = String(bytes: serviceBytes, encoding: .utf8),
                let clientBytes, !clientBytes.isEmpty,
                let client = String(bytes: clientBytes, encoding: .utf8)
            else { return }
            let rawIndirect = rawIndirectBytes.flatMap { String(bytes: $0, encoding: .utf8) }
            let authorization = rawAuth.flatMap { Int(exactly: $0) }
            let state: TCCAuthState = switch (modern, authorization) {
            case (true, 2), (false, 1): .allowed
            case (true, 3): .limited
            case (_, 0): .denied
            default: .unknown
            }
            let date = rawModified.map { Date(timeIntervalSince1970: Double($0)) }
            let clientTypeInt = rawClientType.flatMap { Int(exactly: $0) } ?? -1
            let row = Row(
                service: service, client: client, clientType: clientTypeInt, authState: state,
                lastModified: date, indirectObject: rawIndirect == "UNUSED" ? nil : rawIndirect)
            rawRows.append(
                SortableRow(
                    row: row,
                    serviceBytes: serviceBytes,
                    clientBytes: clientBytes,
                    rawClientType: rawClientType,
                    rawIndirectBytes: rawIndirectBytes,
                    rawModified: rawModified,
                    rawAuth: rawAuth
                ))
        }
        func compareOptionalBytes(_ lhs: [UInt8]?, _ rhs: [UInt8]?) -> Int {
            switch (lhs, rhs) {
            case (nil, nil): return 0
            case (nil, .some): return -1
            case (.some, nil): return 1
            case (let l?, let r?):
                if l == r { return 0 }
                return l.lexicographicallyPrecedes(r) ? -1 : 1
            }
        }
        func compareOptionalInt64(_ lhs: Int64?, _ rhs: Int64?) -> Int {
            switch (lhs, rhs) {
            case (nil, nil): return 0
            case (nil, .some): return -1
            case (.some, nil): return 1
            case (let l?, let r?):
                if l == r { return 0 }
                return l < r ? -1 : 1
            }
        }
        // Matches SQLite `ORDER BY 1, 2, 3, 6, 5, 4` with BINARY collation and NULLS FIRST.
        rawRows.sort { lhs, rhs in
            if lhs.serviceBytes != rhs.serviceBytes {
                return lhs.serviceBytes.lexicographicallyPrecedes(rhs.serviceBytes)
            }
            if lhs.clientBytes != rhs.clientBytes {
                return lhs.clientBytes.lexicographicallyPrecedes(rhs.clientBytes)
            }
            let cType = compareOptionalInt64(lhs.rawClientType, rhs.rawClientType)
            if cType != 0 { return cType < 0 }
            let cInd = compareOptionalBytes(lhs.rawIndirectBytes, rhs.rawIndirectBytes)
            if cInd != 0 { return cInd < 0 }
            let cMod = compareOptionalInt64(lhs.rawModified, rhs.rawModified)
            if cMod != 0 { return cMod < 0 }
            return compareOptionalInt64(lhs.rawAuth, rhs.rawAuth) < 0
        }
        return rawRows.map(\.row)
    }

    private static func eachRow(_ db: OpaquePointer, _ sql: String, visit: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        let prepared = sqlite3_prepare_v3(db, sql, -1, UInt32(SQLITE_PREPARE_NO_VTAB), &statement, nil)
        guard prepared == SQLITE_OK, let statement else { throw DatabaseError.sqlite(prepared) }
        defer { sqlite3_finalize(statement) }
        while true {
            try Task.checkCancellation()
            let status = sqlite3_step(statement)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW else { throw DatabaseError.sqlite(status) }
            try visit(statement)
        }
    }

    private static func rawTextBytes(_ statement: OpaquePointer, _ column: Int32) -> [UInt8]? {
        guard sqlite3_column_type(statement, column) == SQLITE_TEXT,
            let bytes = sqlite3_column_text(statement, column)
        else { return nil }
        // Preserve raw UTF-8 bytes (including embedded NUL) for exact SQLite BINARY ordering.
        let count = Int(sqlite3_column_bytes(statement, column))
        return Array(UnsafeBufferPointer(start: bytes, count: count))
    }

    /// Distinguishes genuine `SQLITE_NULL` from unsupported storage classes (e.g. INTEGER/REAL/BLOB
    /// in a TEXT column) so non-NULL values can never be silently mis-sorted as NULL.
    private static func strictNullableTextBytes(_ statement: OpaquePointer, _ column: Int32) throws -> [UInt8]? {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL:
            return nil
        case SQLITE_TEXT:
            guard let bytes = sqlite3_column_text(statement, column) else { return [] }
            let count = Int(sqlite3_column_bytes(statement, column))
            return Array(UnsafeBufferPointer(start: bytes, count: count))
        default:
            throw DatabaseError.unsupportedSchema
        }
    }

    /// Distinguishes genuine `SQLITE_NULL` from unsupported storage classes (e.g. REAL `1.5`,
    /// TEXT, or BLOB in an INTEGER column), failing closed instead of coalescing to `nil`.
    private static func strictNullableInt64(_ statement: OpaquePointer, _ column: Int32) throws -> Int64? {
        switch sqlite3_column_type(statement, column) {
        case SQLITE_NULL:
            return nil
        case SQLITE_INTEGER:
            return sqlite3_column_int64(statement, column)
        default:
            throw DatabaseError.unsupportedSchema
        }
    }

    private static func text(_ statement: OpaquePointer, _ column: Int32) -> String? {
        guard let raw = rawTextBytes(statement, column) else { return nil }
        return String(bytes: raw, encoding: .utf8)
    }

    private static func integer64(_ statement: OpaquePointer, _ column: Int32) -> Int64? {
        guard sqlite3_column_type(statement, column) == SQLITE_INTEGER else { return nil }
        return sqlite3_column_int64(statement, column)
    }

    private static func integer(_ statement: OpaquePointer, _ column: Int32) -> Int? {
        integer64(statement, column).flatMap { Int(exactly: $0) }
    }
}

@MainActor
struct TCCResetService {
    var log = OperationLog()
    var runner: AppReceiptService.Runner = AppReceiptService.run

    private static let executable = "/usr/bin/tccutil"

    func resetAppPermission(service: String, bundleID: String) async -> CommandActionResult {
        await reset(service: service, bundleID: bundleID, action: "tcc_reset_app", allowAll: false)
    }

    func resetAppBeforeUninstall(bundleID: String, services: [String] = ["All"]) async -> [CommandActionResult] {
        var seen = Set<String>()
        var results: [CommandActionResult] = []
        for service in services where seen.insert(service).inserted {
            results.append(await reset(service: service, bundleID: bundleID, action: "tcc_reset_uninstall", allowAll: true))
        }
        return results
    }

    func resetWholeService(_ service: String) async -> CommandActionResult {
        await reset(service: service, bundleID: nil, action: "tcc_reset_service", allowAll: false)
    }

    private func reset(service: String, bundleID: String?, action: String, allowAll: Bool) async -> CommandActionResult {
        let isWholeService = bundleID == nil
        let validService = TCCServiceDescriptor.allowedResetServices.contains(service)
            || (allowAll && bundleID != nil && service == "All")
        let blockedWholeService = isWholeService && TCCServiceDescriptor.blockedWholeServiceResets.contains(service)
        let validID = bundleID.map(TCCAuditService.validBundleID) ?? true
        let safeService = (validService && !blockedWholeService) ? service : nil
        let safeID = validID ? bundleID : nil
        let arguments = ["reset"] + [safeService, safeID].compactMap { $0 }
        let target = [safeService, safeID].compactMap { $0 }.joined(separator: " ")
        let title = L10n.format("tcc.reset.action", target)
        var result = CommandActionResult(
            title: title, command: ([Self.executable] + arguments).joined(separator: " "), succeeded: false)

        let rejection: String?
        if !validService || blockedWholeService {
            rejection = L10n.string("tcc.error.resetService")
        } else if !validID {
            rejection = L10n.string("tcc.error.resetBundleID")
        } else if let bundleID,
            TCCAuditService.isAppleClient(bundleID, appIsApple: false) || TCCAuditService.isTesseraClient(bundleID)
        {
            rejection = L10n.string("tcc.error.resetProtectedApp")
        } else if Task.isCancelled {
            rejection = L10n.string("tcc.error.resetCancelled")
        } else {
            rejection = nil
        }
        if let rejection {
            result.error = rejection
            recordResult(&result, action: action, target: target, status: "rejected")
            return result
        }

        do {
            try write(result.id, action: action, target: target, phase: "intent", status: "pending", error: nil)
        } catch {
            let detail = error.localizedDescription
            result.error = L10n.format("trash.error.logWriteFailed", detail)
            result.auditLogError = detail
            return result
        }

        let runner = self.runner
        let executable = Self.executable
        do {
            let output = try await Task.detached { try runner(executable, arguments) }.value
            result.succeeded = output.status == 0
            if !result.succeeded {
                let detail = output.error.trimmingCharacters(in: .whitespacesAndNewlines)
                result.error = detail.isEmpty ? L10n.format("uninstall.error.exitStatus", Int(output.status)) : detail
            }
        } catch {
            result.error = TrashService.describeError(error)
        }
        recordResult(&result, action: action, target: target, status: result.succeeded ? "success" : "failed")
        return result
    }

    private func recordResult(_ result: inout CommandActionResult, action: String, target: String, status: String) {
        do {
            try write(result.id, action: action, target: target, phase: "result", status: status, error: result.error)
        } catch {
            result.auditLogError = error.localizedDescription
        }
    }

    private func write(_ id: String, action: String, target: String, phase: String, status: String, error: String?) throws {
        try log.append(OperationLogEntry(
            timestamp: TrashService.timestamp(), operationID: id, phase: phase, action: action,
            path: target, bytes: 0, result: status, error: error))
    }
}
