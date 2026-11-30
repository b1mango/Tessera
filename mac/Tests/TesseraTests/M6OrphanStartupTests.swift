import Foundation
import Testing

@testable import Tessera

private struct M6Fixture {
    let tree: TemporaryTree

    init() throws { tree = try TemporaryTree("tessera-m6") }

    var home: String { url("Home").path }
    var systemLibrary: String { url("System/Library").path }

    func url(_ path: String) -> URL {
        URL(fileURLWithPath: ZapRuleCatalog.joinPath(tree.canonicalPath, path))
    }

    @discardableResult
    func file(_ path: String, bytes: Int = 8_192) throws -> URL {
        try tree.file(path, bytes: bytes)
        return url(path)
    }

    @discardableResult
    func plist(_ path: String, _ values: [String: Any], format: PropertyListSerialization.PropertyListFormat = .xml) throws -> URL {
        let url = url(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: values, format: format, options: 0).write(to: url)
        return url
    }

    func link(_ path: String, to destination: URL) throws {
        let link = url(path)
        try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: destination)
    }

    func bundle(_ path: String, id: String, extra: [String: Any] = [:]) throws {
        var plist = extra
        plist["CFBundleIdentifier"] = id
        try self.plist(path + "/Contents/Info.plist", plist)
    }

    func app(_ path: String, id: String, name: String = "Installed", teamID: String = "") throws -> AppRecord {
        try bundle(path, id: id)
        return AppRecord(
            path: url(path).path, name: name, sizeBytes: 0, version: "1", bundleID: id,
            minOS: "14.0", publisher: "", certificate: "", signingKind: .developerID, teamID: teamID,
            installDate: nil, modifiedDate: nil, lastUsedDate: nil, installSource: .manual,
            architecture: .appleSilicon, isSystemLocation: false)
    }

    func orphan(rules: [ZapRuleCatalog.Rule] = [], fda: Bool = true) -> AppOrphanService {
        AppOrphanService(
            home: home, systemLibraryRoot: systemLibrary, zapCatalog: .init(rules: rules), auditLogURL: nil,
            hasFullDiskAccess: fda, runningBundleIDsProvider: { [] }, isBundleIDRegistered: { _ in false },
            systemAppRoots: [], caskrooms: [], cellarRoots: [])
    }

    func startup(fda: Bool = true) -> StartupItemsService {
        StartupItemsService(home: home, systemLibraryRoot: systemLibrary, auditLogURL: nil, hasFullDiskAccess: fda)
    }
}

private func zap(_ token: String, paths: [String], ids: [String] = [], names: [String] = []) -> ZapRuleCatalog.Rule {
    .init(token: token, bundleIDs: ids, appNames: names, trash: paths, pkgutil: [], launchctl: [])
}

@Suite("M6 read-only orphan and startup services")
struct M6OrphanStartupTests {
    @Test func findsOrphansAndDeduplicatesNestedZapMatches() throws {
        let fixture = try M6Fixture()
        let preferences = try fixture.file("Home/Library/Preferences/COM.OldVendor.DeletedApp.plist")
        let cache = try fixture.file("Home/Library/Caches/com.oldvendor.deletedapp/a", bytes: 64_000).deletingLastPathComponent()
        let savedState = try fixture.file("Home/Library/Saved Application State/com.oldvendor.deletedapp.savedState/windows").deletingLastPathComponent()
        let http = try fixture.file("Home/Library/HTTPStorages/com.oldvendor.deletedapp.binarycookies")
        let zapPath = try fixture.file("Home/Library/Application Support/Zap Product/Subdir/Cache Data").deletingLastPathComponent().deletingLastPathComponent()
        let system = try fixture.file("System/Library/Preferences/org.no-longer.installed.plist")
        try fixture.file("Home/Library/Preferences/com.twosegments.plist")
        try fixture.file("Home/Library/Caches/not-a-bundle/cache")
        try fixture.file("Home/Library/Caches/com.und_er.invalid/cache")
        let rule = zap("zap-product", paths: [
            "~/Library/Application Support/Zap Product/Subdir/*Data", "~/Library/Application Support/Zap Product",
            "~/Library/Caches/com.oldvendor.deletedapp",
        ])
        let report = fixture.orphan(rules: [rule]).scan(installedApps: [])
        let expected: [String: LeftoverKind] = [
            preferences.path: .preferences, cache.path: .caches, savedState.path: .savedState,
            http.path: .httpStorages, zapPath.path: .zapRule, system.path: .preferences,
        ]
        #expect(report.items.count == expected.count)
        #expect(Dictionary(uniqueKeysWithValues: report.items.map { ($0.path, $0.kind) }) == expected)
        #expect(report.items.first?.path == cache.path)
        #expect(report.totalBytes == report.items.reduce(0) { $0 + $1.sizeBytes })
        #expect(report.items == report.items.sorted { $0.sizeBytes == $1.sizeBytes ? $0.path < $1.path : $0.sizeBytes > $1.sizeBytes })
        #expect(report.items.filter(\.requiresAdmin).map(\.path) == [system.path])
        #expect(report.items.allSatisfy { $0.id == $0.path && $0.modifiedDate != nil && !$0.defaultSelected })
        #expect(report.items.first { $0.path == zapPath.path }?.reasonText.contains("zap-product") == true)
        #expect(report.items.first { $0.path == preferences.path }?.identifier == "com.oldvendor.deletedapp")
        #expect(!report.skippedProtectedLocations)
    }

    @Test func protectsInstalledBundlesEmbeddedComponentsSystemAppsAndRunningIDs() throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Applications/Installed.app", id: "com.vendor.installed", name: "Other Product", teamID: "TEAMABC123")
        let embedded = [
            ("Library/LoginItems/Login.app", "com.vendor.installed.helper"),
            ("PlugIns/Plugin.appex", "net.plugins.component"), ("XPCServices/Service.xpc", "org.worker.component"),
            ("Helpers/Helper.app", "org.helpers.component"), ("Frameworks/Nested.app", "org.framework.component"),
        ]
        for (path, id) in embedded { try fixture.bundle("Applications/Installed.app/Contents/" + path, id: id) }
        try fixture.bundle("SystemApps/VisibleOnlyInSystem.app", id: "com.systemfixture.installed")
        try fixture.bundle("CustomLocation/Running.app", id: "com.vendor.running")
        let protected = embedded.map(\.1) + [
            "com.vendor.installed", "com.vendor.installed.helper.settings", "group.com.vendor.installed",
            "group.com.vendor.installed.shared", "TEAMABC123.com.other.app", "com.vendor.other-product.settings",
            "com.vendor.running", "com.vendor.running.helper", "com.systemfixture.installed", "com.injected.extra",
        ]
        for id in protected { try fixture.file("Home/Library/Preferences/\(id).plist") }
        let unrelated = try fixture.file("Home/Library/Preferences/com.vendor.removed.plist")
        var scanner = fixture.orphan()
        scanner.systemAppRoots = [fixture.url("SystemApps").path]
        scanner.runningBundleIDsProvider = { ["com.vendor.running"] }
        scanner.extraBundleIDs = ["COM.INJECTED.EXTRA"]
        #expect(scanner.scan(installedApps: [app]).items.map(\.path) == [unrelated.path])
    }

    @Test func launchServicesProtectsCustomAppsAndIgnoresTrashAndMissingRegistrations() throws {
        let fixture = try M6Fixture()
        let live = fixture.url("Custom/Registered.app")
        let trash = fixture.url("Home/.Trash/Discarded.app")
        let alias = fixture.url("Custom/Alias.app")
        let gone = fixture.url("Custom/Missing.app")
        try fixture.bundle("Custom/Registered.app", id: "com.vendor.registered")
        try fixture.bundle("Home/.Trash/Discarded.app", id: "com.vendor.discarded")
        try fixture.link("Custom/Alias.app", to: trash)
        for id in ["registered", "registered.helper", "discarded", "missing"] {
            try fixture.file("Home/Library/Preferences/com.vendor.\(id).plist")
        }
        try fixture.file("Home/Library/Preferences/group.com.vendor.registered.plist")
        try fixture.file("Home/Library/Application Support/Registered Product/config")
        let rule = zap("registered-product", paths: ["~/Library/Application Support/Registered Product"], ids: ["com.vendor.registered"])
        var scanner = fixture.orphan(rules: [rule])
        scanner.isBundleIDRegistered = nil
        scanner.registeredApplicationURLsProvider = { id in
            switch id {
            case "com.vendor.registered": [gone, trash, live]
            case "com.vendor.discarded": [alias, trash]
            case "com.vendor.missing": [gone]
            default: []
            }
        }
        #expect(Set(scanner.scan(installedApps: []).items.map(\.identifier)) == ["com.vendor.discarded", "com.vendor.missing"])
    }

    @Test func protectsInstalledZapRulesAndSharedVendorPaths() throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Applications/Display Name.app", id: "com.vendor.product")
        for path in ["Display Name Data/config", "Vendor/Orphan", "com.vendor/Child", "com.other.livezap/config", "Run Product/config", "Cellar Product/config", "Cask Product/config", "Cask Artifact Data/config"] {
            try fixture.file("Home/Library/Application Support/" + path)
        }
        try fixture.plist("Caskroom/cask-token/1/Artifact.app/Contents/Info.plist", ["CFBundleIdentifier": "test.brew.artifact"])
        try fixture.file("Cellar/cellar-formula/1/bin/tool")
        let rules = [
            zap("different", paths: ["~/Library/Application Support/com.other.livezap"], names: ["Display Name.app"]),
            zap("uninstalled", paths: ["~/Library/Application Support/Display Name Data", "~/Library/Application Support/Vendor/Orphan", "~/Library/Application Support/com.vendor/Child"]),
            zap("run-product", paths: ["~/Library/Application Support/Run Product"], ids: ["com.running.product"]),
            zap("cellar-formula", paths: ["~/Library/Application Support/Cellar Product"]),
            zap("cask-token", paths: ["~/Library/Application Support/Cask Product"]),
            zap("different-artifact", paths: ["~/Library/Application Support/Cask Artifact Data"], names: ["Artifact.app"]),
        ]
        var scanner = fixture.orphan(rules: rules)
        scanner.runningBundleIDsProvider = { ["com.running.product"] }
        scanner.caskrooms = [fixture.url("Caskroom")]
        scanner.cellarRoots = [fixture.url("Cellar").path]
        #expect(scanner.scan(installedApps: [app]).items.isEmpty)
    }

    @Test func excludesSystemRuntimeTesseraUserContentAndPersistentData() throws {
        let fixture = try M6Fixture()
        for id in ["com.apple.mail", "org.apple.fixture", "net.apple.fixture", "group.com.apple.fixture", "system.vendor.fixture", "com.macromates.component", "org.freedesktop.component", "com.openssh.component", "com.b1mango.tessera", "com.b1mango.tessera.helper", "com.docker.docker"] {
            try fixture.file("Home/Library/Caches/\(id)/storage")
        }
        for path in ["Library/CloudStorage/com.user.data/content", "Documents/com.user.data/content", "Library/Containers/com.docker.docker/volume", ".android/keystore", ".docker/settings", "Library/DBeaverData/database", "Library/Caches/TesseraTestBundle/data", "Library/Caches/Operation Store/operations.jsonl"] {
            try fixture.file("Home/" + path)
        }
        let receipt = try fixture.file("var/db/receipts/com.fixture.receipt.plist")
        let rules = [zap("removed", paths: [
            "~/Library/CloudStorage/com.user.data", "~/Documents/com.user.data", "~/.android", "~/.docker",
            "~/Library/DBeaverData", "~/Library/Containers/com.docker.docker", "~/Library/Caches/TesseraTestBundle",
            "~/Library/Caches/Operation Store", receipt.path, "/var/db/receipts/com.fixture.receipt.plist",
        ])]
        var scanner = fixture.orphan(rules: rules)
        scanner.selfBundle = fixture.url("Home/Library/Caches/TesseraTestBundle")
        scanner.auditLogURL = fixture.url("Home/Library/Caches/Operation Store/operations.jsonl")
        #expect(scanner.scan(installedApps: []).items.isEmpty)
    }

    @Test func respectsFullDiskAccessAndRejectsAllLibrarySymlinks() throws {
        let fixture = try M6Fixture()
        let real = try fixture.file("Elsewhere/com.oldvendor.deletedapp/payload").deletingLastPathComponent().deletingLastPathComponent()
        try fixture.link("Home/Library/Preferences", to: real)
        try fixture.link("Home/Library/Caches/com.oldvendor.symlink", to: real.appendingPathComponent("com.oldvendor.deletedapp"))
        try fixture.link("System/Library", to: real)
        try fixture.file("Home/Library/Containers/com.oldvendor.container/payload")
        try fixture.file("Home/Library/Cookies/com.oldvendor.cookies.binarycookies")
        let cache = try fixture.file("Home/Library/Caches/com.oldvendor.cache/payload").deletingLastPathComponent()
        try fixture.link("Home/Library/Caches/com.oldvendor.cache/protected", to: fixture.url("Home/Library/Containers"))
        let rules = [zap("old", paths: ["~/Library/Cookies/com.oldvendor.cookies.binarycookies", "~/Library/Caches/com.oldvendor.symlink", "~/Library/Preferences/com.oldvendor.deletedapp"])]
        let report = fixture.orphan(rules: rules, fda: false).scan(installedApps: [])
        #expect(report.skippedProtectedLocations)
        #expect(report.items.map(\.path) == [cache.path])
        #expect(report.totalBytes == UInt64(8_192))
        let withAccess = fixture.orphan(rules: rules).scan(installedApps: [])
        #expect(!withAccess.skippedProtectedLocations)
        #expect(Set(withAccess.items.map(\.identifier)) == ["com.oldvendor.cache", "com.oldvendor.container", "old"])
        #expect(ZapRuleCatalog.joinPath("/", "Library") == "/Library")
        #expect(ZapRuleCatalog.expectedCanonicalPath(for: "/Library/Preferences", under: "/Library") == "/Library/Preferences")
    }

    @Test func processDiscoveryProtectsRunningNonGUIBundleOutsideApplications() throws {
        let fixture = try M6Fixture()
        let id = "com.tessera-fixture.running-helper"
        try fixture.bundle("Custom/Background.app", id: id)
        try fixture.file("Home/Library/Preferences/\(id).plist")
        let executable = fixture.url("Custom/Background.app/Contents/helper")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        signer.arguments = ["--force", "--sign", "-", executable.path]
        signer.standardOutput = FileHandle.nullDevice
        signer.standardError = FileHandle.nullDevice
        try signer.run()
        signer.waitUntilExit()
        try #require(signer.terminationStatus == 0)

        let process = Process()
        process.executableURL = executable
        process.arguments = ["30"]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        var scanner = fixture.orphan()
        scanner.runningBundleIDsProvider = nil
        #expect(scanner.scan(installedApps: []).items.isEmpty)
    }

    @Test func parsesXMLAndBinaryLaunchPlistsAndOrdersHealth() throws {
        let fixture = try M6Fixture()
        let executable = try fixture.file("Programs/worker")
        let missing = fixture.url("Programs/missing")
        let active = try fixture.plist("Home/Library/LaunchAgents/active.plist", [
            "Label": "com.fixture.active", "Program": executable.path,
            "ProgramArguments": [missing.path, "--flag"], "RunAtLoad": true, "KeepAlive": ["SuccessfulExit": false],
        ])
        try fixture.plist("System/Library/LaunchDaemons/broken.plist", [
            "Label": "com.fixture.broken", "ProgramArguments": [missing.path], "Disabled": true,
        ], format: .binary)
        try fixture.plist("System/Library/LaunchAgents/disabled.plist", [
            "Label": "com.fixture.disabled", "ProgramArguments": [executable.path, "--flag"], "KeepAlive": true, "Disabled": true,
        ], format: .binary)
        try fixture.plist("System/Library/LaunchDaemons/active.plist", ["Label": "com.fixture.daemon", "Program": executable.path, "KeepAlive": [:]])
        try fixture.file("System/Library/LaunchDaemons/malformed.plist")
        let items = fixture.startup().scan(installedApps: [])
        #expect(items.map(\.label) == ["com.fixture.broken", "com.fixture.disabled", "com.fixture.daemon", "com.fixture.active"])
        #expect(items.map(\.health) == [.broken, .disabled, .active, .active])
        #expect(items.map(\.category) == [.systemLaunchDaemon, .systemLaunchAgent, .systemLaunchDaemon, .userLaunchAgent])
        #expect(items.map(\.requiresAdmin) == [true, true, true, false])
        #expect(items.map(\.keepAlive) == [false, true, false, true])
        #expect(items.first?.reasonDetail == missing.path)
        let row = try #require(items.last)
        #expect(row.path == active.path && row.id == "userLaunchAgent:\(active.path)")
        #expect(row.executablePath == executable.path && row.programArguments == [missing.path, "--flag"])
        #expect(row.runAtLoad && row.canTrash)
        #expect(items.allSatisfy { $0.canTrash })
        #expect(items.first?.reasonText.contains(missing.path) == true)
    }

    @Test func resolvesBundleProgramsOnlyInsideAssociatedApps() throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Custom/Owner.app", id: "com.fixture.owner", name: "Owning App")
        let other = try fixture.app("Custom/Other.app", id: "com.fixture.other")
        let executable = try fixture.file("Custom/Owner.app/Contents/MacOS/worker")
        try fixture.link("Custom/Owner.app/Contents/MacOS/link", to: fixture.url("Outside/other"))
        try fixture.file("Outside/other")
        for (label, program, ids, disabled) in [
            ("active", "Contents/MacOS/worker", [other.bundleID, app.bundleID], false),
            ("disabled", "Contents/MacOS/worker", [app.bundleID.uppercased()], true),
            ("missing-app", "Contents/MacOS/worker", ["com.fixture.uninstalled"], false),
            ("missing-program", "Contents/MacOS/deleted", [app.bundleID], false),
            ("traversal", "../Owner.app/Contents/MacOS/worker", [app.bundleID], false),
            ("symlink", "Contents/MacOS/link", [app.bundleID], false),
        ] {
            try fixture.plist("Home/Library/LaunchAgents/\(label).plist", [
                "Label": label, "BundleProgram": program, "AssociatedBundleIdentifiers": ids, "Disabled": disabled,
            ])
        }
        let rows = Dictionary(uniqueKeysWithValues: fixture.startup().scan(installedApps: [app, other]).map { ($0.label, $0) })
        #expect(rows["active"]?.health == .active && rows["active"]?.executablePath == executable.path)
        #expect(rows["active"]?.owningAppName == app.name && rows["active"]?.owningAppPath == app.path)
        #expect(rows["disabled"]?.health == .disabled && rows["disabled"]?.executablePath == executable.path)
        for label in ["missing-app", "missing-program", "traversal", "symlink"] {
            #expect(rows[label]?.health == .broken && rows[label]?.executablePath == nil)
        }
    }

    @Test func diagnosesExplicitShellWrapperTargetsAndRespectsFDA() throws {
        let fixture = try M6Fixture()
        let script = try fixture.file("Programs/task.sh")
        let missing = fixture.url("Programs/missing.sh").path
        let extensionless = fixture.url("Programs/extensionless").path
        let protected = fixture.url("Home/Library/Containers/org.fixture.private/not-readable.sh").path
        try fixture.link("Programs/redirect", to: fixture.url("Home/Library/Containers"))
        let indirect = fixture.url("Programs/redirect/not-readable.sh").path
        let unsupported = fixture.url("Programs/NotAnExecutable.txt").path
        for (label, args) in [
            ("script", ["/bin/sh", script.path]), ("broken", ["/bin/bash", missing]),
            ("inline", ["/bin/sh", "-lc", missing + " --flag"]), ("relative", ["/usr/bin/env", "bash", "missing.sh"]),
            ("missing-app", ["/usr/bin/open", "-a", fixture.url("Custom/Absent.app").path]),
            ("document", ["/usr/bin/open", unsupported]), ("protected", ["/bin/sh", protected]),
            ("protected-executable", [indirect]), ("env-script", ["/usr/bin/env", "bash", missing]),
            ("extensionless", ["/bin/sh", "--", extensionless]), ("script-argument", ["/bin/bash", script.path, missing]),
        ] {
            try fixture.plist("Home/Library/LaunchAgents/\(label).plist", ["Label": label, "ProgramArguments": args])
        }
        try fixture.plist("Home/Library/Containers/agent.plist", ["Label": "hidden", "Program": script.path])
        var scanner = fixture.startup(fda: false)
        scanner.launchDaemonsDirectory = fixture.url("Home/Library/Containers").path
        let rows = Dictionary(uniqueKeysWithValues: scanner.scan(installedApps: []).map { ($0.label, $0) })
        #expect(rows["hidden"] == nil)
        for label in ["script", "inline", "relative", "document", "script-argument"] { #expect(rows[label]?.health == .active) }
        for label in ["broken", "missing-app", "env-script", "extensionless"] { #expect(rows[label]?.health == .broken) }
        for label in ["protected", "protected-executable"] {
            #expect(rows[label]?.health == .active && rows[label]?.reasonKey == "startup.reason.protectedExecutable")
        }
        #expect(fixture.startup().scan(installedApps: []).first { $0.label == "protected" }?.health == .broken)
    }

    @Test func identifiesOrphanHelpersAndProtectsAppleTesseraAndSymlinkedItems() throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Applications/Tool.app", id: "com.fixture.tool")
        let tessera = try fixture.app("Applications/Tessera.app", id: "com.b1mango.tessera")
        let bound = try fixture.file("System/Library/PrivilegedHelperTools/com.fixture.withdaemon")
        for label in ["com.fixture.tool.helper", "com.fixture.leftbehind", "com.apple.fixture", "com.b1mango.tessera.service"] {
            try fixture.file("System/Library/PrivilegedHelperTools/\(label)")
        }
        try fixture.link("System/Library/PrivilegedHelperTools/link", to: bound)
        let daemon = try fixture.plist("System/Library/LaunchDaemons/daemon.plist", ["Label": "com.fixture.daemon", "ProgramArguments": [bound.path]])
        try fixture.link("System/Library/LaunchDaemons/link.plist", to: daemon)
        let worker = try fixture.file("Programs/agent-worker")
        try fixture.plist("Home/Library/LaunchAgents/reserved.plist", ["Label": "com.apple.reserved", "Program": worker.path])
        try fixture.plist("Home/Library/LaunchAgents/tessera.plist", ["Label": "com.b1mango.tessera.helper", "Program": worker.path])
        try fixture.plist("Home/Library/LaunchAgents/associated.plist", ["Label": "associated", "AssociatedBundleIdentifiers": [tessera.bundleID], "Program": worker.path])
        try fixture.plist("Home/Library/LaunchAgents/usr.plist", ["Label": "generic-usr", "Program": "/usr/bin/true"])
        try fixture.plist("Home/Library/LaunchAgents/com.b1mango.tessera.plist", ["Label": "unrelated-label", "Program": worker.path])
        let rows = Dictionary(uniqueKeysWithValues: fixture.startup().scan(installedApps: [app, tessera]).map { ($0.label, $0) })
        #expect(rows.count == 11)
        #expect(rows["com.fixture.withdaemon"]?.health == .active && rows["com.fixture.withdaemon"]?.canTrash == true)
        #expect(rows["com.fixture.tool.helper"]?.health == .active && rows["com.fixture.tool.helper"]?.owningAppPath == app.path)
        // Unconfirmed-ownership helper stays read-only (canTrash == false) so SMAppService/non-standard helpers are never broken.
        #expect(rows["com.fixture.leftbehind"]?.health == .broken && rows["com.fixture.leftbehind"]?.canTrash == false)
        for label in ["com.apple.fixture", "com.apple.reserved", "generic-usr"] {
            #expect(rows[label]?.isApple == true && rows[label]?.canTrash == false)
        }
        for label in ["com.b1mango.tessera.service", "com.b1mango.tessera.helper", "associated", "unrelated-label"] {
            #expect(rows[label]?.canTrash == false)
        }
    }

    @Test func loginItemsAndSystemExtensionsAreInformational() throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Applications/Tool.app", id: "com.fixture.tool")
        let login = "Applications/Tool.app/Contents/Library/LoginItems/Embedded.app"
        try fixture.bundle(login, id: "com.fixture.embedded", extra: ["CFBundleDisplayName": "Embedded Login", "CFBundleExecutable": "agent"])
        let executable = try fixture.file(login + "/Contents/MacOS/agent")
        let origin = fixture.url("Applications/Tool.app/Contents/Library/SystemExtensions/com.fixture.tool.systemextension")
        let staged = fixture.url("System/Library/SystemExtensions/replacement/com.fixture.tool.systemextension")
        try fixture.plist("System/Library/SystemExtensions/db.plist", ["extensions": [
            ["identifier": "com.fixture.tool.extension", "teamID": "TESTTEAM", "originPath": origin.path, "state": "activated_enabled"],
            ["identifier": "com.fixture.tool.extension", "teamID": "TESTTEAM", "originPath": origin.path,
             "stagedBundleURL": ["relative": staged.absoluteString], "state": "replacing"],
            ["identifier": "com.fixture.another.extension", "teamID": "OTHERTEAM", "state": "terminated"],
            ["teamID": "MALFORMED"],
        ]], format: .binary)
        let items = fixture.startup().scan(installedApps: [app])
        #expect(items.count == 4)
        #expect(Set(items.map(\.id)).count == items.count)
        #expect(items.map(\.health) == [.active, .systemManaged, .systemManaged, .systemManaged])
        #expect(items.contains { $0.path == staged.path && $0.category == .systemExtension })
        #expect(items.allSatisfy { !$0.canTrash })
        let loginRow = try #require(items.first)
        #expect(loginRow.category == .loginItem && loginRow.owningAppName == app.name && loginRow.owningAppPath == app.path)
        #expect(loginRow.label == "com.fixture.embedded" && loginRow.name == "Embedded Login")
        #expect(loginRow.executablePath == executable.path)
        let extensionRow = try #require(items.first { $0.path == origin.path })
        #expect(extensionRow.category == .systemExtension && extensionRow.owningAppName == app.name)
        #expect(extensionRow.reasonText.contains("TESTTEAM") && extensionRow.reasonText.contains("activated_enabled"))
        #expect(StartupItemsService.loginItemsSettingsURL.absoluteString == "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")
    }

    @Test func doesNotReadSymlinkedStartupRootsOrApproveExcludedTargets() throws {
        let fixture = try M6Fixture()
        let program = try fixture.file("Programs/worker")
        let unsafe = try fixture.plist("Home/Documents/Agents/blocked.plist", ["Label": "blocked", "Program": program.path])
        try fixture.plist("Elsewhere/LaunchAgents/ignored.plist", ["Label": "ignored", "Program": program.path])
        try fixture.link("Home/Library/LaunchAgents", to: fixture.url("Elsewhere/LaunchAgents"))
        var scanner = fixture.startup()
        scanner.systemLaunchAgentsDirectory = unsafe.deletingLastPathComponent().path
        let rows = scanner.scan(installedApps: [])
        #expect(rows.map(\.label) == ["blocked"])
        #expect(rows.first?.canTrash == false)
    }

    @Test func cancelledScansDoNotReturnCandidates() async throws {
        let fixture = try M6Fixture()
        let program = try fixture.file("Programs/worker")
        try fixture.file("Home/Library/Caches/org.cancelled.app/data")
        try fixture.plist("Home/Library/LaunchAgents/agent.plist", ["Label": "agent", "Program": program.path])
        let orphan = fixture.orphan()
        let startup = fixture.startup()
        let task = Task.detached {
            withUnsafeCurrentTask { $0?.cancel() }
            return (orphan.scan(installedApps: []), startup.scan(installedApps: []))
        }
        let (report, items) = await task.value
        #expect(report.items.isEmpty && report.totalBytes == 0)
        #expect(items.isEmpty)
    }

    @MainActor
    @Test func maintenanceModelOrphansDefaultUncheckedAndAuditTrashWithTOCTOU() async throws {
        let fixture = try M6Fixture()
        let keep = try fixture.file("Home/Library/Caches/com.oldvendor.keep/data").deletingLastPathComponent()
        let trashTarget = try fixture.file("Home/Library/Caches/com.oldvendor.trash/data").deletingLastPathComponent()
        let swapped = try fixture.file("Home/Library/Saved Application State/com.oldvendor.swapped.savedState/windows").deletingLastPathComponent()
        let readonlyPref = try fixture.file("Home/Library/Preferences/com.oldvendor.readonly.plist")
        let logDir = fixture.url("Logs")
        var trashedPaths: [String] = []
        let trashService = TrashService(
            log: OperationLog(directory: logDir),
            home: fixture.home,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { url in
                trashedPaths.append(url.path)
                try FileManager.default.removeItem(at: url)
            }
        )
        let model = AppsMaintenanceModel(
            trashService: trashService,
            orphanService: fixture.orphan(),
            startupService: fixture.startup(),
            fullDiskAccess: true
        )
        model.installedAppsProvider = { ([], true, 1) }
        model.scanOrphans()
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.hasScannedOrphans)
        #expect(model.orphanReport.items.count == 4)
        // Orphans must NEVER be checked by default.
        #expect(model.checkedOrphanPaths.isEmpty)

        // Heuristic Preferences orphan is read-only and cannot be checked or trashed.
        let prefItem = try #require(model.orphanReport.items.first { $0.path == readonlyPref.path })
        #expect(!prefItem.canTrash)
        #expect(!model.canCheckOrphan(prefItem))
        model.setOrphanChecked(prefItem, true)
        #expect(model.checkedOrphanPaths.isEmpty)

        let trashItem = try #require(model.orphanReport.items.first { $0.path == trashTarget.path })
        let swappedItem = try #require(model.orphanReport.items.first { $0.path == swapped.path })
        #expect(trashItem.canTrash && swappedItem.canTrash)
        model.setOrphanChecked(trashItem, true)
        model.setOrphanChecked(swappedItem, true)
        model.beginOrphanTrashReview()
        #expect(model.trashPhase == .review)
        #expect(model.trashCandidates.count == 2)
        #expect(model.trashCandidates.allSatisfy { $0.isVerified })

        // Simulate TOCTOU replacement after review sheet opened.
        try FileManager.default.removeItem(at: swapped)
        try FileManager.default.createDirectory(at: swapped, withIntermediateDirectories: true)

        await model.performTrash()
        guard case .finished(let report) = model.trashPhase else {
            Issue.record("Expected finished phase")
            return
        }
        #expect(report.succeeded.map(\.path) == [trashTarget.path])
        #expect(report.failed.map(\.path) == [swapped.path])
        #expect(trashedPaths == [trashTarget.path])
        #expect(FileManager.default.fileExists(atPath: keep.path))
        #expect(FileManager.default.fileExists(atPath: readonlyPref.path))
        #expect(!FileManager.default.fileExists(atPath: trashTarget.path))
        #expect(FileManager.default.fileExists(atPath: swapped.path))
        #expect(!model.orphanReport.items.contains { $0.path == trashTarget.path })
        let entries = try trashService.log.entries()
        #expect(entries.contains { $0.path == trashTarget.path && $0.phase == "intent" })
        #expect(entries.contains { $0.path == trashTarget.path && $0.phase == "result" && $0.result == "success" })
        // Pre-execution revalidation blocks the swapped path before Finder/TrashService is even invoked.
        #expect(!entries.contains { $0.path == swapped.path && $0.result == "success" })
    }

    @MainActor
    @Test func maintenanceModelStartupEnforcesCanTrashAndRejectsSymlinksAndPreReviewSwaps() async throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Applications/Tool.app", id: "com.fixture.tool")
        try fixture.bundle("Applications/Tool.app/Contents/Library/LoginItems/Embedded.app", id: "com.fixture.embedded")
        let broken = try fixture.plist(
            "Home/Library/LaunchAgents/com.fixture.broken.plist",
            ["Label": "com.fixture.broken", "Program": fixture.url("Programs/missing").path]
        )
        let swappedBeforeReview = try fixture.plist(
            "Home/Library/LaunchAgents/com.fixture.swapped.plist",
            ["Label": "com.fixture.swapped", "Program": fixture.url("Programs/missing").path]
        )
        try fixture.plist(
            "Home/Library/LaunchAgents/com.apple.system.plist",
            ["Label": "com.apple.system", "Program": fixture.url("Programs/missing").path]
        )
        let logDir = fixture.url("Logs")
        let trashService = TrashService(
            log: OperationLog(directory: logDir),
            home: fixture.home,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { try FileManager.default.removeItem(at: $0) }
        )
        let model = AppsMaintenanceModel(
            trashService: trashService,
            orphanService: fixture.orphan(),
            startupService: fixture.startup(),
            fullDiskAccess: true
        )
        model.installedAppsProvider = { ([app], true, 1) }
        model.scanStartupItems()
        for _ in 0..<200 where model.isScanningStartup {
            try await Task.sleep(for: .milliseconds(10))
        }
        let appleItem = try #require(model.startupItems.first { $0.label == "com.apple.system" })
        let loginItem = try #require(model.startupItems.first { $0.category == .loginItem })
        let brokenItem = try #require(model.startupItems.first { $0.label == "com.fixture.broken" })
        let swappedItem = try #require(model.startupItems.first { $0.label == "com.fixture.swapped" })
        #expect(!model.canCheckStartup(appleItem))
        #expect(!model.canCheckStartup(loginItem))
        #expect(model.canCheckStartup(brokenItem))

        // Attempting to check or review non-trashable items must be ignored.
        model.setStartupChecked(appleItem, true)
        model.setStartupChecked(loginItem, true)
        #expect(model.checkedStartupIDs.isEmpty)
        model.beginStartupTrashReview(for: [appleItem, loginItem])
        #expect(model.trashPhase == nil)

        // Swapping a scanned plist for a symlink before review must reject candidate.
        let decoy = try fixture.file("Elsewhere/decoy.plist")
        try FileManager.default.removeItem(at: broken)
        try FileManager.default.createSymbolicLink(at: broken, withDestinationURL: decoy)
        model.beginStartupTrashReview(for: [brokenItem])
        #expect(model.trashPhase == .review)
        #expect(!model.hasVerifiedTrashCandidates)
        model.dismissTrashFlow()

        // Replacing a scanned plist with a new file (new inode) before review must NOT adopt the new identity!
        try FileManager.default.removeItem(at: swappedBeforeReview)
        try fixture.plist(
            "Home/Library/LaunchAgents/com.fixture.swapped.plist",
            ["Label": "com.apple.replacement", "Program": "/usr/bin/true"]
        )
        model.beginStartupTrashReview(for: [swappedItem])
        #expect(model.trashPhase == .review)
        #expect(!model.hasVerifiedTrashCandidates)
        #expect(!model.canConfirmTrash)
        model.dismissTrashFlow()
    }

    @MainActor
    @Test func maintenanceModelWaitsForInstalledAppsAndHandlesFDATransitions() async throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Applications/Live.app", id: "com.fixture.live")
        try fixture.file("Home/Library/Caches/com.fixture.live/data")
        let protectedOrphan = try fixture.file("Home/Library/Caches/com.oldvendor.protected/data").deletingLastPathComponent()
        try fixture.file("Home/Library/Containers/com.oldvendor.secret/data")
        let trashService = TrashService(
            log: OperationLog(directory: fixture.url("Logs")),
            home: fixture.home,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { _ in }
        )
        @MainActor final class InventoryBox {
            var ready = false
            var records: [AppRecord] = []
            var generation: UInt64 = 1
        }
        let inventory = InventoryBox()
        let model = AppsMaintenanceModel(
            trashService: trashService,
            orphanService: fixture.orphan(fda: true),
            startupService: fixture.startup(fda: true),
            fullDiskAccess: nil
        )
        model.installedAppsProvider = { (inventory.records, inventory.ready, inventory.generation) }

        // Activating tab while installed apps are not ready must wait instead of scanning against [].
        model.activateTab(.orphans)
        #expect(model.isScanningOrphans)
        #expect(!model.hasScannedOrphans)
        // Startup nil -> false must NOT stall pending scan.
        model.updateFullDiskAccess(false)
        inventory.records = [app]
        inventory.ready = true
        inventory.generation = 2
        model.onInstalledAppsUpdated(ready: true, generation: inventory.generation)
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.hasScannedOrphans)
        #expect(model.orphanReport.skippedProtectedLocations)
        #expect(model.orphanReport.items.map(\.path) == [protectedOrphan.path])

        // Repeated false -> false must preserve user checkboxes.
        let publicItem = try #require(model.orphanReport.items.first)
        model.setOrphanChecked(publicItem, true)
        model.updateFullDiskAccess(false)
        #expect(model.checkedOrphanPaths == [protectedOrphan.path])

        // Granting FDA discovers protected container orphan (read-only).
        model.updateFullDiskAccess(true)
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.orphanReport.skippedProtectedLocations)
        #expect(model.orphanReport.items.count == 2)

        // Open review sheet, then revoke FDA: must clear review & protected data.
        let trashable = try #require(model.orphanReport.items.first { $0.path == protectedOrphan.path })
        model.beginOrphanTrashReview(for: [trashable])
        #expect(model.trashPhase == .review)
        model.updateFullDiskAccess(false)
        #expect(model.trashPhase == nil)
        #expect(model.trashCandidates.isEmpty)
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.orphanReport.items.map(\.path) == [protectedOrphan.path])
    }

    @Test func orphanHardeningProtectsLaunchAgentsSharedGroupsPersistentRootsAndCaskSymlinks() throws {
        let fixture = try M6Fixture()
        let app = try fixture.app("Applications/VendorApp.app", id: "com.vendor.product")
        let cliExec = try fixture.file("Programs/backup-cli")
        try fixture.plist("Home/Library/LaunchAgents/org.example.backup.plist", [
            "Label": "org.example.backup", "Program": cliExec.path,
        ])
        // Standalone LaunchAgent data and shared vendor App Group must NOT be flagged as orphans.
        try fixture.file("Home/Library/Preferences/org.example.backup.plist")
        try fixture.file("Home/Library/Caches/org.example.backup/state")
        try fixture.file("Home/Library/Preferences/group.com.vendor.shared.plist")

        // Persistent zap roots (~/.orbstack, Steam App Support) must stay read-only (canTrash == false),
        // while rebuildable ~/.cache/ghostty stays trashable (canTrash == true).
        let orbstack = try fixture.file("Home/.orbstack/vm.img").deletingLastPathComponent()
        let steam = try fixture.file("Home/Library/Application Support/Steam/game.bin").deletingLastPathComponent()
        let ghosttyCache = try fixture.file("Home/.cache/ghostty/shader.bin").deletingLastPathComponent()
        let rules = [
            zap("orbstack", paths: ["~/.orbstack"]),
            zap("steam", paths: ["~/Library/Application Support/Steam"]),
            zap("ghostty", paths: ["~/.cache/ghostty"]),
        ]

        // Symlinked Caskroom metadata leaf pointing to a protected location must never be followed.
        let secret = try fixture.file("Home/Library/Containers/com.secret.box/meta.json")
        try fixture.link("Caskroom/sneaky/.metadata/1/sneaky.json", to: secret)
        var scanner = fixture.orphan(rules: rules, fda: false)
        scanner.caskrooms = [fixture.url("Caskroom")]
        let report = scanner.scan(installedApps: [app])
        let byPath = Dictionary(uniqueKeysWithValues: report.items.map { ($0.path, $0) })
        #expect(!byPath.keys.contains(fixture.url("Home/Library/Preferences/org.example.backup.plist").path))
        #expect(!byPath.keys.contains(fixture.url("Home/Library/Caches/org.example.backup").path))
        #expect(!byPath.keys.contains(fixture.url("Home/Library/Preferences/group.com.vendor.shared.plist").path))
        #expect(byPath[orbstack.path]?.canTrash == false)
        #expect(byPath[steam.path]?.canTrash == false)
        #expect(byPath[ghosttyCache.path]?.canTrash == true)
    }

    @Test func startupHardeningCoversAgentHelperRefsTesseraPropagationBundlesAndEnvArgs() throws {
        let fixture = try M6Fixture()
        let tessera = try fixture.app("Applications/Tessera.app", id: "com.b1mango.tessera")
        let agentHelper = try fixture.file("System/Library/PrivilegedHelperTools/org.different.helper")
        let tesseraHelper = try fixture.file("System/Library/PrivilegedHelperTools/org.indirect.tesserahelper")
        let bundleBin = try fixture.file("System/Library/PrivilegedHelperTools/io.github.service.bundle/Contents/MacOS/srv")
        let script = try fixture.file("Programs/run.sh")

        // System LaunchAgent referencing helper with an unrelated name -> helper is .active.
        try fixture.plist("System/Library/LaunchAgents/org.vendor.agent.plist", [
            "Label": "org.vendor.agent", "Program": agentHelper.path,
        ])
        // Daemon protected via AssociatedBundleIdentifiers -> protection propagates to helper.
        try fixture.plist("System/Library/LaunchDaemons/org.indirect.daemon.plist", [
            "Label": "org.indirect.daemon", "AssociatedBundleIdentifiers": [tessera.bundleID],
            "Program": tesseraHelper.path,
        ])
        // Daemon executing inside a .service.bundle helper directory.
        try fixture.plist("System/Library/LaunchDaemons/io.github.service.plist", [
            "Label": "io.github.service", "Program": bundleBin.path,
        ])
        // /usr/bin/env bash <existing script> <missing data arg.js> must NOT be broken.
        try fixture.plist("Home/Library/LaunchAgents/env-arg.plist", [
            "Label": "env-arg",
            "ProgramArguments": ["/usr/bin/env", "bash", script.path, fixture.url("Programs/output.js").path],
        ])
        // /usr/bin/env /bin/bash <missing script> MUST be broken (absolute interpreter + missing script).
        try fixture.plist("Home/Library/LaunchAgents/env-abs-broken.plist", [
            "Label": "env-abs-broken",
            "ProgramArguments": ["/usr/bin/env", "/bin/bash", fixture.url("Programs/missing-script.sh").path],
        ])
        // AssociatedBundleIdentifiers containing an unlisted com.apple.* ID must protect both plist and helper.
        let appleAssocHelper = try fixture.file("System/Library/PrivilegedHelperTools/org.unlisted.applehelper")
        try fixture.plist("System/Library/LaunchDaemons/org.unlisted.appledaemon.plist", [
            "Label": "org.unlisted.appledaemon",
            "AssociatedBundleIdentifiers": ["com.apple.unlisted.service"],
            "Program": appleAssocHelper.path,
        ])
        // Explicit `Program` present -> `ProgramArguments[0]` is argv[0], NOT a second helper reference.
        let decoyHelper = try fixture.file("System/Library/PrivilegedHelperTools/org.argv0.decoy")
        try fixture.plist("System/Library/LaunchDaemons/org.argv0.daemon.plist", [
            "Label": "org.argv0.daemon",
            "Program": script.path,
            "ProgramArguments": [decoyHelper.path, "--flag"],
        ])

        let rows = Dictionary(uniqueKeysWithValues: fixture.startup().scan(installedApps: [tessera]).map { ($0.label, $0) })
        #expect(rows["org.different.helper"]?.health == .active && rows["org.different.helper"]?.canTrash == true)
        #expect(rows["org.indirect.tesserahelper"]?.canTrash == false)
        #expect(rows["io.github.service.bundle"]?.health == .active && rows["io.github.service.bundle"]?.canTrash == false)
        #expect(rows["env-arg"]?.health == .active)
        #expect(rows["env-abs-broken"]?.health == .broken)
        #expect(rows["org.unlisted.appledaemon"]?.isApple == true && rows["org.unlisted.appledaemon"]?.canTrash == false)
        #expect(rows["org.unlisted.applehelper"]?.isApple == true && rows["org.unlisted.applehelper"]?.canTrash == false)
        #expect(rows["org.argv0.decoy"]?.health == .broken && rows["org.argv0.decoy"]?.canTrash == false)
    }

    @MainActor
    @Test func maintenanceModelBlocksStaleReviewOnReinstallAndRevocationMidBatch() async throws {
        final class AtomicBool: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var flag: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let fixture = try M6Fixture()
        let cache = try fixture.file("Home/Library/Caches/com.oldvendor.reinstalled/data").deletingLastPathComponent()
        let secondCache = try fixture.file("Home/Library/Caches/com.oldvendor.midbatch/data").deletingLastPathComponent()
        let registered = AtomicBool()
        var scanner = fixture.orphan()
        scanner.isBundleIDRegistered = { id in registered.flag && id == "com.oldvendor.reinstalled" }
        var trashed: [String] = []
        let revokeMidRecycle = AtomicBool()
        var modelRef: AppsMaintenanceModel?
        let trashService = TrashService(
            log: OperationLog(directory: fixture.url("Logs")),
            home: fixture.home,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { url in
                if revokeMidRecycle.flag {
                    modelRef?.updateFullDiskAccess(false)
                }
                trashed.append(url.path)
                try FileManager.default.removeItem(at: url)
            }
        )
        @MainActor final class InventoryBox {
            var ready = true
            var generation: UInt64 = 1
        }
        let inventory = InventoryBox()
        let model = AppsMaintenanceModel(
            trashService: trashService,
            orphanService: scanner,
            startupService: fixture.startup(),
            fullDiskAccess: true
        )
        modelRef = model
        model.installedAppsProvider = { ([], inventory.ready, inventory.generation) }
        model.scanOrphans()
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        let item = try #require(model.orphanReport.items.first { $0.path == cache.path })
        model.beginOrphanTrashReview(for: [item])
        #expect(model.canConfirmTrash)

        // While inventory is reloading, confirmation must be disabled.
        inventory.ready = false
        inventory.generation = 2
        model.onInstalledAppsUpdated(ready: false, generation: inventory.generation)
        #expect(!model.canConfirmTrash)

        // Reinstall app without changing directory inode, then finish reload -> review candidate invalidated.
        registered.flag = true
        inventory.ready = true
        inventory.generation = 3
        model.onInstalledAppsUpdated(ready: true, generation: inventory.generation)
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!model.canConfirmTrash)
        #expect(model.trashCandidates.allSatisfy { !$0.isVerified })
        model.dismissTrashFlow()

        // Direct live-revalidation when app is reinstalled AFTER review opens without rescan.
        registered.flag = false
        model.scanOrphans()
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        let item2 = try #require(model.orphanReport.items.first { $0.path == cache.path })
        model.beginOrphanTrashReview(for: [item2])
        registered.flag = true
        await model.performTrash()
        #expect(trashed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: cache.path))
        guard case .finished(let report) = model.trashPhase else {
            Issue.record("Expected finished report")
            return
        }
        #expect(report.failed.count == 1)

        // Revoking FDA while .finished sheet is open must immediately clear protected sheet state.
        model.updateFullDiskAccess(false)
        #expect(model.trashPhase == nil)
        #expect(model.trashCandidates.isEmpty)

        // Revoking FDA mid-.running must prevent republishing .finished while keeping real disk audit log.
        model.updateFullDiskAccess(true)
        for _ in 0..<200 where model.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        let midItem = try #require(model.orphanReport.items.first { $0.path == secondCache.path })
        model.beginOrphanTrashReview(for: [midItem])
        revokeMidRecycle.flag = true
        await model.performTrash()
        #expect(model.trashPhase == nil)
        #expect(model.trashCandidates.isEmpty)
        let logEntries = try trashService.log.entries()
        #expect(logEntries.contains { $0.path == secondCache.path && $0.phase == "result" && $0.result == "success" })

        // Verify FDA revocation halts fallback/elevated Finder dispatch for subsequent items,
        // and FDA false -> true mid-running does NOT stall the sheet in `.running`.
        let itemA = try fixture.file("Home/Library/Caches/com.oldvendor.batchA/a").deletingLastPathComponent()
        let itemB = try fixture.file("Home/Library/Caches/com.oldvendor.batchB/b").deletingLastPathComponent()
        var batchRecycled: [String] = []
        var elevatedCalled = false
        var multiModelRef: AppsMaintenanceModel?
        let multiTrash = TrashService(
            log: OperationLog(directory: fixture.url("LogsMulti")),
            home: fixture.home,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { url in
                batchRecycled.append(url.path)
                // First per-item call triggers permission error AND revokes FDA;
                // second item and elevated retry MUST NOT be dispatched!
                multiModelRef?.updateFullDiskAccess(false)
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            },
            recycleBatch: { _ in
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            },
            recycleElevated: { _ in
                elevatedCalled = true
            }
        )
        let multiModel = AppsMaintenanceModel(
            trashService: multiTrash,
            orphanService: fixture.orphan(),
            startupService: fixture.startup(),
            fullDiskAccess: true
        )
        multiModelRef = multiModel
        multiModel.installedAppsProvider = { ([], true, 1) }
        multiModel.scanOrphans()
        for _ in 0..<200 where multiModel.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cA = try #require(multiModel.orphanReport.items.first { $0.path == itemA.path })
        let cB = try #require(multiModel.orphanReport.items.first { $0.path == itemB.path })
        multiModel.beginOrphanTrashReview(for: [cA, cB])
        await multiModel.performTrash()
        #expect(batchRecycled.count == 1)
        #expect(!elevatedCalled)
        #expect(multiModel.trashPhase == nil)

        // Granting FDA (false -> true) mid-running must exit `.running` cleanly.
        let itemC = try fixture.file("Home/Library/Caches/com.oldvendor.grantC/c").deletingLastPathComponent()
        var grantModelRef: AppsMaintenanceModel?
        let grantTrash = TrashService(
            log: OperationLog(directory: fixture.url("LogsGrant")),
            home: fixture.home,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { url in
                grantModelRef?.updateFullDiskAccess(true)
                try FileManager.default.removeItem(at: url)
            }
        )
        let grantModel = AppsMaintenanceModel(
            trashService: grantTrash,
            orphanService: fixture.orphan(),
            startupService: fixture.startup(),
            fullDiskAccess: false
        )
        grantModelRef = grantModel
        grantModel.installedAppsProvider = { ([], true, 1) }
        grantModel.scanOrphans()
        for _ in 0..<200 where grantModel.isScanningOrphans {
            try await Task.sleep(for: .milliseconds(10))
        }
        let cC = try #require(grantModel.orphanReport.items.first { $0.path == itemC.path })
        grantModel.beginOrphanTrashReview(for: [cC])
        await grantModel.performTrash()
        #expect(grantModel.trashPhase == nil)

        // Probe must distinguish absent (ENOENT) from inaccessible (EACCES) so permission
        // errors after a batch/elevated throw are never falsely recorded as success.
        let lockedDir = fixture.url("LockedDir")
        let lockedFile = try fixture.file("LockedDir/secret.bin")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path) }
        if case .inaccessible(let err) = FileIdentity.probe(atPath: lockedFile.path) {
            #expect(err == EACCES || err == EPERM)
        } else {
            Issue.record("Expected .inaccessible for unreadable parent directory")
        }
        #expect(FileIdentity.probe(atPath: fixture.url("DoesNotExist/file.bin").path) == .absent)
    }
}
