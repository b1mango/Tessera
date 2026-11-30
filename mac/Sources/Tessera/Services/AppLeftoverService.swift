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

    /// Expand only a single wildcard component. Enumerating only this component
    /// avoids recursive globs and never traverses a symlink out of the Library root.
    static func expandedPaths(
        for raw: String, home: String, systemLibraryRoot: String = "/Library",
        selfBundle: URL = Bundle.main.bundleURL, auditLogURL: URL? = OperationLog().fileURL
    ) -> [String] {
        guard raw.hasPrefix("~/") || raw.hasPrefix("/"),
            !raw.split(separator: "/").contains(".."),
            raw.rangeOfCharacter(from: .controlCharacters) == nil,
            !raw.contains(where: { "\\[]{}".contains($0) }), !raw.contains("**")
        else { return [] }

        let standardizedHome = URL(fileURLWithPath: home).standardizedFileURL.path
        let userLibrary = standardizedHome + "/Library"
        let systemLibrary = URL(fileURLWithPath: systemLibraryRoot).standardizedFileURL.path
        let path: String
        if raw.hasPrefix("~/") { path = standardizedHome + String(raw.dropFirst()) }
        else if raw == "/Library" || raw.hasPrefix("/Library/") { path = systemLibrary + String(raw.dropFirst("/Library".count)) }
        else { path = raw }

        let libraryRoots = userLibraryKinds.map { userLibrary + "/" + $0.0 }
            + systemLibraryKinds.map { systemLibrary + "/" + $0.0 }
        let protectedContainers = libraryRoots + [userLibrary, systemLibrary]
        // Derive the expected physical path from the parent of each Library.
        // A Library or Library subdirectory symlink must not redirect a zap.
        func expectedLibraryPath(_ path: String) -> String {
            let base = ProtectedLocations.isSameOrInside(path, userLibrary) ? userLibrary : systemLibrary
            let url = URL(fileURLWithPath: base)
            return CoreTree.canonicalPath(url.deletingLastPathComponent().path) + "/" + url.lastPathComponent
                + String(path.dropFirst(base.count))
        }
        let components = path.split(separator: "/").map(String.init)
        let wildcardIndices = components.indices.filter { components[$0].contains("*") || components[$0].contains("?") }
        let fm = FileManager.default

        func allowed(_ path: String, boundary: String?) -> Bool {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard !protectedContainers.contains(where: { $0.caseInsensitiveCompare(url.path) == .orderedSame }),
                let attributes = try? fm.attributesOfItem(atPath: url.path),
                attributes[.type] as? FileAttributeType != .typeSymbolicLink,
                TrashService.rejection(for: url, home: home, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil
            else { return false }
            if let boundary {
                let resolved = CoreTree.canonicalPath(url.path)
                let expected = protectedContainers.contains(boundary)
                    ? expectedLibraryPath(boundary) : CoreTree.canonicalPath(boundary)
                return resolved != expected && ProtectedLocations.isSameOrInside(resolved, expected)
            }
            return true
        }

        if wildcardIndices.isEmpty {
            let boundary = protectedContainers.sorted { $0.count > $1.count }.first {
                ProtectedLocations.isSameOrInside(path, $0)
            } ?? (raw.hasPrefix("~/") ? home : nil)
            return allowed(path, boundary: boundary) ? [URL(fileURLWithPath: path).standardizedFileURL.path] : []
        }
        guard wildcardIndices.count == 1, let index = wildcardIndices.first,
            components[index].contains(where: { $0.isLetter || $0.isNumber })
        else { return [] }
        let parent = URL(fileURLWithPath: "/" + components[..<index].joined(separator: "/")).standardizedFileURL.path
        guard let allowedRoot = libraryRoots.reversed().first(where: { ProtectedLocations.isSameOrInside(parent, $0) }),
            CoreTree.canonicalPath(parent) == expectedLibraryPath(parent),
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
    var receiptRunner: AppReceiptService.Runner = AppReceiptService.run

    private struct Candidate {
        let url: URL
        let confidence: LeftoverConfidence
        let kind: LeftoverKind
        let reason: String
        let detail: String
        let directory: Bool
    }

    private static let stopWords: Set<String> = [
        "app", "mac", "pro", "helper", "data", "test", "notes", "mail", "music", "photos", "system", "tools", "utils",
        "client", "server", "apple", "inc", "ltd", "llc", "com", "net", "org", "group", "software", "application",
    ]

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

    private static func stem(_ name: String) -> String {
        let suffixes = [".plist", ".savedstate", ".binarycookies", ".log", ".cache"]
        if let suffix = suffixes.first(where: { name.lowercased().hasSuffix($0) }) {
            return String(name.dropLast(suffix.count))
        }
        return name
    }

    private func zapPaths(for rule: ZapRuleCatalog.Rule) -> [String] {
        rule.trash.flatMap {
            ZapRuleCatalog.expandedPaths(for: $0, home: home, systemLibraryRoot: systemLibraryRoot,
                selfBundle: selfBundle, auditLogURL: auditLogURL)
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
        let exclusiveReceipts = app.pkgReceiptIDs.filter { id in
            AppReceiptService.validPkgID(id) && !allApps.contains {
                CoreTree.canonicalPath($0.path) != appPath && $0.pkgReceiptIDs.contains(id)
            }
        }
        return AppUninstallPlan(app: app, leftovers: scan(app: app, allApps: allApps, rule: rule,
            includeReceiptFiles: includeReceiptFiles), pkgReceiptIDs: Array(Set(exclusiveReceipts)).sorted(),
            caskToken: app.caskToken, bundledUninstallerPath: app.bundledUninstallerPath, matchedZapRule: rule != nil)
    }

    private func scan(
        app: AppRecord, allApps: [AppRecord], rule: ZapRuleCatalog.Rule?, includeReceiptFiles: Bool
    ) -> [AppLeftoverItem] {
        let fm = FileManager.default
        let userRoot = home + "/Library"
        let locations = userLibraryKinds.map { (userRoot + "/" + $0.0, $0.1) }
            + systemLibraryKinds.map { (systemLibraryRoot + "/" + $0.0, $0.1) }
        let standardRoots = locations.map(\.0) + [userRoot, systemLibraryRoot, receiptsRoot]
        let protectedRoots = Set(standardRoots.map { CoreTree.canonicalPath($0).lowercased() })
        let appPath = CoreTree.canonicalPath(app.path)
        let others = allApps.filter { CoreTree.canonicalPath($0.path) != appPath }
        let allAppPaths = [appPath] + others.map { CoreTree.canonicalPath($0.path) }
        let team = app.teamID.lowercased()
        let teammates = team.isEmpty ? [] : others.filter { $0.teamID.lowercased() == team }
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
            guard let attributes = try? fm.attributesOfItem(atPath: original.path),
                let type = attributes[.type] as? FileAttributeType, type == .typeDirectory || type == .typeRegular
            else { return }
            let canonical = CoreTree.canonicalPath(original.path)
            let url = URL(fileURLWithPath: canonical).standardizedFileURL
            guard !protectedRoots.contains(canonical.lowercased()),
                !allAppPaths.contains(where: {
                    ProtectedLocations.isSameOrInside(canonical, $0) || ProtectedLocations.isSameOrInside($0, canonical)
                }),
                TrashService.rejection(for: original, home: home, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil,
                TrashService.rejection(for: url, home: home, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil
            else { return }
            let shared = sharedTeam(path: original.path) || (canonical != original.path && sharedTeam(path: canonical))
            let candidate = Candidate(url: url, confidence: shared ? .low : confidence, kind: kind,
                reason: shared ? "sharedTeam" : reason, detail: shared ? teamNames : detail, directory: type == .typeDirectory)
            if let prior = candidates[canonical] {
                if prior.reason == "sharedTeam" { return }
                if !shared && candidate.confidence >= prior.confidence { return }
            }
            candidates[canonical] = candidate
        }

        for (directory, kind) in locations {
            let root = directory.hasPrefix(userRoot + "/") ? userRoot : systemLibraryRoot
            let rootParent = (root as NSString).deletingLastPathComponent
            let expected = CoreTree.canonicalPath(rootParent) + "/" + (root as NSString).lastPathComponent
                + String(directory.dropFirst(root.count))
            // Skip Library folders that redirect scans to a different location.
            guard CoreTree.canonicalPath(directory) == expected,
                let children = try? fm.contentsOfDirectory(atPath: directory)
            else { continue }
            for child in children {
                let path = directory + "/" + child
                let leaf = child.lowercased()
                let name = Self.normalizedName(Self.stem(child))
                if Self.matchesBundleID(app.bundleID, name: child) {
                    add(path, .high, kind, "bundleID", app.bundleID)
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
        for id in usableReceipts {
            let sharing = others.filter { $0.pkgReceiptIDs.contains(id) }
            for ext in ["plist", "bom"] {
                let path = receiptsRoot + "/" + id + "." + ext
                let confidence: LeftoverConfidence = sharing.isEmpty ? .high : .low
                add(path, confidence, .pkgReceipt, sharing.isEmpty ? "receipt" : "sharedReceipt",
                    sharing.isEmpty ? id : Set(sharing.map(\.name)).sorted().joined(separator: ", "))
            }
        }
        if includeReceiptFiles {
            let reader = AppReceiptService(home: home, selfBundle: selfBundle, auditLogURL: auditLogURL, runner: receiptRunner)
            for id in usableReceipts where !others.contains(where: { $0.pkgReceiptIDs.contains(id) }) {
                for path in reader.receiptPaths(for: [id]) { add(path, .medium, .other, "receiptFile", id) }
            }
        }

        // An already-matched parent must not put a shared child back into the
        // default selection by swallowing the child's low-confidence row.
        for (path, item) in candidates.filter({ $0.value.reason == "sharedTeam" }) {
            var parent = (path as NSString).deletingLastPathComponent
            while parent != "/" && !parent.isEmpty {
                if let ancestor = candidates[parent], ancestor.directory, ancestor.confidence != .low {
                    candidates[parent] = Candidate(url: ancestor.url, confidence: .low, kind: ancestor.kind,
                        reason: item.reason, detail: item.detail, directory: true)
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
            AppLeftoverItem(path: item.url.path, name: item.url.lastPathComponent,
                sizeBytes: AppInventoryService.allocatedSize(of: item.url), confidence: item.confidence, kind: item.kind,
                reasonKey: "leftover.reason.\(item.reason)", reasonDetail: item.detail,
                requiresAdmin: TrashService.mayRequireElevation(for: item.url))
        }.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence { return lhs.confidence < rhs.confidence }
            if lhs.sizeBytes != rhs.sizeBytes { return lhs.sizeBytes > rhs.sizeBytes }
            return lhs.path < rhs.path
        }
    }
}
