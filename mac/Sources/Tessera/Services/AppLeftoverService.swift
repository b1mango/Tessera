import Foundation

private let userLibraryKinds: [(String, LeftoverKind)] = [
    ("Application Support", .applicationSupport), ("Caches", .caches), ("Preferences", .preferences),
    ("Preferences/ByHost", .preferences), ("Saved Application State", .savedState), ("Containers", .containers),
    ("Group Containers", .groupContainers), ("Application Scripts", .applicationScripts), ("HTTPStorages", .httpStorages),
    ("WebKit", .webKit), ("Logs", .logs), ("Cookies", .cookies), ("LaunchAgents", .launchAgent),
]
private let systemLibraryKinds: [(String, LeftoverKind)] = [
    ("Application Support", .applicationSupport), ("Caches", .caches), ("Preferences", .preferences),
    ("LaunchAgents", .launchAgent), ("LaunchDaemons", .launchDaemon), ("PrivilegedHelperTools", .privilegedHelper),
]

enum LeftoverConfidence: Int, Sendable, Comparable, CaseIterable {
    case high = 0, medium = 1, low = 2

    var title: String {
        switch self {
        case .high: L10n.string("leftover.confidence.high")
        case .medium: L10n.string("leftover.confidence.medium")
        case .low: L10n.string("leftover.confidence.low")
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

enum LeftoverKind: String, Sendable, CaseIterable {
    case applicationSupport, caches, preferences, savedState, containers, groupContainers, applicationScripts
    case httpStorages, webKit, logs, cookies, launchAgent, launchDaemon, privilegedHelper, pkgReceipt, zapRule, other

    var title: String { L10n.string("leftover.kind.\(rawValue)") }

    /// Plain-language 5-bucket label for beginner-friendly uninstall review rows.
    var plainCategoryTitle: String {
        switch self {
        case .preferences, .savedState:
            L10n.string("leftover.plain.settings")
        case .caches, .httpStorages, .webKit, .cookies, .logs:
            L10n.string("leftover.plain.cache")
        case .applicationSupport, .containers, .groupContainers, .applicationScripts, .zapRule, .other:
            L10n.string("leftover.plain.data")
        case .launchAgent, .launchDaemon, .privilegedHelper:
            L10n.string("leftover.plain.background")
        case .pkgReceipt:
            L10n.string("leftover.plain.receipt")
        }
    }
}

struct AppLeftoverItem: Sendable, Identifiable, Hashable {
    var id: String { url.standardizedFileURL.path }
    var path: String
    var name: String
    var sizeBytes: UInt64
    var confidence: LeftoverConfidence
    var kind: LeftoverKind
    var reasonKey: String
    var reasonDetail: String?
    var requiresAdmin: Bool
    var defaultSelected: Bool { confidence == .high }
    var url: URL { URL(fileURLWithPath: path) }
    var reasonText: String {
        if let reasonDetail { return L10n.format(reasonKey, reasonDetail) }
        return L10n.string(reasonKey)
    }
}

struct AppFootprintSummary: Sendable, Equatable {
    var associatedBytes: UInt64
    var associatedCount: Int
    var highConfidenceBytes: UInt64
    var highConfidenceCount: Int
    var items: [AppLeftoverItem]
}

struct AppUninstallPlan: Sendable, Equatable {
    var app: AppRecord
    var leftovers: [AppLeftoverItem]
    var pkgReceiptIDs: [String]
    var caskToken: String?
    var caskPrefix: String?
    var bundledUninstallerPath: String?
    var matchedZapRule: Bool
}

struct ZapRuleCatalog: Sendable {
    struct Rule: Decodable, Sendable {
        var token: String
        var bundleIDs: [String]
        var appNames: [String]
        var trash: [String]
        var pkgutil: [String]
        var launchctl: [String]
    }

    private struct Snapshot: Decodable {
        var schemaVersion: Int
        var source: String
        var license: String
        var rules: [Rule]
    }

    static let bundled: Self = {
        let bundle = ResourceBundle.packaged ?? Bundle.module
        guard let url = bundle.url(forResource: "zap-rules", withExtension: "json"),
            let data = try? Data(contentsOf: url), let catalog = try? Self(data: data)
        else { return Self(rules: []) }
        return catalog
    }()

    let schemaVersion = 1
    let rules: [Rule]

    init(rules: [Rule]) { self.rules = rules }

    init(data: Data) throws {
        let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
        guard snapshot.schemaVersion == schemaVersion, snapshot.source == "Homebrew/homebrew-cask",
            snapshot.license == "BSD-2-Clause", !snapshot.rules.isEmpty,
            snapshot.rules.allSatisfy({ AppReceiptService.validCaskToken($0.token) }),
            Set(snapshot.rules.map(\.token)).count == snapshot.rules.count
        else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Invalid zap snapshot metadata"))
        }
        self.rules = snapshot.rules
    }

    func rule(for app: AppRecord) -> Rule? {
        if let token = app.caskToken, let rule = rules.first(where: { $0.token == token }) { return rule }
        let bundleMatches = rules.filter { rule in
            !app.bundleID.isEmpty && rule.bundleIDs.contains(where: { $0.caseInsensitiveCompare(app.bundleID) == .orderedSame })
        }
        if bundleMatches.count == 1 { return bundleMatches.first }
        let candidates = bundleMatches.isEmpty ? rules : bundleMatches
        let nameMatches = candidates.filter { rule in
            // Names fill in missing identity metadata, but do not override a
            // conflicting bundle identifier (another app can have the same name).
            (app.bundleID.isEmpty || rule.bundleIDs.isEmpty || !bundleMatches.isEmpty)
                && rule.appNames.contains { $0.caseInsensitiveCompare(app.url.lastPathComponent) == .orderedSame }
        }
        return nameMatches.count == 1 ? nameMatches.first : nil
    }

    /// Joins `parent` and `component` without creating double leading slashes when `parent == "/"`.
    static func joinPath(_ parent: String, _ component: String) -> String {
        parent == "/" ? "/" + component : parent + "/" + component
    }

    /// Expected physical path derived from the canonical parent of `root`,
    /// preserving the exact relative suffix so symlinked Library roots are caught.
    static func expectedCanonicalPath(for path: String, under root: String) -> String {
        let rootURL = URL(fileURLWithPath: root).standardizedFileURL
        let rootParent = CoreTree.canonicalPath(rootURL.deletingLastPathComponent().path)
        let expectedRoot = joinPath(rootParent, rootURL.lastPathComponent)
        let suffix = String(path.dropFirst(rootURL.path.count))
        return expectedRoot + suffix
    }

    /// Walks every path component strictly inside `base` down to `path` via `lstat`,
    /// returning `true` only if no intermediate directory or leaf is a symbolic link.
    static func hasNoSymlinks(at path: String, below base: String) -> Bool {
        let stdBase = URL(fileURLWithPath: base).standardizedFileURL.path
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        guard stdPath != stdBase, ProtectedLocations.isSameOrInside(stdPath, stdBase) else { return false }
        let rel = String(stdPath.dropFirst(stdBase.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !rel.isEmpty else { return false }
        var cursor = stdBase
        for part in rel.split(separator: "/") {
            cursor = joinPath(cursor, String(part))
            var st = stat()
            guard lstat(cursor, &st) == 0 else { return false }
            if (st.st_mode & S_IFMT) == S_IFLNK {
                return false
            }
        }
        return true
    }

    /// Expand at most one wildcard component inside an allowed Library root,
    /// rejecting user-content/sync directories, FDA-protected paths (when FDA is
    /// missing), and ANY intermediate or leaf symbolic link inside the boundary.
    static func expandedPaths(
        for raw: String,
        home: String,
        systemLibraryRoot: String = "/Library",
        selfBundle: URL = Bundle.main.bundleURL,
        auditLogURL: URL? = OperationLog().fileURL,
        hasFullDiskAccess: Bool = true
    ) -> [String] {
        guard raw.hasPrefix("~/") || raw.hasPrefix("/"),
            raw.rangeOfCharacter(from: .controlCharacters) == nil,
            !raw.contains(where: { "\\[]{}".contains($0) }), !raw.contains("**")
        else { return [] }
        let body = raw.hasPrefix("~/") ? String(raw.dropFirst(2)) : String(raw.dropFirst(1))
        let rawSegs = body.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !rawSegs.isEmpty,
            !rawSegs.contains("."), !rawSegs.contains(".."),
            // Mirror generate-zap-snapshot.py: never allow wildcards in the first real segment after ~/ or /.
            !rawSegs[0].contains("*"), !rawSegs[0].contains("?")
        else { return [] }

        let standardizedHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let userLibrary = joinPath(standardizedHome, "Library")
        let systemLibrary = URL(fileURLWithPath: systemLibraryRoot).standardizedFileURL.path
        let path: String
        if raw.hasPrefix("~/") { path = standardizedHome + "/" + rawSegs.joined(separator: "/") }
        else if raw == "/Library" || raw.hasPrefix("/Library/") {
            path = systemLibrary + (rawSegs.count > 1 ? "/" + rawSegs.dropFirst().joined(separator: "/") : "")
        } else { path = "/" + rawSegs.joined(separator: "/") }

        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        if AppLeftoverService.isUserContentPath(stdPath, home: standardizedHome)
            || AppLeftoverService.isNonAutoCleanUserDataPath(stdPath, home: standardizedHome)
            || AppLeftoverService.isReceiptDatabasePath(stdPath)
        {
            return []
        }
        if !hasFullDiskAccess && ProtectedLocations.intersects(stdPath, home: standardizedHome) {
            return []
        }

        let userLibRoots = userLibraryKinds.map { joinPath(userLibrary, $0.0) }
        let sysLibRoots = systemLibraryKinds.map { joinPath(systemLibrary, $0.0) }
        let libraryRoots = userLibRoots + sysLibRoots
        let dotConfigRoots = [
            joinPath(standardizedHome, ".config"),
            joinPath(standardizedHome, ".cache"),
            joinPath(standardizedHome, ".local/share"),
        ]
        let protectedContainers = libraryRoots + dotConfigRoots + [userLibrary, systemLibrary, standardizedHome]

        func expectedBoundaryBase(_ boundary: String) -> String {
            if ProtectedLocations.isSameOrInside(boundary, userLibrary) {
                return expectedCanonicalPath(for: boundary, under: userLibrary)
            }
            if ProtectedLocations.isSameOrInside(boundary, systemLibrary) {
                return expectedCanonicalPath(for: boundary, under: systemLibrary)
            }
            return expectedCanonicalPath(for: boundary, under: standardizedHome)
        }

        let components = stdPath.split(separator: "/").map(String.init)
        let wildcardIndices = components.indices.filter { components[$0].contains("*") || components[$0].contains("?") }
        let fm = FileManager.default

        func allowed(_ candidatePath: String, boundary: String) -> Bool {
            let url = URL(fileURLWithPath: candidatePath).standardizedFileURL
            guard !AppLeftoverService.isUserContentPath(url.path, home: standardizedHome),
                !AppLeftoverService.isNonAutoCleanUserDataPath(url.path, home: standardizedHome),
                !AppLeftoverService.isReceiptDatabasePath(url.path),
                !protectedContainers.contains(where: { $0.caseInsensitiveCompare(url.path) == .orderedSame })
            else { return false }
            if !hasFullDiskAccess
                && (ProtectedLocations.intersects(url.path, home: standardizedHome)
                    || AppInventoryService.leadsIntoProtectedLocation(url, home: standardizedHome))
            {
                return false
            }
            // Verify boundary itself isn't a symlink redirect, AND no intermediate
            // directory or leaf inside the boundary is a symlink.
            guard CoreTree.canonicalPath(boundary) == expectedBoundaryBase(boundary),
                hasNoSymlinks(at: url.path, below: boundary),
                let attributes = try? fm.attributesOfItem(atPath: url.path),
                let type = attributes[.type] as? FileAttributeType,
                type == .typeDirectory || type == .typeRegular,
                TrashService.rejection(for: url, home: standardizedHome, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil
            else { return false }
            return true
        }

        if wildcardIndices.isEmpty {
            let explicitBoundary =
                (libraryRoots + dotConfigRoots)
                .sorted { $0.count > $1.count }
                .first { ProtectedLocations.isSameOrInside(stdPath, $0) }
                ?? (ProtectedLocations.isSameOrInside(stdPath, userLibrary) ? userLibrary : nil)
                ?? (ProtectedLocations.isSameOrInside(stdPath, systemLibrary) ? systemLibrary : nil)
                ?? {
                    // Allow explicit top-level app dotdirs like ~/.vscode or ~/.docker
                    // with strict component-wise symlink verification from home.
                    let parent = URL(fileURLWithPath: stdPath).deletingLastPathComponent().standardizedFileURL.path
                    let leaf = URL(fileURLWithPath: stdPath).lastPathComponent
                    if parent == standardizedHome && leaf.hasPrefix(".") && leaf.count >= 3 {
                        return standardizedHome
                    }
                    return nil
                }()
            guard let boundary = explicitBoundary else { return [] }
            return allowed(stdPath, boundary: boundary) ? [stdPath] : []
        }

        // Wildcards are restricted to a single segment strictly inside known Library roots.
        guard wildcardIndices.count == 1, let index = wildcardIndices.first,
            components[index].contains(where: { $0.isLetter || $0.isNumber })
        else { return [] }
        let parent = URL(fileURLWithPath: "/" + components[..<index].joined(separator: "/")).standardizedFileURL.path
        if !hasFullDiskAccess && ProtectedLocations.contains(parent, home: standardizedHome) {
            return []
        }
        guard let allowedRoot = libraryRoots.sorted(by: { $0.count > $1.count }).first(where: {
            ProtectedLocations.isSameOrInside(parent, $0)
        }),
            CoreTree.canonicalPath(allowedRoot) == expectedBoundaryBase(allowedRoot),
            parent == allowedRoot || hasNoSymlinks(at: parent, below: allowedRoot),
            let names = try? fm.contentsOfDirectory(atPath: parent)
        else { return [] }

        let pattern = components[index].map { character in
            switch character {
            case "*": ".*"
            case "?": "."
            default: NSRegularExpression.escapedPattern(for: String(character))
            }
        }.joined()
        guard let matcher = try? NSRegularExpression(pattern: "\\A" + pattern + "\\z", options: .caseInsensitive) else {
            return []
        }
        return names.sorted().compactMap { name in
            guard matcher.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil else { return nil }
            let candidate = ([parent, name] + components.dropFirst(index + 1)).joined(separator: "/")
            return allowed(candidate, boundary: allowedRoot) ? URL(fileURLWithPath: candidate).standardizedFileURL.path : nil
        }
    }
}

struct AppLeftoverService: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser.path
    var systemLibraryRoot = "/Library"
    var receiptsRoot = "/var/db/receipts"
    var zapCatalog = ZapRuleCatalog.bundled
    var selfBundle = Bundle.main.bundleURL
    var auditLogURL: URL? = OperationLog().fileURL
    var hasFullDiskAccess = true
    var receiptRunner: AppReceiptService.Runner = AppReceiptService.run

    private struct Candidate {
        let url: URL
        let confidence: LeftoverConfidence
        let kind: LeftoverKind
        let reason: String
        let detail: String
        let directory: Bool
        let shared: Bool
    }

    private static let stopWords: Set<String> = [
        "app", "mac", "pro", "helper", "data", "test", "notes", "mail", "music", "photos", "system", "tools", "utils",
        "client", "server", "apple", "inc", "ltd", "llc", "com", "net", "org", "group", "software", "application",
    ]

    /// User-authored content and cloud-sync roots that must NEVER be proposed
    /// as automatic app leftovers, even with Full Disk Access granted.
    private static let userContentHomeRelatives = [
        "Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music",
        "Library/CloudStorage", "Library/Mobile Documents",
        "Library/Safari", "Library/Mail", "Library/Messages", "Library/Calendars", "Library/Contacts",
    ]

    /// Developer/container directories that hold persistent user volumes, ADB keys,
    /// SDKs or SQL workspaces: excluded from zap rules and forced to `.low`
    /// (unchecked by default) even if matched by exact `bundleID`.
    private static let nonAutoCleanUserDataHomeRelatives = [
        ".android", ".docker",
        "Library/Android/sdk", "Library/DBeaverData",
        "Library/Containers/com.docker.docker",
        "Library/Group Containers/group.com.docker",
    ]

    static func isUserContentPath(_ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path) -> Bool {
        let stdHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        return userContentHomeRelatives.contains { rel in
            ProtectedLocations.isSameOrInside(stdPath, ZapRuleCatalog.joinPath(stdHome, rel))
        }
    }

    static func isNonAutoCleanUserDataPath(
        _ path: String, home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        let stdHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        return nonAutoCleanUserDataHomeRelatives.contains { rel in
            ProtectedLocations.isSameOrInside(stdPath, ZapRuleCatalog.joinPath(stdHome, rel))
        }
    }

    /// True if `path` is `/var/db/receipts` (or configured `receiptsRoot`) or any descendant.
    static func isReceiptDatabasePath(_ path: String, receiptsRoot: String = "/var/db/receipts") -> Bool {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let roots = Set([
            URL(fileURLWithPath: receiptsRoot).standardizedFileURL.path,
            CoreTree.canonicalPath(receiptsRoot),
            "/var/db/receipts",
            "/private/var/db/receipts",
        ])
        return roots.contains { ProtectedLocations.isSameOrInside(stdPath, $0) }
    }

    private static func normalizedName(_ name: String) -> String {
        String(name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .filter { $0.isLetter || $0.isNumber })
    }

    private static func usefulName(_ raw: String) -> String? {
        let name = normalizedName(raw)
        return name.count >= 3 && !stopWords.contains(name) ? name : nil
    }

    private static func matchesBundleID(_ bundleID: String, name: String) -> Bool {
        guard !bundleID.isEmpty else { return false }
        let id = bundleID.lowercased()
        let name = name.lowercased()
        if [id, id + ".plist", id + ".savedstate", id + ".binarycookies", "group." + id].contains(name) { return true }
        guard name.hasPrefix(id + ".") && name.hasSuffix(".plist") else { return false }
        let suffix = name.dropFirst(id.count + 1).dropLast(".plist".count)
        return UUID(uuidString: String(suffix)) != nil
    }

    /// Reads `CFBundleIdentifier` values from embedded `.appex`, `LoginItems`, `XPCServices`,
    /// and helper bundles directly inside `appURL` so uninstalling an app also cleanly catches
    /// its own widget/share-extension containers (e.g. `com.microsoft.Outlook.CalendarWidget`).
    private static func embeddedBundleIDs(of appURL: URL) -> [String] {
        let fm = FileManager.default
        var ids: [String] = []
        var seen = Set<String>()
        for (relRoot, ext) in AppOrphanService.embeddedRoots {
            let dir = appURL.appendingPathComponent(relRoot, isDirectory: true)
            guard let children = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for child in children where child.pathExtension.lowercased() == ext {
                let plistURL = child.appendingPathComponent("Contents/Info.plist")
                let fallbackPlist = child.appendingPathComponent("Info.plist")
                let targetPlist = fm.fileExists(atPath: plistURL.path) ? plistURL : fallbackPlist
                guard let dict = NSDictionary(contentsOf: targetPlist),
                    let bid = dict["CFBundleIdentifier"] as? String,
                    !bid.isEmpty
                else { continue }
                let lower = bid.lowercased()
                if seen.insert(lower).inserted {
                    ids.append(bid)
                }
            }
        }
        return ids
    }

    private static func stem(_ name: String) -> String {
        let suffixes = [".plist", ".savedstate", ".binarycookies", ".log", ".cache"]
        if let suffix = suffixes.first(where: { name.lowercased().hasSuffix($0) }) {
            return String(name.dropLast(suffix.count))
        }
        return name
    }

    private func zapPaths(for rule: ZapRuleCatalog.Rule) -> [String] {
        rule.trash.flatMap {
            ZapRuleCatalog.expandedPaths(
                for: $0,
                home: home,
                systemLibraryRoot: systemLibraryRoot,
                selfBundle: selfBundle,
                auditLogURL: auditLogURL,
                hasFullDiskAccess: hasFullDiskAccess
            )
        }
    }

    func scanFootprint(for app: AppRecord, allApps: [AppRecord]) -> AppFootprintSummary {
        let items = scan(app: app, allApps: allApps, rule: zapCatalog.rule(for: app), includeReceiptFiles: false)
        let high = items.filter(\.defaultSelected)
        return AppFootprintSummary(
            associatedBytes: items.reduce(0) { $0 &+ $1.sizeBytes }, associatedCount: items.count,
            highConfidenceBytes: high.reduce(0) { $0 &+ $1.sizeBytes }, highConfidenceCount: high.count, items: items)
    }

    func buildUninstallPlan(for app: AppRecord, allApps: [AppRecord], includeReceiptFiles: Bool = true) -> AppUninstallPlan {
        let rule = zapCatalog.rule(for: app)
        let appPath = CoreTree.canonicalPath(app.path)
        let duplicates = allApps.filter {
            CoreTree.canonicalPath($0.path) != appPath
                && !app.bundleID.isEmpty
                && $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame
        }
        let exclusiveReceipts = duplicates.isEmpty
            ? app.pkgReceiptIDs.filter { id in
                AppReceiptService.validPkgID(id)
                    && !app.sharedPkgReceiptIDs.contains(id)
                    && !allApps.contains {
                        CoreTree.canonicalPath($0.path) != appPath && $0.pkgReceiptIDs.contains(id)
                    }
            }
            : []
        return AppUninstallPlan(
            app: app,
            leftovers: scan(app: app, allApps: allApps, rule: rule, includeReceiptFiles: includeReceiptFiles),
            pkgReceiptIDs: Array(Set(exclusiveReceipts)).sorted(),
            caskToken: app.caskToken,
            caskPrefix: app.caskPrefix,
            bundledUninstallerPath: app.bundledUninstallerPath,
            matchedZapRule: rule != nil
        )
    }

    private func scan(
        app: AppRecord, allApps: [AppRecord], rule: ZapRuleCatalog.Rule?, includeReceiptFiles: Bool
    ) -> [AppLeftoverItem] {
        let fm = FileManager.default
        let stdHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let userRoot = ZapRuleCatalog.joinPath(stdHome, "Library")
        let sysRoot = URL(fileURLWithPath: systemLibraryRoot).standardizedFileURL.path
        let locations = userLibraryKinds.map { (ZapRuleCatalog.joinPath(userRoot, $0.0), $0.1) }
            + systemLibraryKinds.map { (ZapRuleCatalog.joinPath(sysRoot, $0.0), $0.1) }
        let standardRoots = locations.map(\.0) + [userRoot, sysRoot, receiptsRoot]
        let protectedRoots = Set(
            standardRoots
                .filter { hasFullDiskAccess || !ProtectedLocations.intersects($0, home: stdHome) }
                .map { CoreTree.canonicalPath($0).lowercased() }
                + standardRoots.map { $0.lowercased() }
        )
        let appPath = CoreTree.canonicalPath(app.path)
        let others = allApps.filter { CoreTree.canonicalPath($0.path) != appPath }
        let allAppPaths = [appPath] + others.map { CoreTree.canonicalPath($0.path) }
        // Another installed copy of the exact same app (same bundle ID in another
        // folder such as ~/Applications vs /Applications) shares ALL user data.
        let duplicates = app.bundleID.isEmpty ? [] : others.filter {
            $0.bundleID.caseInsensitiveCompare(app.bundleID) == .orderedSame
        }
        let duplicatePaths = duplicates.map(\.path).sorted().joined(separator: ", ")

        let team = app.teamID.lowercased()
        let teammates = team.isEmpty ? [] : others.filter { $0.teamID.lowercased() == team }
        let otherBundleIDs = Set(others.map { $0.bundleID.lowercased() }.filter { !$0.isEmpty })
        let appBundleLower = app.bundleID.lowercased()
        let exclusiveEmbeddedBundleIDs: [String] = appBundleLower.isEmpty
            ? []
            : Self.embeddedBundleIDs(of: app.url).filter { id in
                let lower = id.lowercased()
                return lower.hasPrefix(appBundleLower + ".")
                    && !otherBundleIDs.contains(lower)
                    && !lower.hasPrefix("com.apple.")
            }
        let teamNames = Set(teammates.map(\.name)).sorted().joined(separator: ", ")
        let otherZapPaths = Set(teammates.compactMap { zapCatalog.rule(for: $0) }.flatMap { zapPaths(for: $0) })
        let appNames = Set([app.name, app.url.deletingPathExtension().lastPathComponent].compactMap(Self.usefulName))
        let bundleParts = app.bundleID.lowercased().split(separator: ".").map(String.init)
        let teamVendorNames = Set((teammates + [app]).flatMap { record in
            let parts = record.bundleID.lowercased().split(separator: ".").map(String.init)
            let publisher = record.publisher.components(separatedBy: .whitespaces).first ?? ""
            return [parts.dropFirst().first ?? "", record.publisher, publisher].compactMap(Self.usefulName)
        })
        let usableReceipts = Array(Set(app.pkgReceiptIDs.filter(AppReceiptService.validPkgID))).sorted()
        var candidates: [String: Candidate] = [:]

        func isVendorContainer(_ leaf: String) -> Bool {
            teamVendorNames.contains(Self.normalizedName(Self.stem(leaf))) ||
                (bundleParts.count >= 3 && leaf.lowercased() == bundleParts.prefix(2).joined(separator: "."))
        }

        func sharedTeam(path: String) -> Bool {
            guard !teammates.isEmpty else { return false }
            let parts = path.split(separator: "/").map { $0.lowercased() }
            if parts.contains(where: { $0.hasPrefix(team + ".") }) { return true }
            if otherZapPaths.contains(where: { ProtectedLocations.isSameOrInside(path, $0) || ProtectedLocations.isSameOrInside($0, path) }) {
                return true
            }
            // Only the vendor container itself is shared. App-specific children
            // (e.g. Google/Chrome) still have their own app-level evidence.
            guard let leaf = parts.last else { return false }
            return isVendorContainer(leaf)
        }

        func add(_ path: String, _ confidence: LeftoverConfidence, _ kind: LeftoverKind, _ reason: String, _ detail: String) {
            let original = URL(fileURLWithPath: path).standardizedFileURL
            if Self.isUserContentPath(original.path, home: stdHome)
                || Self.isReceiptDatabasePath(original.path, receiptsRoot: receiptsRoot)
            {
                return
            }
            if !hasFullDiskAccess
                && (ProtectedLocations.intersects(original.path, home: stdHome)
                    || AppInventoryService.leadsIntoProtectedLocation(original, home: stdHome))
            {
                return
            }
            guard let attributes = try? fm.attributesOfItem(atPath: original.path),
                let type = attributes[.type] as? FileAttributeType, type == .typeDirectory || type == .typeRegular
            else { return }
            let canonical = CoreTree.canonicalPath(original.path)
            if Self.isUserContentPath(canonical, home: stdHome)
                || Self.isReceiptDatabasePath(canonical, receiptsRoot: receiptsRoot)
            {
                return
            }
            if !hasFullDiskAccess && ProtectedLocations.intersects(canonical, home: stdHome) { return }
            let url = URL(fileURLWithPath: canonical).standardizedFileURL
            guard !protectedRoots.contains(canonical.lowercased()),
                !allAppPaths.contains(where: {
                    ProtectedLocations.isSameOrInside(canonical, $0) || ProtectedLocations.isSameOrInside($0, canonical)
                }),
                TrashService.rejection(for: original, home: stdHome, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil,
                TrashService.rejection(for: url, home: stdHome, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil
            else { return }

            let isDuplicateInstall = !duplicates.isEmpty
            let isNonAutoUserData =
                Self.isNonAutoCleanUserDataPath(original.path, home: stdHome)
                || Self.isNonAutoCleanUserDataPath(canonical, home: stdHome)
            let isSharedTeam = !isDuplicateInstall && !isNonAutoUserData
                && (sharedTeam(path: original.path) || (canonical != original.path && sharedTeam(path: canonical)))
            let isProtectedLow = isDuplicateInstall || isNonAutoUserData || isSharedTeam
            let effectiveConfidence: LeftoverConfidence = isProtectedLow ? .low : confidence
            let effectiveReason =
                isDuplicateInstall ? "sharedInstall"
                : (isNonAutoUserData ? "containsUserData" : (isSharedTeam ? "sharedTeam" : reason))
            let effectiveDetail =
                isDuplicateInstall ? duplicatePaths
                : (isNonAutoUserData ? url.lastPathComponent : (isSharedTeam ? teamNames : detail))

            let candidate = Candidate(
                url: url,
                confidence: effectiveConfidence,
                kind: kind,
                reason: effectiveReason,
                detail: effectiveDetail,
                directory: type == .typeDirectory,
                shared: isProtectedLow
            )
            if let prior = candidates[canonical] {
                if prior.shared { return }
                if !isProtectedLow && candidate.confidence >= prior.confidence { return }
            }
            candidates[canonical] = candidate
        }

        for (directory, kind) in locations {
            // Shallow listing skips guarded Library roots themselves (Containers,
            // Group Containers, Cookies, ...), while per-child `add(...)` uses
            // `intersects` to skip protected children like AddressBook/CallHistoryDB.
            if !hasFullDiskAccess && ProtectedLocations.contains(directory, home: stdHome) {
                continue
            }
            let root = directory.hasPrefix(userRoot + "/") ? userRoot : sysRoot
            let expected = ZapRuleCatalog.expectedCanonicalPath(for: directory, under: root)
            // Skip Library folders that redirect scans to a different location.
            guard CoreTree.canonicalPath(directory) == expected,
                let children = try? fm.contentsOfDirectory(atPath: directory)
            else { continue }
            for child in children {
                let path = ZapRuleCatalog.joinPath(directory, child)
                let leaf = child.lowercased()
                let name = Self.normalizedName(Self.stem(child))
                if Self.matchesBundleID(app.bundleID, name: child) {
                    add(path, .high, kind, "bundleID", app.bundleID)
                } else if let extID = exclusiveEmbeddedBundleIDs.first(where: { Self.matchesBundleID($0, name: child) }) {
                    add(path, .high, kind, "bundleID", extID)
                } else if !team.isEmpty, leaf.hasPrefix(team + "."), [.groupContainers, .applicationScripts].contains(kind) {
                    add(path, .high, kind, "teamID", app.teamID)
                } else if appNames.contains(name) {
                    add(path, .medium, kind, "name", app.name)
                } else if appNames.contains(where: { name.hasPrefix($0) })
                    || (bundleParts.count >= 3 && leaf.hasPrefix(bundleParts.prefix(2).joined(separator: ".") + "."))
                    || (!team.isEmpty && leaf.hasPrefix(team + ".")) || isVendorContainer(leaf)
                {
                    add(path, .low, kind, "fuzzy", app.name)
                }
            }
        }
        if let rule {
            for path in zapPaths(for: rule) { add(path, .high, .zapRule, "zap", rule.token) }
        }
        // Package receipts (/var/db/receipts/*.plist & *.bom) are NOT added to
        // Finder Trash leftovers; they are managed exclusively via `pkgutil --forget`
        // when the user opts in on the Uninstall Review Sheet.
        if includeReceiptFiles && duplicates.isEmpty {
            let reader = AppReceiptService(
                home: stdHome,
                selfBundle: selfBundle,
                auditLogURL: auditLogURL,
                hasFullDiskAccess: hasFullDiskAccess,
                receiptsRoot: receiptsRoot,
                runner: receiptRunner
            )
            for id in usableReceipts
            where !app.sharedPkgReceiptIDs.contains(id) && !others.contains(where: { $0.pkgReceiptIDs.contains(id) }) {
                for path in reader.receiptPaths(for: [id]) { add(path, .medium, .other, "receiptFile", id) }
            }
        }

        // An already-matched parent must not put a shared child back into the
        // default selection by swallowing the child's low-confidence row.
        for (path, item) in candidates.filter({ $0.value.shared }) {
            var parent = (path as NSString).deletingLastPathComponent
            while parent != "/" && !parent.isEmpty {
                if let ancestor = candidates[parent], ancestor.directory, ancestor.confidence != .low {
                    candidates[parent] = Candidate(
                        url: ancestor.url,
                        confidence: .low,
                        kind: ancestor.kind,
                        reason: item.reason,
                        detail: item.detail,
                        directory: true,
                        shared: true
                    )
                }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        return candidates.filter { path, item in
            var parent = (path as NSString).deletingLastPathComponent
            while parent != "/" && !parent.isEmpty {
                if let ancestor = candidates[parent], ancestor.directory, ancestor.confidence <= item.confidence {
                    return false
                }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return true
        }.map { _, item in
            AppLeftoverItem(
                path: item.url.path,
                name: item.url.lastPathComponent,
                sizeBytes: AppInventoryService.allocatedSize(of: item.url),
                confidence: item.confidence,
                kind: item.kind,
                reasonKey: "leftover.reason.\(item.reason)",
                reasonDetail: item.detail,
                requiresAdmin: TrashService.mayRequireElevation(for: item.url)
            )
        }.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence { return lhs.confidence < rhs.confidence }
            if lhs.sizeBytes != rhs.sizeBytes { return lhs.sizeBytes > rhs.sizeBytes }
            return lhs.path < rhs.path
        }
    }
}
