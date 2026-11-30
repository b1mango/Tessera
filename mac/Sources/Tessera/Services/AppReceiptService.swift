import Foundation

/// Casks can stage their apps in the Caskroom or move them into `/Applications`.
/// Only verified artifact installation paths match a cask token + Homebrew prefix;
/// unrelated manual copies in another folder (such as `~/Applications`) never match
/// by filename alone.
struct HomebrewCaskInfo: Sendable {
    struct Entry: Sendable, Hashable {
        var token: String
        var brewPrefix: String
    }

    static let defaultCaskrooms = ["/opt/homebrew/Caskroom", "/usr/local/Caskroom"].map { URL(fileURLWithPath: $0) }

    private var entriesByPath: [String: Set<Entry>] = [:]
    private var artifactNames: Set<String> = []
    var appNames: Set<String> { artifactNames }

    init(
        caskrooms: [URL] = Self.defaultCaskrooms,
        applicationsRoot: URL = URL(fileURLWithPath: "/Applications")
    ) {
        let fm = FileManager.default
        let appsDir = applicationsRoot.standardizedFileURL.path
        for room in caskrooms {
            let brewPrefix = room.standardizedFileURL.deletingLastPathComponent().path
            let directories = (try? fm.contentsOfDirectory(at: room, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for directory in directories.sorted(by: { $0.path < $1.path }) {
                let token = directory.lastPathComponent
                guard AppReceiptService.validCaskToken(token),
                    (try? directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                    let entries = fm.enumerator(at: directory, includingPropertiesForKeys: nil)
                else { continue }
                let entry = Entry(token: token, brewPrefix: brewPrefix)
                for case let item as URL in entries {
                    if item.pathExtension.lowercased() == "app" {
                        add(name: item.lastPathComponent, paths: [item], entry: entry)
                        entries.skipDescendants()
                    } else if item.path.contains("/.metadata/"), item.pathExtension == "json",
                        let data = try? Data(contentsOf: item),
                        let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                        let artifacts = metadata["artifacts"] as? [[String: Any]]
                    {
                        for artifact in artifacts {
                            guard let name = (artifact["app"] as? [String])?.first else { continue }
                            let target = artifact["target"] as? String
                            let installed = Self.resolvedInstallURL(artifact: target ?? name, applicationsDir: appsDir)
                            add(name: ((target ?? name) as NSString).lastPathComponent, paths: [installed], entry: entry)
                        }
                    } else if item.path.contains("/.metadata/"), item.pathExtension == "rb",
                        let text = try? String(contentsOf: item, encoding: .utf8)
                    {
                        let pattern = #"(?m)^\h*app\h+["']([^"'\n]+\.app)["'](?:,\h*target:\h*["']([^"'\n]+\.app)["'])?"#
                        let matches = (try? NSRegularExpression(pattern: pattern))?.matches(
                            in: text, range: NSRange(text.startIndex..., in: text)) ?? []
                        for match in matches {
                            let range = Range(match.range(at: 2), in: text) ?? Range(match.range(at: 1), in: text)
                            guard let range else { continue }
                            let raw = String(text[range])
                            let installed = Self.resolvedInstallURL(artifact: raw, applicationsDir: appsDir)
                            add(name: (raw as NSString).lastPathComponent, paths: [installed], entry: entry)
                        }
                    }
                }
            }
        }
    }

    private static func resolvedInstallURL(artifact raw: String, applicationsDir: String) -> URL {
        if raw.hasPrefix("/") {
            return URL(fileURLWithPath: raw).standardizedFileURL
        }
        let leaf = (raw as NSString).lastPathComponent
        return URL(fileURLWithPath: applicationsDir).appendingPathComponent(leaf).standardizedFileURL
    }

    private mutating func add(name: String, paths: [URL], entry: Entry) {
        guard name.lowercased().hasSuffix(".app") else { return }
        artifactNames.insert(name)
        for path in paths {
            let std = path.standardizedFileURL.path
            entriesByPath[std, default: []].insert(entry)
            let resolved = path.resolvingSymlinksInPath().standardizedFileURL.path
            entriesByPath[resolved, default: []].insert(entry)
            let canonical = CoreTree.canonicalPath(std)
            entriesByPath[canonical, default: []].insert(entry)
        }
    }

    /// Returns the unambiguous `(token, brewPrefix)` ONLY when `appURL` matches a
    /// verified installed/staged cask artifact path.
    func entry(for appURL: URL) -> Entry? {
        let std = appURL.standardizedFileURL.path
        let resolved = appURL.resolvingSymlinksInPath().standardizedFileURL.path
        let canonical = CoreTree.canonicalPath(std)
        for key in [canonical, resolved, std] {
            if let matches = entriesByPath[key], matches.count == 1 {
                return matches.first
            }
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
        func safePathKey(_ raw: String) -> String {
            let std = URL(fileURLWithPath: raw).standardizedFileURL.path
            if !hasFullDiskAccess && ProtectedLocations.intersects(std, home: home) {
                return std
            }
            return CoreTree.canonicalPath(std)
        }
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
            let receipt = Receipt(id: id, prefix: canonicalPrefix)
            let bom = file.deletingPathExtension().appendingPathExtension("bom")
            if (try? bom.resourceValues(forKeys: Set(keys)).isRegularFile) == true,
                let result = try? AppReceiptService.run("/usr/bin/lsbom", ["-s", bom.path]), result.status == 0
            {
                // An app path in the BOM is stronger evidence than the receipt name.
                // The first .app component is the installed bundle, not an embedded helper.
                var payloadApps = Set<String>()
                for line in String(decoding: result.output, as: UTF8.self).split(whereSeparator: \.isNewline) {
                    guard let path = AppReceiptService.payloadPath(String(line), under: prefix) else { continue }
                    let components = URL(fileURLWithPath: path).pathComponents
                    if let end = components.firstIndex(where: { $0.lowercased().hasSuffix(".app") }) {
                        let appPath = NSString.path(withComponents: Array(components[...end]))
                        payloadApps.insert(safePathKey(appPath))
                    }
                }
                if !payloadApps.isEmpty {
                    bomAppsByReceiptID[id, default: []].formUnion(payloadApps)
                    for app in payloadApps {
                        byPath[app, default: []].insert(id)
                    }
                    continue
                }
            }
            byBundleID[id.lowercased(), default: []].append(receipt)
            if !packageName.isEmpty { byAppName[packageName, default: []].append(receipt) }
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
            if !hasFullDiskAccess && ProtectedLocations.intersects(prefix, home: home) {
                continue
            }
            let resolvedPrefix = CoreTree.canonicalPath(prefix)
            for line in String(decoding: files.output, as: UTF8.self).split(whereSeparator: \.isNewline) {
                guard let path = Self.payloadPath(String(line), under: prefix) else { continue }
                let url = URL(fileURLWithPath: path).standardizedFileURL
                // Filter protected and user-content paths BEFORE touching the filesystem.
                if !hasFullDiskAccess
                    && (ProtectedLocations.intersects(url.path, home: home)
                        || AppInventoryService.leadsIntoProtectedLocation(url, home: home))
                {
                    continue
                }
                if AppLeftoverService.isUserContentPath(url.path, home: home) {
                    continue
                }
                guard let attributes = try? fm.attributesOfItem(atPath: url.path),
                    let type = attributes[.type] as? FileAttributeType, type == .typeRegular || type == .typeSymbolicLink
                else { continue }
                guard ProtectedLocations.isSameOrInside(CoreTree.canonicalPath(url.deletingLastPathComponent().path), resolvedPrefix),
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
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let error = process.terminationStatus == 0 ? "" : String(decoding: output, as: UTF8.self)
        return CommandOutput(status: process.terminationStatus, output: output, error: error)
    }
}
