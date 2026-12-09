import Foundation

/// Casks can stage their apps in the Caskroom or move them into an `appdir`.
/// Brew execution is ONLY enabled when a cask's exact installed artifact path
/// is verified (either staged inside the Caskroom, an explicit absolute `target`,
/// or a JSON metadata `config` with explicit/default `appdir`) AND the cask owns
/// a single `.app` artifact (so uninstalling one app never silently deletes
/// sibling apps from a multi-app cask).
struct HomebrewCaskInfo: Sendable {
    struct Entry: Sendable, Hashable {
        var token: String
        var brewPrefix: String
        /// True when the cask owns >1 `.app` artifact (single-app `brew uninstall`
        /// must stay disabled so sibling apps are not silently removed).
        var isMultiApp: Bool
        /// True when `appdir`/staged path is proven (safe for `brew uninstall --cask`).
        var isVerifiedInstallPath: Bool

        var isBrewUninstallable: Bool { !isMultiApp && isVerifiedInstallPath }
    }

    static let defaultCaskrooms = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"].map { URL(fileURLWithPath: $0) }

    private var entriesByPath: [String: Set<Entry>] = [:]
    private var artifactNames: Set<String> = []
    var appNames: Set<String> { artifactNames }

    init(
        caskrooms: [URL] = Self.defaultCaskrooms,
        applicationsRoot: URL = URL(fileURLWithPath: "/Applications"),
        canReadPath: (@Sendable (String, String) -> Bool)? = nil,
        canInspectTarget: (@Sendable (String) -> Bool)? = nil,
        resolveTargetPaths: Bool = true
    ) {
        let fm = FileManager.default
        let defaultAppsDir = applicationsRoot.standardizedFileURL.path
        for room in caskrooms {
            if Task.isCancelled { return }
            let roomPath = room.standardizedFileURL.path
            if let canReadPath, !canReadPath(roomPath, roomPath) { continue }
            let brewPrefix = room.standardizedFileURL.deletingLastPathComponent().path
            let directories = (try? fm.contentsOfDirectory(at: room, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for directory in directories.sorted(by: { $0.path < $1.path }) {
                if Task.isCancelled { return }
                let token = directory.lastPathComponent
                let dirPath = directory.standardizedFileURL.path
                guard AppReceiptService.validCaskToken(token),
                    let dirInfo = LibraryScanPaths.metadata(dirPath),
                    dirInfo.st_mode & S_IFMT == S_IFDIR,
                    canReadPath?(dirPath, roomPath) ?? true,
                    let entries = fm.enumerator(at: directory, includingPropertiesForKeys: nil)
                else { continue }

                var stagedApps: [URL] = []
                var metadataApps: [(name: String, relativeTarget: String, verifiedPath: String?)] = []
                var distinctStagedKeys = Set<String>()
                var distinctMetadataKeys = Set<String>()

                for case let item as URL in entries {
                    if Task.isCancelled { return }
                    let itemPath = item.standardizedFileURL.path
                    guard let itemInfo = LibraryScanPaths.metadata(itemPath),
                        canReadPath?(itemPath, roomPath) ?? true
                    else {
                        entries.skipDescendants()
                        continue
                    }
                    let isRegularFile = itemInfo.st_mode & S_IFMT == S_IFREG
                    if item.pathExtension.lowercased() == "app" {
                        stagedApps.append(item)
                        distinctStagedKeys.insert(itemPath)
                        entries.skipDescendants()
                    } else if isRegularFile, item.path.contains("/.metadata/"), item.pathExtension == "json",
                        let data = try? Data(contentsOf: item),
                        let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                        let artifacts = metadata["artifacts"] as? [[String: Any]]
                    {
                        let configuredAppdir = resolveTargetPaths ? Self.configuredAppdir(from: metadata) : nil
                        for artifact in artifacts {
                            guard let parsed = Self.parseJSONAppArtifact(artifact) else { continue }
                            let rawTarget = parsed.target ?? (parsed.source as NSString).lastPathComponent
                            let name = (rawTarget as NSString).lastPathComponent
                            guard name.lowercased().hasSuffix(".app"),
                                !rawTarget.split(separator: "/").contains(".."),
                                !rawTarget.split(separator: "/").contains(".")
                            else { continue }
                            if !resolveTargetPaths {
                                artifactNames.insert(name)
                                continue
                            }
                            // Build pure standardized string paths without calling `URL(fileURLWithPath:)`
                            // so Foundation never stats a protected target path on disk.
                            let verifiedPath: String?
                            let targetKey: String
                            if rawTarget.hasPrefix("/") {
                                let std = LibraryScanPaths.standardized(rawTarget)
                                verifiedPath = std
                                targetKey = std
                            } else if let appdir = configuredAppdir {
                                // Preserve relative subdirectories (e.g. `Vendor/Tool.app`
                                // under `/Applications` -> `/Applications/Vendor/Tool.app`).
                                let std = LibraryScanPaths.standardized(ZapRuleCatalog.joinPath(appdir, rawTarget))
                                verifiedPath = std
                                targetKey = std
                            } else {
                                // Without explicit/default `config.appdir` or absolute target,
                                // we cannot distinguish `/Applications` from a custom `--appdir`.
                                verifiedPath = nil
                                targetKey = rawTarget
                            }
                            distinctMetadataKeys.insert(targetKey)
                            metadataApps.append((name, rawTarget, verifiedPath))
                        }
                    } else if isRegularFile, item.path.contains("/.metadata/"), item.pathExtension == "rb",
                        let text = try? String(contentsOf: item, encoding: .utf8)
                    {
                        let pattern = #"(?m)^\h*app\h+["']([^"'\n]+\.app)["'](?:,\h*target:\h*["']([^"'\n]+\.app)["'])?"#
                        let matches = (try? NSRegularExpression(pattern: pattern))?.matches(
                            in: text, range: NSRange(text.startIndex..., in: text)) ?? []
                        for match in matches {
                            let targetRange = Range(match.range(at: 2), in: text)
                            let sourceRange = Range(match.range(at: 1), in: text)
                            let raw = String(text[targetRange ?? sourceRange!])
                            let name = (raw as NSString).lastPathComponent
                            guard name.lowercased().hasSuffix(".app"),
                                !raw.split(separator: "/").contains(".."),
                                !raw.split(separator: "/").contains(".")
                            else { continue }
                            if !resolveTargetPaths {
                                artifactNames.insert(name)
                                continue
                            }
                            let verifiedPath = raw.hasPrefix("/") ? LibraryScanPaths.standardized(raw) : nil
                            let targetKey = verifiedPath ?? raw
                            distinctMetadataKeys.insert(targetKey)
                            metadataApps.append((name, raw, verifiedPath))
                        }
                    }
                }

                let isMultiApp = distinctMetadataKeys.count > 1 || distinctStagedKeys.count > 1
                for staged in stagedApps {
                    let entry = Entry(
                        token: token,
                        brewPrefix: brewPrefix,
                        isMultiApp: isMultiApp,
                        isVerifiedInstallPath: true
                    )
                    add(
                        name: staged.lastPathComponent,
                        paths: resolveTargetPaths ? [staged.standardizedFileURL.path] : [],
                        entry: entry,
                        canInspectTarget: canInspectTarget
                    )
                }
                for item in metadataApps {
                    artifactNames.insert(item.name)
                    guard resolveTargetPaths else { continue }
                    if let verifiedPath = item.verifiedPath {
                        let entry = Entry(
                            token: token,
                            brewPrefix: brewPrefix,
                            isMultiApp: isMultiApp,
                            isVerifiedInstallPath: true
                        )
                        add(
                            name: item.name,
                            paths: [verifiedPath],
                            entry: entry,
                            canInspectTarget: canInspectTarget
                        )
                    } else {
                        // Record for display/source classification under defaultAppsDir ONLY
                        // as `isVerifiedInstallPath: false` so `brew uninstall --cask` is NOT offered.
                        let fallback = LibraryScanPaths.standardized(
                            ZapRuleCatalog.joinPath(
                                defaultAppsDir,
                                item.relativeTarget.hasPrefix("/") ? item.name : item.relativeTarget
                            )
                        )
                        let entry = Entry(
                            token: token,
                            brewPrefix: brewPrefix,
                            isMultiApp: isMultiApp,
                            isVerifiedInstallPath: false
                        )
                        add(
                            name: item.name,
                            paths: [fallback],
                            entry: entry,
                            canInspectTarget: canInspectTarget
                        )
                    }
                }
            }
        }
    }

    private static func configuredAppdir(from metadata: [String: Any]) -> String? {
        guard let config = metadata["config"] as? [String: Any] else { return nil }
        if let explicit = config["explicit"] as? [String: Any],
            let dir = explicit["appdir"] as? String,
            dir.hasPrefix("/")
        {
            return dir
        }
        if let defaults = config["default"] as? [String: Any],
            let dir = defaults["appdir"] as? String,
            dir.hasPrefix("/")
        {
            return dir
        }
        return nil
    }

    private static func parseJSONAppArtifact(_ artifact: [String: Any]) -> (source: String, target: String?)? {
        guard let rawApp = artifact["app"] as? [Any], let source = rawApp.first as? String else { return nil }
        if let dict = rawApp.dropFirst().first as? [String: Any], let target = dict["target"] as? String {
            return (source, target)
        }
        if let target = artifact["target"] as? String {
            return (source, target)
        }
        return (source, nil)
    }

    private mutating func add(
        name: String,
        paths: [String],
        entry: Entry,
        canInspectTarget: (@Sendable (String) -> Bool)? = nil
    ) {
        guard name.lowercased().hasSuffix(".app") else { return }
        artifactNames.insert(name)
        for std in paths {
            entriesByPath[std, default: []].insert(entry)
            if canInspectTarget?(std) ?? true {
                let resolved = URL(fileURLWithPath: std, isDirectory: true)
                    .resolvingSymlinksInPath().standardizedFileURL.path
                entriesByPath[resolved, default: []].insert(entry)
                let canonical = CoreTree.canonicalPath(std)
                entriesByPath[canonical, default: []].insert(entry)
            }
        }
    }

    /// Returns the unambiguous entry ONLY when `appURL` matches a recorded artifact path.
    /// Callers MUST check `entry.isBrewUninstallable` before enabling `brew uninstall --cask`.
    func entry(for appURL: URL) -> Entry? {
        let std = appURL.standardizedFileURL.path
        let resolved = appURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonical = CoreTree.canonicalPath(std)
        for key in [canonical, resolved, std] {
            guard let matches = entriesByPath[key], !matches.isEmpty else { continue }
            // Prefer verified entries if both a verified and unverified record exist for the same token.
            let tokens = Set(matches.map(\.token))
            guard tokens.count == 1 else { return nil }
            let prefixes = Set(matches.map(\.brewPrefix))
            guard prefixes.count == 1 else { return nil }
            return matches.first(where: \.isVerifiedInstallPath) ?? matches.first
        }
        return nil
    }

    func token(for appURL: URL) -> String? {
        entry(for: appURL)?.token
    }
}

/// Batch index. Each candidate receipt and BOM is read once for a scan while
/// respecting Full Disk Access boundaries and preserving complete BOM app ownership.
struct PkgReceiptIndex: Sendable {
    private struct Receipt: Sendable {
        let id: String
        let prefix: String
    }

    private var byBundleID: [String: [Receipt]] = [:]
    private var byAppName: [String: [Receipt]] = [:]
    private var byPath: [String: Set<String>] = [:]
    /// All `.app` paths listed in each BOM (including apps outside scanned roots).
    private var bomAppsByReceiptID: [String: Set<String>] = [:]

    init(
        directory: URL = AppReceiptService.defaultReceiptsRoot,
        appURLs: [URL]? = nil,
        hasFullDiskAccess: Bool = true,
        home: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) {
        let keys = [URLResourceKey.isRegularFileKey]
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        let searchApps = appURLs?.flatMap { url -> [String] in
            let std = url.standardizedFileURL.path
            if !hasFullDiskAccess && ProtectedLocations.intersects(std, home: home) {
                return [std]
            }
            return [std, CoreTree.canonicalPath(std)]
        }
        @Sendable func safePathKey(_ raw: String) -> String {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            if !hasFullDiskAccess && ProtectedLocations.intersects(std, home: home) {
                return std
            }
            return CoreTree.canonicalPath(std)
        }
        struct CandidateReceipt: Sendable {
            let id: String
            let prefix: String
            let canonicalPrefix: String
            let packageName: String
            let bomPath: String?
        }
        var candidates: [CandidateReceipt] = []
        for file in files where file.pathExtension == "plist" {
            guard (try? file.resourceValues(forKeys: Set(keys)).isRegularFile) == true,
                let data = try? Data(contentsOf: file), let plist = AppReceiptService.plist(data),
                let id = plist["PackageIdentifier"] as? String, AppReceiptService.validPkgID(id),
                id == file.deletingPathExtension().lastPathComponent,
                let prefix = AppReceiptService.installPath(volume: "/", location: plist["InstallPrefixPath"] as? String ?? "")
            else { continue }
            let canonicalPrefix = safePathKey(prefix)
            if let searchApps, !searchApps.contains(where: { ProtectedLocations.isSameOrInside($0, canonicalPrefix) }) {
                continue
            }
            let filename = (plist["PackageFileName"] as? String ?? "") as NSString
            let packageName = (filename.lastPathComponent as NSString).deletingPathExtension.lowercased()
            let bom = file.deletingPathExtension().appendingPathExtension("bom")
            let bomPath = ((try? bom.resourceValues(forKeys: Set(keys)).isRegularFile) == true) ? bom.path : nil
            candidates.append(
                CandidateReceipt(
                    id: id, prefix: prefix, canonicalPrefix: canonicalPrefix,
                    packageName: packageName, bomPath: bomPath
                ))
        }

        // Run `lsbom` concurrently across matching BOMs (reduces ~1.7s serial exec to <100ms).
        final class BOMAccumulator: @unchecked Sendable {
            private let lock = NSLock()
            var payloadAppsByIndex: [Int: Set<String>] = [:]
            func set(_ index: Int, apps: Set<String>) {
                lock.withLock { payloadAppsByIndex[index] = apps }
            }
        }
        let accumulator = BOMAccumulator()
        let snapshotCandidates = candidates
        let bomIndices = snapshotCandidates.indices.filter { snapshotCandidates[$0].bomPath != nil }
        LibraryScanPaths.parallelForEach(count: bomIndices.count, minParallel: 2) { pos in
            let index = bomIndices[pos]
            let candidate = snapshotCandidates[index]
            guard let bomPath = candidate.bomPath,
                let result = try? AppReceiptService.run("/usr/bin/lsbom", ["-s", bomPath]),
                result.status == 0
            else { return }
            var payloadApps = Set<String>()
            var seenRawApps = Set<Substring>()
            let outputString = String(decoding: result.output, as: UTF8.self)
            for line in outputString.split(whereSeparator: \.isNewline) {
                // Fast-path skip lines that cannot reference an `.app` bundle.
                guard line.range(of: ".app", options: .caseInsensitive) != nil else { continue }
                if !line.contains("..") {
                    // Find the first path component ending in `.app` and deduplicate BEFORE
                    // allocating URLs or calling `realpath` (cuts ~150k lines to ~10 lookups).
                    var endIdx: Substring.Index?
                    var segStart = line.startIndex
                    while segStart < line.endIndex {
                        let slash = line[segStart...].firstIndex(of: "/") ?? line.endIndex
                        let seg = line[segStart..<slash]
                        if seg.count >= 4 && seg.suffix(4).lowercased() == ".app" {
                            endIdx = slash
                            break
                        }
                        if slash == line.endIndex { break }
                        segStart = line.index(after: slash)
                    }
                    if let endIdx {
                        let rawApp = line[..<endIdx]
                        guard seenRawApps.insert(rawApp).inserted else { continue }
                        if let path = AppReceiptService.payloadPath(String(rawApp), under: candidate.prefix) {
                            payloadApps.insert(safePathKey(path))
                        }
                        continue
                    }
                }
                guard let path = AppReceiptService.payloadPath(String(line), under: candidate.prefix) else { continue }
                let components = URL(fileURLWithPath: path).pathComponents
                if let end = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) {
                    let appPath = NSString.path(withComponents: Array(components[...end]))
                    payloadApps.insert(safePathKey(appPath))
                }
            }
            if !payloadApps.isEmpty {
                accumulator.set(index, apps: payloadApps)
            }
        }

        for (index, candidate) in candidates.enumerated() {
            if let payloadApps = accumulator.payloadAppsByIndex[index], !payloadApps.isEmpty {
                bomAppsByReceiptID[candidate.id, default: []].formUnion(payloadApps)
                for app in payloadApps {
                    byPath[app, default: []].insert(candidate.id)
                }
                continue
            }
            let receipt = Receipt(id: candidate.id, prefix: candidate.canonicalPrefix)
            byBundleID[candidate.id.lowercased(), default: []].append(receipt)
            if !candidate.packageName.isEmpty { byAppName[candidate.packageName, default: []].append(receipt) }
        }
    }

    func receiptIDs(for appURL: URL, bundleID: String) -> [String] {
        let path = CoreTree.canonicalPath(appURL.path)
        let std = appURL.standardizedFileURL.path
        let parent = (path as NSString).deletingLastPathComponent
        let name = appURL.deletingPathExtension().lastPathComponent.lowercased()
        var matches = (byPath[path] ?? []).union(byPath[std] ?? [])
        // Name-only fallback is limited to the install directory of that app.
        for receipt in (byBundleID[bundleID.lowercased()] ?? []) + (byAppName[name] ?? [])
        where receipt.prefix == parent || receipt.prefix == path
        {
            matches.insert(receipt.id)
        }
        return matches.sorted()
    }

    /// Receipt IDs whose BOM owns at least one OTHER `.app` bundle besides `appURL`
    /// (even if that other app lives outside the scanned `/Applications` roots).
    func sharedReceiptIDs(for appURL: URL, receiptIDs: [String]) -> Set<String> {
        let path = CoreTree.canonicalPath(appURL.path)
        let std = appURL.standardizedFileURL.path
        var shared = Set<String>()
        for id in receiptIDs {
            guard let bomApps = bomAppsByReceiptID[id] else { continue }
            let others = bomApps.filter { $0 != path && $0 != std }
            if !others.isEmpty {
                shared.insert(id)
            }
        }
        return shared
    }
}

struct AppReceiptService: Sendable {
    struct CommandOutput: Sendable {
        var status: Int32
        var output: Data
        var error: String
    }

    typealias Runner = @Sendable (String, [String]) throws -> CommandOutput
    static let defaultReceiptsRoot = URL(fileURLWithPath: "/var/db/receipts", isDirectory: true)
    static let pkgutil = "/usr/sbin/pkgutil"

    var home = FileManager.default.homeDirectoryForCurrentUser.path
    var selfBundle = Bundle.main.bundleURL
    var auditLogURL: URL? = OperationLog().fileURL
    var hasFullDiskAccess = true
    var receiptsRoot = AppReceiptService.defaultReceiptsRoot.path
    var runner: Runner = Self.run

    // \z anchors at the absolute end, including after a possible trailing newline.
    static func validPkgID(_ id: String) -> Bool {
        id != "." && id != ".." && id.range(of: #"\A[A-Za-z0-9._-]+\z"#, options: .regularExpression) != nil
            && !id.hasPrefix("-")  // Never allow another pkgutil option as the operand.
    }

    static func validCaskToken(_ token: String) -> Bool {
        token.range(of: #"\A[a-z0-9][a-z0-9@._+\-]*\z"#, options: .regularExpression) != nil
    }

    static func plist(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)) as? [String: Any]
    }

    private static func safeComponents(_ path: String) -> Bool {
        !path.split(separator: "/").contains("..") && !path.utf8.contains(0)
    }

    static func installPath(volume: String, location: String) -> String? {
        guard volume.hasPrefix("/"), safeComponents(volume), safeComponents(location) else { return nil }
        return URL(fileURLWithPath: volume).appendingPathComponent(location).standardizedFileURL.path
    }

    static func payloadPath(_ entry: String, under prefix: String) -> String? {
        guard !entry.isEmpty, !entry.hasPrefix("/"), safeComponents(entry) else { return nil }
        return URL(fileURLWithPath: prefix).appendingPathComponent(entry).standardizedFileURL.path
    }

    /// Only called on demand. Do not return receipt-listed directories because
    /// they may contain files installed by a different package or by the user.
    func receiptPaths(for pkgIDs: [String]) -> [String] {
        var paths = Set<String>()
        let fm = FileManager.default
        for id in Set(pkgIDs).sorted() where Self.validPkgID(id) {
            guard let info = try? runner(Self.pkgutil, ["--pkg-info-plist", id]), info.status == 0,
                let metadata = Self.plist(info.output), metadata["pkgid"] as? String == id,
                let volume = metadata["volume"] as? String, let location = metadata["install-location"] as? String,
                let prefix = Self.installPath(volume: volume, location: location),
                let files = try? runner(Self.pkgutil, ["--files", id]), files.status == 0
            else { continue }
            // Check prefix itself with `contains` (not `intersects`) so root `/`
            // packages still enumerate safe `/Library/...` payloads without FDA,
            // while each individual payload path below is checked with `intersects`.
            if !hasFullDiskAccess && ProtectedLocations.contains(prefix, home: home) {
                continue
            }
            let resolvedPrefix = CoreTree.canonicalPath(prefix)
            for line in String(decoding: files.output, as: UTF8.self).split(whereSeparator: \.isNewline) {
                guard let path = Self.payloadPath(String(line), under: prefix) else { continue }
                let url = URL(fileURLWithPath: path).standardizedFileURL
                // Filter protected, user-content, and receipt database paths BEFORE touching disk.
                if !hasFullDiskAccess
                    && (ProtectedLocations.intersects(url.path, home: home)
                        || AppInventoryService.leadsIntoProtectedLocation(url, home: home))
                {
                    continue
                }
                if AppLeftoverService.isUserContentPath(url.path, home: home)
                    || AppLeftoverService.isReceiptDatabasePath(url.path, receiptsRoot: receiptsRoot)
                {
                    continue
                }
                guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                    let type = attributes[.type] as? FileAttributeType, type == .typeRegular || type == .typeSymbolicLink
                else { continue }
                let canonical = CoreTree.canonicalPath(url.path)
                guard !AppLeftoverService.isReceiptDatabasePath(canonical, receiptsRoot: receiptsRoot),
                    ProtectedLocations.isSameOrInside(CoreTree.canonicalPath(url.deletingLastPathComponent().path), resolvedPrefix),
                    TrashService.rejection(for: url, home: home, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil
                else { continue }
                paths.insert(url.path)
            }
        }
        return paths.sorted()
    }

    static func isUninstaller(_ url: URL, requirePrefix: Bool = false) -> Bool {
        let name = url.deletingPathExtension().lastPathComponent.lowercased()
        let ext = url.pathExtension.lowercased()
        return (ext == "app" || (!requirePrefix && ext == "command"))
            && (requirePrefix ? name.hasPrefix("uninstall") : name.contains("uninstall"))
    }

    private static func normalizedProductName(_ text: String) -> String {
        String(
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
                .filter { $0.isLetter || $0.isNumber }
        )
    }

    /// Checks whether a sibling `Uninstall*.app` clearly belongs to `appURL`
    /// rather than a different product living in the same vendor folder.
    private static func siblingUninstallerMatchesApp(uninstaller: URL, app: URL, siblingAppCount: Int) -> Bool {
        if siblingAppCount == 1 { return true }
        let appNorm = normalizedProductName(app.deletingPathExtension().lastPathComponent)
        guard appNorm.count >= 2 else { return false }
        var stem = uninstaller.deletingPathExtension().lastPathComponent
        for prefix in ["uninstaller", "uninstall", "remove"] {
            if stem.lowercased().hasPrefix(prefix) {
                stem = String(stem.dropFirst(prefix.count))
                break
            }
        }
        let targetNorm = normalizedProductName(stem)
        return !targetNorm.isEmpty && targetNorm == appNorm
    }

    static func bundledUninstaller(for appURL: URL, applicationsRoot: URL = URL(fileURLWithPath: "/Applications")) -> String? {
        let app = appURL.resolvingSymlinksInPath().standardizedFileURL
        let appPath = CoreTree.canonicalPath(app.path)
        let fm = FileManager.default
        func find(
            in directory: URL,
            expectedPath: String,
            sibling: Bool = false,
            siblingAppCount: Int = 1
        ) -> String? {
            guard CoreTree.canonicalPath(directory.path) == expectedPath,
                let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            else { return nil }
            return children.sorted { $0.path < $1.path }.first { url in
                let canonical = CoreTree.canonicalPath(url.path)
                let joined = expectedPath == "/" ? "/" + url.lastPathComponent : expectedPath + "/" + url.lastPathComponent
                guard canonical != appPath, canonical == joined,
                    isUninstaller(url, requirePrefix: sibling),
                    !sibling || siblingUninstallerMatchesApp(uninstaller: url, app: app, siblingAppCount: siblingAppCount),
                    let attributes = try? fm.attributesOfItem(atPath: url.path)
                else { return false }
                let expected: FileAttributeType = url.pathExtension.lowercased() == "app" ? .typeDirectory : .typeRegular
                return attributes[.type] as? FileAttributeType == expected
            }.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        }
        for subfolder in ["Contents/Resources", "Contents/MacOS"] {
            if let path = find(in: app.appendingPathComponent(subfolder), expectedPath: appPath + "/" + subfolder) {
                return path
            }
        }
        let parent = app.deletingLastPathComponent()
        let root = CoreTree.canonicalPath(applicationsRoot.path)
        let vendor = parent.lastPathComponent
        guard CoreTree.canonicalPath(parent.deletingLastPathComponent().path) == root, parent.pathExtension.lowercased() != "app",
            !["utilities", "setapp"].contains(vendor.lowercased())
        else { return nil }
        let expectedVendor = root == "/" ? "/" + vendor : root + "/" + vendor
        let siblings = (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        let nonUninstallerAppCount = siblings.filter {
            $0.pathExtension.lowercased() == "app" && !isUninstaller($0, requirePrefix: true)
        }.count
        return find(in: parent, expectedPath: expectedVendor, sibling: true, siblingAppCount: nonUninstallerAppCount)
    }

    static func run(_ executable: String, _ arguments: [String]) throws -> CommandOutput {
        try run(executable, arguments, timeoutSeconds: 20)
    }

    static func run(_ executable: String, _ arguments: [String], timeoutSeconds: TimeInterval) throws -> CommandOutput {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        // Drain a single pipe before waiting, including when a command writes
        // more than the pipe buffer on stderr. Successful read commands emit data only.
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()

        // Guard against a wedged subprocess (e.g. hung tccd/pkgutil) blocking indefinitely.
        final class TimeoutFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            func mark() { lock.withLock { value = true } }
            var timedOut: Bool { lock.withLock { value } }
        }
        let flag = TimeoutFlag()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            flag.mark()
            if process.isRunning {
                process.terminate()
            }
        }
        timer.resume()
        defer { timer.cancel() }

        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if flag.timedOut {
            return CommandOutput(status: -1, output: output, error: "Command timed out after \(Int(timeoutSeconds))s")
        }
        let error = process.terminationStatus == 0 ? "" : String(decoding: output, as: UTF8.self)
        return CommandOutput(status: process.terminationStatus, output: output, error: error)
    }
}
