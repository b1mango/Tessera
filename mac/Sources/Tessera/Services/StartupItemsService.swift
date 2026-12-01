import AppKit
import Darwin
import Foundation

enum StartupItemCategory: String, Sendable, CaseIterable, Identifiable {
    case userLaunchAgent, systemLaunchAgent, systemLaunchDaemon, privilegedHelper, loginItem, systemExtension

    var id: String { rawValue }
    var title: String { L10n.string("startup.category.\(rawValue)") }
}

enum StartupItemHealth: String, Sendable, CaseIterable, Comparable {
    case broken, disabled, active, systemManaged

    var title: String { L10n.string("startup.health.\(rawValue)") }

    private var rank: Int {
        switch self {
        case .broken: 0
        case .disabled: 1
        case .active: 2
        case .systemManaged: 3
        }
    }

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

struct StartupItem: Sendable, Identifiable, Hashable {
    var id: String { "\(category.rawValue):\(path)" }
    var label: String
    var name: String
    let category: StartupItemCategory
    var health: StartupItemHealth
    let path: String
    var executablePath: String?
    var programArguments: [String]
    var owningAppName: String?
    var owningAppPath: String?
    var runAtLoad: Bool
    var keepAlive: Bool
    var isApple: Bool
    var requiresAdmin: Bool
    var sizeBytes: UInt64
    var reasonKey: String
    var reasonDetail: String?
    var fileIdentity: FileIdentity?
    var associatedBundleIDs: [String] = []
    fileprivate var isTesseraProtected = false
    fileprivate var trashPathApproved = false

    var canTrash: Bool {
        let filename = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return trashPathApproved && !isApple && !isTesseraProtected
            && !StartupItemsService.isAppleItem(label: label, executable: executablePath)
            && !StartupItemsService.isAppleItem(label: filename, executable: nil)
            && !AppOrphanService.isTesseraIdentifier(label) && !AppOrphanService.isTesseraIdentifier(filename)
            && category != .loginItem && category != .systemExtension
    }

    var reasonText: String {
        if let reasonDetail { return L10n.format(reasonKey, reasonDetail) }
        return L10n.string(reasonKey)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.label == rhs.label && lhs.name == rhs.name && lhs.category == rhs.category
            && lhs.health == rhs.health && lhs.path == rhs.path
            && lhs.executablePath == rhs.executablePath && lhs.programArguments == rhs.programArguments
            && lhs.owningAppName == rhs.owningAppName && lhs.owningAppPath == rhs.owningAppPath
            && lhs.runAtLoad == rhs.runAtLoad && lhs.keepAlive == rhs.keepAlive
            && lhs.isApple == rhs.isApple && lhs.requiresAdmin == rhs.requiresAdmin
            && lhs.sizeBytes == rhs.sizeBytes && lhs.reasonKey == rhs.reasonKey
            && lhs.reasonDetail == rhs.reasonDetail && lhs.fileIdentity == rhs.fileIdentity
            && lhs.associatedBundleIDs == rhs.associatedBundleIDs
            && lhs.isTesseraProtected == rhs.isTesseraProtected
            && lhs.trashPathApproved == rhs.trashPathApproved
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(label)
        hasher.combine(health)
        hasher.combine(canTrash)
    }
}

struct StartupItemsService: Sendable {
    var home = FileManager.default.homeDirectoryForCurrentUser.path
    var systemLibraryRoot = "/Library"
    var userLaunchAgentsDirectory: String?
    var systemLaunchAgentsDirectory: String?
    var launchDaemonsDirectory: String?
    var privilegedHelperToolsDirectory: String?
    var systemExtensionsDatabasePath: String?
    var selfBundle = Bundle.main.bundleURL
    var auditLogURL: URL? = OperationLog().fileURL
    var hasFullDiskAccess = true

    static let loginItemsSettingsURL = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!

    @MainActor static func openLoginItemsSettings() {
        NSWorkspace.shared.open(loginItemsSettingsURL)
    }

    func scanLaunchdItems(installedApps: [AppRecord], paths: LibraryScanPaths) -> [StartupItem] {
        let userLibrary = ZapRuleCatalog.joinPath(paths.home, "Library")
        let systemLibrary = LibraryScanPaths.standardized(systemLibraryRoot)
        let launchRoots: [(String?, String, String, StartupItemCategory)] = [
            (userLaunchAgentsDirectory, userLibrary, "LaunchAgents", .userLaunchAgent),
            (systemLaunchAgentsDirectory, systemLibrary, "LaunchAgents", .systemLaunchAgent),
            (launchDaemonsDirectory, systemLibrary, "LaunchDaemons", .systemLaunchDaemon),
        ]
        var items: [StartupItem] = []
        for (override, library, name, category) in launchRoots {
            if Task.isCancelled { return items }
            let directory = LibraryScanPaths.standardized(override ?? ZapRuleCatalog.joinPath(library, name))
            for path in paths.children(of: directory, under: override == nil ? library : directory).sorted()
            where (path as NSString).pathExtension.lowercased() == "plist" {
                if Task.isCancelled { return items }
                guard let plist = paths.plist(at: path, under: directory) else { continue }
                items.append(launchItem(at: path, category: category, plist: plist, apps: installedApps, paths: paths))
            }
        }
        return items
    }

    func scan(installedApps: [AppRecord]) -> [StartupItem] {
        let home = LibraryScanPaths.standardized(home)
        let paths = LibraryScanPaths(home: home, hasFullDiskAccess: hasFullDiskAccess)
        let systemLibrary = LibraryScanPaths.standardized(systemLibraryRoot)
        var items = scanLaunchdItems(installedApps: installedApps, paths: paths)
        var launchReferences: [(target: String, item: StartupItem)] = []
        for item in items {
            // Only use launchd's actual resolved executable target plus parsed
            // wrapper operands; when `Program` is set, `ProgramArguments[0]` is
            // merely argv[0] and must never be treated as a second executable.
            var targets = [item.executablePath].compactMap { $0 }
            if let executable = item.executablePath, Self.wrappers.contains(executable) {
                targets.append(contentsOf: Self.wrapperPaths(item.programArguments.dropFirst(), executable: executable))
            }
            for target in targets where paths.canInspect(target, recursively: true) {
                launchReferences.append((CoreTree.canonicalPath(target), item))
            }
        }

        let helpers = LibraryScanPaths.standardized(privilegedHelperToolsDirectory
            ?? ZapRuleCatalog.joinPath(systemLibrary, "PrivilegedHelperTools"))
        for path in paths.children(of: helpers, under: privilegedHelperToolsDirectory == nil ? systemLibrary : helpers) {
            if Task.isCancelled { return sorted(items) }
            guard paths.canInspect(path, recursively: true), let info = LibraryScanPaths.metadata(path) else { continue }
            let fileType = info.st_mode & S_IFMT
            let isBundleDir = fileType == S_IFDIR && (path as NSString).pathExtension.lowercased() == "bundle"
            guard fileType == S_IFREG || isBundleDir else { continue }
            let label = (path as NSString).lastPathComponent
            let canonicalHelper = CoreTree.canonicalPath(path)
            let referencers = launchReferences.compactMap { ref -> StartupItem? in
                if ref.target == canonicalHelper { return ref.item }
                if isBundleDir && ProtectedLocations.isSameOrInside(ref.target, canonicalHelper) { return ref.item }
                return nil
            }
            let primaryRef = referencers.first { $0.health != .broken } ?? referencers.first
            let activeRef = referencers.first { $0.health != .broken }
            let owner = owningApp(for: label, in: installedApps)
            let isApple =
                Self.isAppleItem(label: label, executable: path)
                || owner?.isApple == true
                || referencers.contains(where: \.isApple)
            let isTessera =
                AppOrphanService.isTesseraIdentifier(label)
                || AppOrphanService.isTesseraIdentifier(owner?.bundleID ?? "")
                || referencers.contains(where: { $0.isTesseraProtected || AppOrphanService.isTesseraIdentifier($0.label) })
            let hasVerifiedOwner = activeRef != nil || owner != nil
            let broken = !hasVerifiedOwner
            let identity = FileIdentity.capture(atPath: path)
            var item = StartupItem(
                label: label, name: label, category: .privilegedHelper, health: broken ? .broken : .active,
                path: path, executablePath: path, programArguments: [],
                owningAppName: owner?.name ?? primaryRef?.owningAppName,
                owningAppPath: owner?.path ?? primaryRef?.owningAppPath,
                runAtLoad: false, keepAlive: false, isApple: isApple, requiresAdmin: true,
                sizeBytes: paths.allocatedSize(of: path),
                reasonKey: broken ? "startup.reason.unownedHelper" : "startup.reason.helper", reasonDetail: nil,
                fileIdentity: identity,
                isTesseraProtected: isTessera)
            // Keep bundle directories and helpers with unconfirmed ownership strictly
            // read-only so active SMAppService or non-standard helpers are never broken.
            item.trashPathApproved =
                !isBundleDir
                && hasVerifiedOwner
                && identity != nil
                && identity?.isSymlink == false
                && identity?.isDirectory == false
                && trashPathApproved(path, paths: paths)
            items.append(item)
        }

        // Scan embedded LoginItems across installed apps concurrently.
        final class LoginItemsCollector: @unchecked Sendable {
            private let lock = NSLock()
            var collected: [StartupItem] = []
            func append(_ item: StartupItem) { lock.withLock { collected.append(item) } }
        }
        let loginCollector = LoginItemsCollector()
        LibraryScanPaths.parallelForEach(count: installedApps.count, minParallel: 8) { idx in
            let app = installedApps[idx]
            guard paths.canInspect(app.path) else { return }
            let bundle = CoreTree.canonicalPath(app.path)
            let directory = ZapRuleCatalog.joinPath(bundle, "Contents/Library/LoginItems")
            for path in paths.children(of: directory, under: bundle) where (path as NSString).pathExtension.lowercased() == "app" {
                guard paths.canInspect(path, recursively: true), let info = LibraryScanPaths.metadata(path),
                    info.st_mode & S_IFMT == S_IFDIR
                else { continue }
                let plist = paths.bundleInfo(at: path) ?? [:]
                let label = nonempty(plist["CFBundleIdentifier"]) ?? (path as NSString).lastPathComponent
                let name = nonempty(plist["CFBundleDisplayName"]) ?? nonempty(plist["CFBundleName"])
                    ?? ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                var executable: String?
                if let bundleExecutable = nonempty(plist["CFBundleExecutable"]), !bundleExecutable.contains("/") {
                    executable = bundleProgram("Contents/MacOS/\(bundleExecutable)", in: path, paths: paths)
                }
                loginCollector.append(StartupItem(
                    label: label, name: name, category: .loginItem, health: .active, path: path,
                    executablePath: executable, programArguments: [], owningAppName: app.name, owningAppPath: app.path,
                    runAtLoad: false, keepAlive: false, isApple: app.isApple || Self.isAppleItem(label: label, executable: executable),
                    requiresAdmin: false, sizeBytes: paths.allocatedSize(of: path),
                    reasonKey: "startup.reason.loginItem", reasonDetail: nil))
            }
        }
        items.append(contentsOf: loginCollector.collected)

        let database = LibraryScanPaths.standardized(systemExtensionsDatabasePath
            ?? ZapRuleCatalog.joinPath(systemLibrary, "SystemExtensions/db.plist"))
        let databaseRoot = systemExtensionsDatabasePath == nil ? systemLibrary : (database as NSString).deletingLastPathComponent
        if let plist = paths.plist(at: database, under: databaseRoot), let entries = plist["extensions"] as? [Any] {
            var usedPaths: Set<String> = []
            for case let entry as [String: Any] in entries {
                if Task.isCancelled { break }
                guard let identifier = nonempty(entry["identifier"]) else { continue }
                let team = nonempty(entry["teamID"])
                let origin = nonempty(entry["originPath"]).flatMap { $0.hasPrefix("/") ? LibraryScanPaths.standardized($0) : nil }
                let state = nonempty(entry["state"]) ?? (entry["state"] as? NSNumber)?.stringValue
                let staged = ((entry["stagedBundleURL"] as? [String: Any])?["relative"] as? String)
                    .flatMap { URL(string: $0) }.flatMap { $0.isFileURL ? LibraryScanPaths.standardized($0.path) : nil }
                let owner = origin.flatMap { path in
                    installedApps.first { ProtectedLocations.isSameOrInside(path, $0.path) }
                } ?? owningApp(for: identifier, in: installedApps)
                // Multiple versions can share an origin. Prefer the staged bundle
                // for subsequent records and use a registry key if there is no path.
                let registryKey = database + "#" + [team, identifier, nonempty(entry["uniqueID"])].compactMap { $0 }.joined(separator: ":")
                guard let path = [origin, staged, registryKey].compactMap({ $0 }).first(where: { usedPaths.insert($0).inserted }) else { continue }
                let size = (path as NSString).pathExtension.lowercased() == "systemextension" && paths.isUnredirected(path, under: path)
                    ? paths.allocatedSize(of: path) : 0
                let detail = [team, state].compactMap { $0 }.joined(separator: " · ")
                items.append(StartupItem(
                    label: identifier, name: identifier, category: .systemExtension, health: .systemManaged,
                    path: path, executablePath: nil, programArguments: [], owningAppName: owner?.name,
                    owningAppPath: owner?.path, runAtLoad: false, keepAlive: false,
                    isApple: Self.isAppleItem(label: identifier, executable: origin) || owner?.isApple == true,
                    requiresAdmin: true, sizeBytes: size,
                    reasonKey: detail.isEmpty ? "startup.reason.systemExtension" : "startup.reason.systemExtensionDetail",
                    reasonDetail: detail.isEmpty ? nil : detail))
            }
        }
        return sorted(items)
    }

    private func launchItem(
        at path: String, category: StartupItemCategory, plist: [String: Any], apps: [AppRecord], paths: LibraryScanPaths
    ) -> StartupItem {
        let filename = (path as NSString).lastPathComponent
        let label = nonempty(plist["Label"]) ?? (filename as NSString).deletingPathExtension
        let arguments = plist["ProgramArguments"] as? [String] ?? []
        let associatedIDs = (plist["AssociatedBundleIdentifiers"] as? [String]) ?? [nonempty(plist["AssociatedBundleIdentifiers"])].compactMap { $0 }
        let associatedApps = associatedIDs.flatMap { id in apps.filter { $0.bundleID.caseInsensitiveCompare(id) == .orderedSame } }
        var owner = associatedApps.first ?? owningApp(for: label, in: apps)
        var executable = nonempty(plist["Program"]) ?? nonempty(arguments.first)
        var missing: String?
        var unverified = false
        if let relative = nonempty(plist["BundleProgram"]) {
            executable = nil
            let candidateApps = associatedApps.isEmpty ? [owner].compactMap { $0 } : associatedApps
            for app in candidateApps {
                if !paths.canInspect(app.path) {
                    unverified = true
                    continue
                }
                let bundle = CoreTree.canonicalPath(app.path)
                if let target = bundleProgram(relative, in: bundle, paths: paths) {
                    executable = target
                    owner = app
                    break
                }
                if !paths.canInspect(ZapRuleCatalog.joinPath(bundle, relative), recursively: true) { unverified = true }
            }
            if executable == nil && !unverified {
                if associatedIDs.isEmpty && candidateApps.isEmpty {
                    // Without AssociatedBundleIdentifiers or a matched owner bundle,
                    // we cannot locate the host bundle reliably; do not report broken.
                    unverified = true
                } else {
                    missing = relative
                }
            }
        } else if let target = executable, target.hasPrefix("/") {
            let resolved = LibraryScanPaths.standardized(target)
            executable = resolved
            if paths.canInspect(target, recursively: true) {
                if FileManager.default.fileExists(atPath: target) {
                    // Preserve the configured wrapper for argument inspection and
                    // resolve other paths for ownership and system classification.
                    if !Self.wrappers.contains(resolved) { executable = CoreTree.canonicalPath(target) }
                } else {
                    missing = resolved
                }
            } else {
                unverified = true
            }
            if missing == nil && Self.wrappers.contains(resolved) {
                let operands = arguments.dropFirst()
                for argument in Self.wrapperPaths(operands, executable: resolved) {
                    if Task.isCancelled { break }
                    if !paths.canInspect(argument, recursively: true) {
                        unverified = true
                    } else if !FileManager.default.fileExists(atPath: argument) {
                        missing = argument
                        break
                    }
                }
            }
        } else if executable == nil {
            missing = label
        }

        if owner == nil, let executable, executable.hasPrefix("/") {
            owner = apps.first { ProtectedLocations.isSameOrInside(executable, $0.path) }
        }
        let isApple = Self.isAppleItem(label: label, executable: executable)
            || Self.isAppleItem(label: filename, executable: nil)
            || associatedIDs.contains { Self.isAppleItem(label: $0, executable: nil) }
            || associatedApps.contains(where: \.isApple)
            || owner?.isApple == true
        let disabled = (plist["Disabled"] as? Bool) == true
        let status: (StartupItemHealth, String, String?)
        if let missing, !(isApple && nonempty(plist["BundleProgram"]) != nil) {
            status = (.broken, "startup.reason.missingExecutable", missing)
        } else if disabled {
            status = (.disabled, "startup.reason.disabled", nil)
        } else if unverified {
            status = (.active, "startup.reason.protectedExecutable", nil)
        } else {
            status = (.active, "startup.reason.configured", nil)
        }
        let keepAlive = (plist["KeepAlive"] as? Bool) ?? ((plist["KeepAlive"] as? [String: Any])?.isEmpty == false)
        let isTessera =
            AppOrphanService.isTesseraIdentifier(label)
            || AppOrphanService.isTesseraIdentifier((filename as NSString).deletingPathExtension)
            || associatedIDs.contains(where: AppOrphanService.isTesseraIdentifier)
            || AppOrphanService.isTesseraIdentifier(owner?.bundleID ?? "")
        let identity = FileIdentity.capture(atPath: path)
        var item = StartupItem(
            label: label, name: owner?.name ?? label, category: category, health: status.0, path: path,
            executablePath: executable, programArguments: arguments, owningAppName: owner?.name, owningAppPath: owner?.path,
            runAtLoad: (plist["RunAtLoad"] as? Bool) == true, keepAlive: keepAlive, isApple: isApple,
            requiresAdmin: category != .userLaunchAgent, sizeBytes: paths.allocatedSize(of: path),
            reasonKey: status.1, reasonDetail: status.2,
            fileIdentity: identity,
            associatedBundleIDs: associatedIDs,
            isTesseraProtected: isTessera)
        item.trashPathApproved =
            identity != nil
            && identity?.isSymlink == false
            && identity?.isDirectory == false
            && trashPathApproved(path, paths: paths)
        return item
    }

    private static let wrappers: Set<String> = ["/bin/sh", "/bin/bash", "/usr/bin/env", "/usr/bin/open"]

    private static func wrapperPaths(_ arguments: ArraySlice<String>, executable: String) -> [String] {
        func isAbsolutePath(_ value: String) -> Bool {
            value.hasPrefix("/") && value.rangeOfCharacter(from: .controlCharacters) == nil
        }
        let shell = executable == "/bin/sh" || executable == "/bin/bash"
        if shell {
            var operands = arguments
            while let flag = operands.first, flag.hasPrefix("-") || flag == "+o", flag != "-" {
                operands.removeFirst()
                if flag == "--" { break }
                // A `-c` operand is inline code. `-s` reads standard input.
                if !flag.hasPrefix("--") && (flag.contains("c") || flag.contains("s")) { return [] }
                if flag == "-o" || flag == "+o" || flag == "--rcfile" || flag == "--init-file" {
                    if !operands.isEmpty { operands.removeFirst() }
                }
            }
            // The first script operand may have no file extension.
            if let script = operands.first, isAbsolutePath(script) { return [script] }
            return []
        }
        if executable == "/usr/bin/env" {
            var operands = arguments
            while let first = operands.first {
                if first == "--" {
                    operands.removeFirst()
                    break
                }
                if first.hasPrefix("-") && first != "-" {
                    operands.removeFirst()
                    if first == "-u" || first == "-C" || first == "-S" || first == "-P" {
                        if !operands.isEmpty { operands.removeFirst() }
                    }
                    continue
                }
                if first.contains("=") && !first.hasPrefix("/") {
                    operands.removeFirst()
                    continue
                }
                break
            }
            guard let command = operands.first else { return [] }
            operands.removeFirst()
            var targets: [String] = []
            if isAbsolutePath(command) {
                targets.append(command)
            }
            let cmdName = (command as NSString).lastPathComponent.lowercased()
            let interpreters: Set<String> = [
                "sh", "bash", "zsh", "ksh", "fish", "python", "python3", "ruby", "perl", "node", "osascript",
            ]
            if interpreters.contains(cmdName) {
                while let flag = operands.first, flag.hasPrefix("-"), flag != "-" {
                    operands.removeFirst()
                    if flag == "--" { break }
                    if !flag.hasPrefix("--") && (flag.contains("c") || flag.contains("e")) { return targets }
                }
                if let script = operands.first, isAbsolutePath(script) {
                    targets.append(script)
                }
            }
            return targets
        }
        let operands = arguments.prefix { $0 != "--args" }
        return operands.filter { isAbsolutePath($0) && ($0 as NSString).pathExtension.lowercased() == "app" }
    }

    private func bundleProgram(_ relative: String, in bundle: String, paths: LibraryScanPaths) -> String? {
        guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
        let path = LibraryScanPaths.standardized(ZapRuleCatalog.joinPath(bundle, relative))
        guard paths.isUnredirected(path, under: bundle),
            let info = LibraryScanPaths.metadata(path), info.st_mode & S_IFMT == S_IFREG
        else { return nil }
        return path
    }

    fileprivate static func isAppleItem(label: String, executable: String?) -> Bool {
        if label.lowercased().hasPrefix("com.apple.") { return true }
        guard let executable, executable.hasPrefix("/") else { return false }
        return ProtectedLocations.isSameOrInside(executable, "/System") || ProtectedLocations.isSameOrInside(executable, "/usr")
    }

    private func trashPathApproved(_ path: String, paths: LibraryScanPaths) -> Bool {
        !paths.isExcludedData(path) && paths.canInspect(path, recursively: true)
            && TrashService.rejection(for: URL(fileURLWithPath: path), home: paths.home, selfBundle: selfBundle, auditLogURL: auditLogURL) == nil
    }

    private func owningApp(for label: String, in apps: [AppRecord]) -> AppRecord? {
        let label = label.lowercased()
        return apps.filter {
            let id = $0.bundleID.lowercased()
            return !id.isEmpty && (label == id || label.hasPrefix(id + ".") || label.hasPrefix(id + "-"))
        }.sorted {
            $0.bundleID.count == $1.bundleID.count ? $0.path < $1.path : $0.bundleID.count > $1.bundleID.count
        }.first
    }

    private func nonempty(_ value: Any?) -> String? {
        guard let value = value as? String, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !value.utf8.contains(0)
        else { return nil }
        return value
    }

    private func sorted(_ items: [StartupItem]) -> [StartupItem] {
        items.sorted {
            if $0.health != $1.health { return $0.health < $1.health }
            if $0.category != $1.category { return $0.category.rawValue < $1.category.rawValue }
            if $0.label != $1.label { return $0.label < $1.label }
            return $0.path < $1.path
        }
    }
}
