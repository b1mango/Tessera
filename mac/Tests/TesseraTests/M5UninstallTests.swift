import Foundation
import Testing

@testable import Tessera

@Suite("M5 inventory, leftovers and audited uninstall")
struct M5UninstallTests {
    private func record(_ url: URL, name: String = "Example", bundleID: String = "com.vendor.example",
        teamID: String = "EXAMPLE123", receipts: [String] = []) -> AppRecord
    {
        AppRecord(path: url.path, name: name, sizeBytes: 1_024, version: "1", bundleID: bundleID,
            minOS: "", publisher: "Vendor Ltd", certificate: "", signingKind: .unsigned, teamID: teamID,
            installDate: nil, modifiedDate: nil, lastUsedDate: nil, installSource: .manual,
            architecture: .unknown, isSystemLocation: false, pkgReceiptIDs: receipts)
    }

    private func writePlist(_ plist: [String: Any], to url: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0).write(to: url)
    }

    @Test func bundledSnapshotAndSafeGlobs() throws {
        let catalog = ZapRuleCatalog.bundled
        #expect(catalog.schemaVersion == 1)
        #expect(catalog.rules.count >= 60)
        #expect(Set(catalog.rules.map(\.token)).count == catalog.rules.count)
        #expect(catalog.rules.contains { $0.token == "visual-studio-code" && $0.trash.contains("~/Library/Application Support/Code") })
        #expect(throws: DecodingError.self) {
            try ZapRuleCatalog(data: Data(#"{"schemaVersion":2,"source":"Homebrew/homebrew-cask","license":"BSD-2-Clause","rules":[]}"#.utf8))
        }
        let tree = try TemporaryTree()
        let home = tree.canonicalPath
        let result = try tree.file("Library/Preferences/ByHost/com.vendor.example.abc.plist", bytes: 24)
        let outside = try tree.file("Private/com.vendor.example.plist", bytes: 100)
        let fm = FileManager.default
        try fm.createSymbolicLink(at: tree.url.appendingPathComponent("Library/Preferences/Outbound"),
            withDestinationURL: outside.deletingLastPathComponent())
        func expand(_ raw: String) -> [String] { ZapRuleCatalog.expandedPaths(for: raw, home: home) }
        #expect(expand("~/Library/Preferences/ByHost/com.vendor.example.*.plist") == [result.resolvingSymlinksInPath().path])
        #expect(expand("~/Library/Preferences/ByHost/com.vendor.example.???.plist").count == 1)
        #expect(expand("~/Library/Preferences/../Preferences/ByHost/com.vendor.example.abc.plist").isEmpty)
        #expect(expand("~/Library/Preferences/ByHost").isEmpty)
        #expect(expand("~/Library/Preferences/Outbound/*.plist").isEmpty)
        #expect(expand("~/Library/Preferences/*").isEmpty)
        try fm.createSymbolicLink(at: tree.url.appendingPathComponent("Library/Caches"),
            withDestinationURL: outside.deletingLastPathComponent())
        #expect(expand("~/Library/Caches/com.vendor.*.plist").isEmpty)
        #expect(expand("~/Library/Caches/com.vendor.example.plist").isEmpty)
        #expect(expand("~/Library/Preferences/**/com.vendor.example.abc.plist").isEmpty)
        #expect(expand("~/Private/*.plist").isEmpty)
        #expect(expand("/System/Applications/Safari.app").isEmpty)
    }

    @Test func protectsLibraryAndReceiptRoots() throws {
        let tree = try TemporaryTree()
        let home = tree.canonicalPath
        let app = URL(fileURLWithPath: "/Applications/ExampleTessera.app")
        for path in [home + "/Library/Application Support", home + "/Library/Caches", home + "/Library/Preferences/ByHost",
            home + "/Library/Group Containers", "/Library/LaunchAgents", "/Library/PrivilegedHelperTools", "/var/db/receipts",
            "/private/var/db/receipts", "/var/db", "/private/var/db"]
        {
            #expect(TrashService.rejection(for: URL(fileURLWithPath: path), home: home, selfBundle: app) != nil, "\(path)")
            #expect(TrashService.rejection(for: URL(fileURLWithPath: path + "/com.vendor.example.plist"),
                home: home, selfBundle: app) == nil, "\(path)")
        }
        let file = try tree.file("Library/Application Support/com.vendor.example/config.json", bytes: 8)
        let alias = tree.url.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: file.deletingLastPathComponent().deletingLastPathComponent())
        let viaAlias = alias.appendingPathComponent("com.vendor.example/config.json")
        #expect(TrashService.rejection(for: viaAlias, home: home, selfBundle: app) == nil)
    }

    @Test func receiptIndexMatchesBinaryPlistsAndBOMsInInventory() async throws {
        let tree = try TemporaryTree()
        let receipts = tree.url.appendingPathComponent("receipts")
        let apps = tree.url.appendingPathComponent("Applications")
        let mainPlist = try tree.file("Applications/Example.app/Contents/Info.plist", bytes: 0)
        try writePlist(["CFBundleIdentifier": "com.vendor.example"], to: mainPlist)
        let app = mainPlist.deletingLastPathComponent().deletingLastPathComponent()
        let receipt = try tree.file("receipts/com.vendor.example.plist", bytes: 0)
        try writePlist(["PackageIdentifier": "com.vendor.example", "PackageFileName": "Other.pkg",
            "InstallPrefixPath": apps.path], to: receipt)
        let nameReceipt = try tree.file("receipts/com.vendor.name.plist", bytes: 0)
        try writePlist(["PackageIdentifier": "com.vendor.name", "PackageFileName": "Example.pkg",
            "InstallPrefixPath": String(apps.path.dropFirst())], to: nameReceipt)
        let falseReceipt = try tree.file("receipts/com.vendor.elsewhere.plist", bytes: 0)
        try writePlist(["PackageIdentifier": "com.vendor.elsewhere", "PackageFileName": "Example.pkg",
            "InstallPrefixPath": "/tmp/Applications"], to: falseReceipt)
        let bomReceipt = try tree.file("receipts/com.vendor.payload.plist", bytes: 0)
        try writePlist(["PackageIdentifier": "com.vendor.payload", "PackageFileName": "Installer.pkg",
            "InstallPrefixPath": apps.path], to: bomReceipt)
        try tree.file("payload/Example.app/Contents/Info.plist", bytes: 32)
        let bom = try AppReceiptService.run("/usr/bin/mkbom", [tree.url.appendingPathComponent("payload").path,
            receipts.appendingPathComponent("com.vendor.payload.bom").path])
        try #require(bom.status == 0, "\(bom.error)")
        let expected = ["com.vendor.example", "com.vendor.name", "com.vendor.payload"]
        let index = PkgReceiptIndex(directory: receipts, appURLs: [app])
        #expect(index.receiptIDs(for: app, bundleID: "com.vendor.example") == expected)
        let scanned = await AppInventoryService().scan(options: .init(roots: [apps], caskrooms: [], receiptsRoot: receipts,
            hasFullDiskAccess: true))
        let scannedApp = try #require(scanned.first)
        #expect(scannedApp.installSource == .pkg)
        #expect(scannedApp.pkgReceiptIDs == expected)
    }

    @Test func caskMetadataMapsTargetsAndCanonicalPaths() throws {
        let tree = try TemporaryTree()
        let json = try tree.file("Caskroom/firefox/.metadata/123/abc/Casks/firefox.json", bytes: 0)
        try Data(#"{"artifacts":[{"app":["Mozilla Firefox.app"],"target":"/Applications/Firefox.app"},{"uninstall":[{"delete":"Unrelated.app"}]}]}"#.utf8).write(to: json)
        let rb = try tree.file("Caskroom/old-cask/.metadata/123/abc/Casks/old-cask.rb", bytes: 0)
        try Data("  app 'Old Name.app', target: 'Renamed.app'\n".utf8).write(to: rb)
        let staged = try tree.file("Caskroom/orbstack/1/OrbStack.app/Contents/Info.plist", bytes: 0)
            .deletingLastPathComponent().deletingLastPathComponent()
        let link = tree.url.appendingPathComponent("Different Name.app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: staged)
        let room = tree.url.appendingPathComponent("Caskroom")
        let casks = HomebrewCaskInfo(caskrooms: [room])
        #expect(casks.token(for: URL(fileURLWithPath: "/Applications/Firefox.app")) == "firefox")
        #expect(casks.token(for: URL(fileURLWithPath: "/Applications/Renamed.app")) == "old-cask")
        #expect(casks.token(for: link) == "orbstack")
        #expect(casks.token(for: URL(fileURLWithPath: "/Applications/Unrelated.app")) == nil)
        #expect(AppInventoryService.homebrewCaskApps(caskrooms: [room]) == ["Firefox.app", "OrbStack.app", "Renamed.app"])
    }

    @Test func detectsOnlyBundledOrVendorSiblingUninstallers() throws {
        let tree = try TemporaryTree()
        let root = tree.url.appendingPathComponent("Applications")
        let bundled = try tree.file("Applications/Example.app/Contents/Resources/Example Uninstall.command", bytes: 10)
        let app = root.appendingPathComponent("Example.app")
        #expect(AppReceiptService.bundledUninstaller(for: app, applicationsRoot: root) == bundled.resolvingSymlinksInPath().path)
        let sibling = try tree.file("Applications/Vendor/Uninstall Example.app/Contents/Info.plist", bytes: 10)
            .deletingLastPathComponent().deletingLastPathComponent()
        let vendorExample = try tree.file("Applications/Vendor/Example.app/Contents/Info.plist", bytes: 10)
            .deletingLastPathComponent().deletingLastPathComponent()
        let other = try tree.file("Applications/Vendor/Other.app/Contents/Info.plist", bytes: 10)
            .deletingLastPathComponent().deletingLastPathComponent()
        // Sibling uninstaller matches Example.app by product name, NEVER Other.app in a multi-app vendor folder!
        #expect(AppReceiptService.bundledUninstaller(for: vendorExample, applicationsRoot: root) == sibling.resolvingSymlinksInPath().path)
        #expect(AppReceiptService.bundledUninstaller(for: other, applicationsRoot: root) == nil)
        try tree.file("Applications/Uninstall Someone Else.app/Contents/Info.plist", bytes: 10)
        let direct = root.appendingPathComponent("Direct.app")
        let contents = direct.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: contents.appendingPathComponent("Uninstall Fake.app"), withDestinationURL: sibling)
        #expect(AppReceiptService.bundledUninstaller(for: direct, applicationsRoot: root) == nil)
    }

    @Test func detectsAllConfidenceLevelsAndDowngradesTeamAndVendorZapPaths() throws {
        let tree = try TemporaryTree()
        let catalog = ZapRuleCatalog(rules: [.init(token: "example", bundleIDs: ["com.vendor.example"], appNames: ["Example.app"],
            trash: ["~/Library/WebKit/zap-only", "~/Library/Group Containers/EXAMPLE123.*", "~/Library/Application Support/Vendor"],
            pkgutil: [], launchctl: [])])
        let service = AppLeftoverService(home: tree.canonicalPath, systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            zapCatalog: catalog, auditLogURL: nil)
        let app = record(tree.url.appendingPathComponent("Example.app"))
        for path in ["Preferences/com.vendor.example.plist", "Saved Application State/com.vendor.example.savedState",
            "Cookies/com.vendor.example.binarycookies", "Preferences/ByHost/com.vendor.example.84E7A722-2B52-4FFE-8270-8F5D7E95534B.plist",
            "Group Containers/group.com.vendor.example/prefs", "Application Support/EX-AM-ple/preferences",
            "Caches/Example Helper/cache", "WebKit/zap-only/data", "Group Containers/EXAMPLE123.shared/prefs",
            "Application Support/Vendor/data"] { try tree.file("Library/" + path, bytes: 16_384) }
        try tree.file("SystemLibrary/LaunchDaemons/com.vendor.example.plist", bytes: 1)
        let footprint = service.scanFootprint(for: app, allApps: [app])
        let plan = service.buildUninstallPlan(for: app, allApps: [app], includeReceiptFiles: false)
        #expect(plan.matchedZapRule)
        #expect(footprint.items == plan.leftovers)
        #expect(footprint.associatedCount == plan.leftovers.count)
        #expect(footprint.associatedBytes == plan.leftovers.reduce(0) { $0 + $1.sizeBytes })
        #expect(footprint.highConfidenceCount == plan.leftovers.filter(\.defaultSelected).count)
        #expect(footprint.highConfidenceBytes > 0)
        #expect(catalog.rule(for: record(app.url, bundleID: "com.unrelated.example")) == nil)
        let same = try #require(plan.leftovers.first { $0.name == "com.vendor.example.plist" && $0.kind == .preferences })
        #expect(same.confidence == .high && same.defaultSelected && same.sizeBytes > 0)
        #expect(plan.leftovers.filter { $0.kind == .preferences && $0.defaultSelected }.count == 2)
        #expect(plan.leftovers.contains { $0.name == "EX-AM-ple" && $0.confidence == .medium && !$0.defaultSelected })
        #expect(plan.leftovers.contains { $0.name == "Example Helper" && $0.confidence == .low })
        #expect(plan.leftovers.contains { $0.name == "zap-only" && $0.kind == .zapRule && $0.defaultSelected })
        #expect(plan.leftovers.contains { $0.name == "EXAMPLE123.shared" && $0.reasonKey == "leftover.reason.teamID" && $0.defaultSelected })
        #expect(plan.leftovers.contains { $0.kind == .launchDaemon && $0.defaultSelected })
        let teammate = record(tree.url.appendingPathComponent("Sibling.app"), name: "Teammate", bundleID: "com.vendor.sibling")
        let shared = service.scanFootprint(for: app, allApps: [app, teammate])
        for name in ["EXAMPLE123.shared", "Vendor"] {
            let item = try #require(shared.items.first { $0.name == name })
            #expect(item.confidence == .low && !item.defaultSelected)
            #expect(item.reasonKey == "leftover.reason.sharedTeam")
            #expect(item.reasonDetail == "Teammate")
        }
        #expect(shared.items.first { $0.name == "zap-only" }?.confidence == .high)
    }

    @Test func filtersOwnBundleAuditLogContainersAndNestedZapEntries() throws {
        let tree = try TemporaryTree()
        let ownBundle = try tree.file("Library/Application Support/Tessera.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        let auditLog = try tree.file("Library/Logs/Tessera/operations.jsonl", bytes: 64)
        let keep = try tree.file("Library/Caches/example/nested/data", bytes: 32)
        try FileManager.default.createSymbolicLink(at: keep.deletingLastPathComponent().appendingPathComponent("outside"),
            withDestinationURL: auditLog)
        let systemRoot = tree.url.appendingPathComponent("SystemLibrary")
        try tree.file("SystemLibrary/LaunchAgents/other.plist", bytes: 16)
        let catalog = ZapRuleCatalog(rules: [.init(token: "example", bundleIDs: ["com.vendor.example"], appNames: [],
            trash: ["~/Library/Application Support", "~/Library/Application Support/Tessera.app",
                "~/Library/Application Support/Tessera.app/Contents/Info.plist", "~/Library/Logs/Tessera",
                "~/Library/Logs/Tessera/operations.jsonl", "~/Library/Caches/example", "~/Library/Caches/example/nested/data",
                "/Library/LaunchAgents"], pkgutil: [], launchctl: [])])
        let service = AppLeftoverService(home: tree.canonicalPath, systemLibraryRoot: systemRoot.path, zapCatalog: catalog,
            selfBundle: ownBundle, auditLogURL: auditLog)
        let app = record(tree.url.appendingPathComponent("Example.app"))
        let items = service.scanFootprint(for: app, allApps: [app]).items
        #expect(items.map(\.name) == ["example"])
        #expect(items.first?.confidence == .high)
        #expect(items.first?.sizeBytes == AppInventoryService.allocatedSize(of: keep) +
            AppInventoryService.allocatedSize(of: keep.deletingLastPathComponent().appendingPathComponent("outside")))
    }

    @Test func packageFilesAreOnDemandAndSharedReceiptsAreExcludedFromForget() throws {
        let tree = try TemporaryTree()
        let receiptID = "com.vendor.example"
        let receipt = try tree.file("receipts/\(receiptID).plist", bytes: 1)
        try tree.file("receipts/\(receiptID).bom", bytes: 1)
        let payload = try tree.file("Library/Application Support/Package/data.bin", bytes: 4096)
        let audit = try tree.file("Library/Application Support/Package/operations.jsonl", bytes: 32)
        let inventory = try PropertyListSerialization.data(fromPropertyList: ["pkgid": receiptID, "volume": "/",
            "install-location": String(tree.canonicalPath.dropFirst())], format: .xml, options: 0)
        let service = AppLeftoverService(home: tree.canonicalPath, systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            receiptsRoot: receipt.deletingLastPathComponent().path, zapCatalog: .init(rules: []), auditLogURL: audit,
            receiptRunner: { executable, args in
                #expect(executable == "/usr/sbin/pkgutil")
                #expect(args.last == receiptID)
                switch args.first {
                case "--pkg-info-plist": return .init(status: 0, output: inventory, error: "")
                case "--files":
                    let paths = "Library/Application Support/Package\nLibrary/Application Support/Package/data.bin\n"
                        + "Library/Application Support/Package/operations.jsonl\n../../etc/passwd\n/etc/passwd\n"
                    return .init(status: 0, output: Data(paths.utf8), error: "")
                default:
                    Issue.record("Unexpected arguments: \(args)")
                    return .init(status: 1, output: Data(), error: "")
                }
            })
        let app = record(tree.url.appendingPathComponent("Example.app"), receipts: [receiptID, "../receipt"])
        var footprintOnly = service
        footprintOnly.receiptRunner = { _, _ in
            Issue.record("Footprint scan called pkgutil")
            return .init(status: 1, output: Data(), error: "")
        }
        #expect(footprintOnly.scanFootprint(for: app, allApps: [app]).items.isEmpty)
        let plan = service.buildUninstallPlan(for: app, allApps: [app])
        #expect(plan.pkgReceiptIDs == [receiptID])
        // Receipts (.plist/.bom) are never added to Finder Trash leftovers; managed strictly by pkgutil --forget.
        #expect(plan.leftovers.map(\.path) == [payload.resolvingSymlinksInPath().path])
        let sibling = record(tree.url.appendingPathComponent("Other.app"), name: "Other", receipts: [receiptID])
        let shared = footprintOnly.buildUninstallPlan(for: app, allApps: [app, sibling])
        #expect(shared.pkgReceiptIDs.isEmpty)
        #expect(shared.leftovers.isEmpty)
    }

    @MainActor @Test func trashUsesFrozenIdentitiesAndAuditsEveryTarget() async throws {
        let tree = try TemporaryTree()
        let appURL = try tree.file("Example.app/Contents/Info.plist", bytes: 16).deletingLastPathComponent().deletingLastPathComponent()
        let support = try tree.file("Library/Caches/com.vendor.example/cache", bytes: 16).deletingLastPathComponent()
        let changed = try tree.file("Library/Preferences/com.vendor.example.plist", bytes: 16)
        let log = OperationLog(directory: tree.url.appendingPathComponent("audit"))
        var recycled: [String] = []
        let trash = TrashService(log: log, home: tree.canonicalPath, recycle: { url in
            let intents = try log.entries().filter { $0.phase == "intent" }
            #expect(intents.contains { $0.path == url.path })
            recycled.append(url.path)
        })
        let service = AppUninstallService(trashService: trash)
        let app = record(appURL)
        let leftovers = AppLeftoverService(home: tree.canonicalPath, systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            receiptsRoot: tree.canonicalPath + "/receipts", zapCatalog: .init(rules: []), auditLogURL: log.fileURL)
            .scanFootprint(for: app, allApps: [app]).items
        let frozen = AppUninstallService.freezeTargets(apps: [app], selectedLeftovers: leftovers)
        #expect(frozen.count == 3)
        #expect(frozen.allSatisfy { $0.expectedIdentity != nil })
        try FileManager.default.moveItem(at: changed, to: changed.appendingPathExtension("old"))
        try Data().write(to: changed)
        let report = await service.trash(frozenTargets: frozen)
        #expect(report.trashReport.succeeded.count == 2)
        #expect(report.trashReport.failed.count == 1)
        #expect(report.auditLogError == nil)
        #expect(Set(recycled) == [appURL.path, support.resolvingSymlinksInPath().path])
        let entries = try log.entries()
        for path in recycled {
            let events = entries.filter { $0.path == path }
            #expect(events.map(\.phase) == ["intent", "result"])
            #expect(events[0].operationID == events[1].operationID)
            #expect(events[1].result == "success")
        }
        #expect(entries.filter { $0.result == "rejected" }.count == 1)
    }

    @MainActor @Test func commandValidationWriteAheadAndPermissionFallback() async throws {
        let tree = try TemporaryTree()
        let appURL = try tree.file("Example.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        let appID = try #require(FileIdentity.capture(atPath: appURL.path))
        let log = OperationLog(directory: tree.url.appendingPathComponent("audit"))
        let service = AppUninstallService(trashService: TrashService(log: log), runner: { executable, arguments in
            let preceding = try #require(log.entries().last)
            #expect(preceding.phase == "intent" && preceding.path == arguments.last)
            switch executable {
            case "/opt/homebrew/bin/brew":
                #expect(arguments == ["uninstall", "--cask", "example@beta+"])
                #expect(preceding.action == "brew_uninstall_cask")
            case "/usr/sbin/pkgutil":
                #expect(arguments == ["--forget", "com.vendor.example"])
                #expect(preceding.action == "pkgutil_forget")
                return .init(status: 1, output: Data(), error: "Permission denied")
            case "/usr/bin/osascript":
                #expect(arguments.count == 3 && arguments[0] == "-e" && arguments[2] == "com.vendor.example")
                #expect(arguments[1].contains("quoted form of (item 1 of argv)"))
                #expect(!arguments[1].contains("com.vendor.example"))
            default: Issue.record("Unexpected executable \(executable)")
            }
            return .init(status: 0, output: Data(), error: "")
        }, brewExecutable: { prefix in prefix == "/opt/homebrew" ? "/opt/homebrew/bin/brew" : nil })
        for token in ["--all", "a;true", "example\n", "example/other"] {
            let report = await service.uninstallHomebrewCask(
                token: token, brewPrefix: "/opt/homebrew", expectedAppURL: appURL, expectedIdentity: appID)
            #expect(report.caskResults?.first?.succeeded == false)
        }
        // #5: Missing identity or unrecognized prefix is rejected fail-closed.
        #expect(
            await service.uninstallHomebrewCask(
                token: "example@beta+", brewPrefix: "/opt/homebrew", expectedAppURL: appURL, expectedIdentity: nil
            ).caskResults?.first?.succeeded == false
        )
        #expect(
            await service.uninstallHomebrewCask(
                token: "example@beta+", brewPrefix: "/tmp/fakebrew", expectedAppURL: appURL, expectedIdentity: appID
            ).caskResults?.first?.succeeded == false
        )
        let invalid = await service.forgetPackages(["../pkg", "--all", "bad id", "com.vendor.example\n"])
        #expect(invalid.pkgForgetResults?.count == 4)
        #expect(invalid.pkgForgetResults?.allSatisfy { !$0.succeeded } == true)
        #expect(try log.entries().allSatisfy { $0.result == "rejected" })
        let cask = await service.uninstallHomebrewCask(
            token: "example@beta+", brewPrefix: "/opt/homebrew", expectedAppURL: appURL, expectedIdentity: appID)
        let pkg = await service.forgetPackages(["com.vendor.example", "com.vendor.example"])
        #expect(cask.caskResults?.first?.succeeded == true && cask.auditLogError == nil)
        #expect(pkg.pkgForgetResults?.count == 1 && pkg.pkgForgetResults?.first?.succeeded == true && pkg.auditLogError == nil)
        let entries = try log.entries().filter { $0.result != "rejected" }
        #expect(entries.map(\.result) == ["pending", "success", "pending", "failed", "pending", "success"])
        for i in stride(from: 0, to: entries.count, by: 2) {
            #expect(entries[i].operationID == entries[i + 1].operationID)
        }
    }

    @MainActor @Test func commandsFailClosedWhenAuditIntentCannotBeWritten() async throws {
        let tree = try TemporaryTree()
        let appURL = try tree.file("Example.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        let appID = try #require(FileIdentity.capture(atPath: appURL.path))
        let blocked = try tree.file("audit", bytes: 4)
        let service = AppUninstallService(trashService: TrashService(log: OperationLog(directory: blocked)),
            runner: { _, _ in
                Issue.record("Mutation ran without durable audit intent")
                return .init(status: 0, output: Data(), error: "")
            }, brewExecutable: { prefix in prefix == "/opt/homebrew" ? "/opt/homebrew/bin/brew" : nil })
        let cask = await service.uninstallHomebrewCask(
            token: "example", brewPrefix: "/opt/homebrew", expectedAppURL: appURL, expectedIdentity: appID)
        let pkg = await service.forgetPackages(["com.vendor.example"])
        #expect(cask.caskResults?.first?.succeeded == false && cask.auditLogError != nil)
        #expect(pkg.pkgForgetResults?.first?.succeeded == false && pkg.auditLogError != nil)
    }

    @Test func largeAndUnusedFilterRanksDormantHeavyAppsFirst() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        var recentBig = record(URL(fileURLWithPath: "/Applications/RecentBig.app"), name: "RecentBig")
        recentBig.sizeBytes = 5_000_000_000
        recentBig.lastUsedDate = now.addingTimeInterval(-3 * 86_400)

        var dormantHuge = record(URL(fileURLWithPath: "/Applications/DormantHuge.app"), name: "DormantHuge")
        dormantHuge.sizeBytes = 2_000_000_000
        dormantHuge.associatedBytes = 1_500_000_000
        dormantHuge.associatedCount = 4
        dormantHuge.lastUsedDate = now.addingTimeInterval(-180 * 86_400)

        var dormantSmall = record(URL(fileURLWithPath: "/Applications/DormantSmall.app"), name: "DormantSmall")
        dormantSmall.sizeBytes = 50_000_000
        dormantSmall.lastUsedDate = nil

        var appleDormant = record(URL(fileURLWithPath: "/System/Applications/AppleDormant.app"), name: "AppleDormant")
        appleDormant.installSource = .apple
        appleDormant.signingKind = .apple
        appleDormant.sizeBytes = 8_000_000_000
        appleDormant.lastUsedDate = nil

        var query = AppQuery()
        query.largeAndUnusedOnly = true
        let result = query.apply([recentBig, dormantSmall, dormantHuge, appleDormant], now: now)
        #expect(result.map(\.name) == ["DormantHuge", "DormantSmall"])
        #expect(AppColumn.size.text(for: dormantHuge) == Format.bytes(UInt64(3_500_000_000)))
        #expect(AppColumn.associatedSize.text(for: dormantHuge) == Format.bytes(UInt64(1_500_000_000)))
        #expect(AppColumn.associatedCount.text(for: dormantHuge) == Format.count(4))
    }

    @Test func byAppTreemapAggregatesBundleAndHighConfidenceDataOnly() {
        var alpha = record(URL(fileURLWithPath: "/Applications/Alpha.app"), name: "Alpha")
        alpha.sizeBytes = 200_000
        alpha.associatedBytes = 100_000
        // Year 2200 future mtime (> UInt32.max) must clamp safely without trapping.
        alpha.modifiedDate = Date(timeIntervalSince1970: Double(UInt32.max) + 1_000_000_000)
        var beta = record(URL(fileURLWithPath: "/Applications/Beta.app"), name: "Beta")
        beta.sizeBytes = 500_000

        let cacheItem = AppLeftoverItem(
            path: "/Users/test/Library/Caches/com.vendor.alpha",
            name: "com.vendor.alpha",
            sizeBytes: 100_000,
            confidence: .high,
            kind: .caches,
            reasonKey: "leftover.reason.bundleID",
            reasonDetail: "com.vendor.alpha",
            requiresAdmin: false
        )
        let sharedLowItem = AppLeftoverItem(
            path: "/Users/test/Library/Group Containers/TEAM.shared",
            name: "TEAM.shared",
            sizeBytes: 9_000_000,
            confidence: .low,
            kind: .groupContainers,
            reasonKey: "leftover.reason.sharedTeam",
            reasonDetail: "Beta",
            requiresAdmin: false
        )
        let footprints: [String: AppFootprintSummary] = [
            alpha.path: AppFootprintSummary(
                associatedBytes: 9_100_000,
                associatedCount: 2,
                highConfidenceBytes: 100_000,
                highConfidenceCount: 1,
                items: [cacheItem, sharedLowItem]
            )
        ]

        let tree = SpaceModel.buildByAppTree(apps: [alpha, beta], footprints: footprints)
        #expect(tree != nil)
        guard let tree else { return }
        // Root (800_000) -> Beta (500_000) + Alpha (300_000); sharedLowItem must be excluded.
        #expect(tree.nodeInfo(CoreTree.rootNode)?.allocSize == 800_000)
        let top = tree.children(of: CoreTree.rootNode)
        #expect(top.count == 2)
        #expect(tree.nodeName(top[0]) == "Beta")
        #expect(tree.nodeName(top[1]) == "Alpha")
        #expect(tree.nodeInfo(top[1])?.allocSize == 300_000)
        // Synthetic app group container has NO deletable path; only the bundle leaf owns `alpha.path`.
        #expect(tree.nodePath(top[1]) == nil)
        let bundleNode = tree.node(atPath: alpha.path)
        #expect(bundleNode != nil && bundleNode != top[1])
        #expect(tree.nodeInfo(bundleNode!)?.allocSize == alpha.sizeBytes)
        #expect(tree.node(atPath: cacheItem.path) != nil)
        #expect(tree.node(atPath: sharedLowItem.path) == nil)
        let layout = tree.computeLayout(width: 800, height: 600)
        #expect(layout != nil)
    }

    @MainActor @Test func appsModelExecutesSelectedLeftoversAndPkgForget() async throws {
        let tree = try TemporaryTree()
        let appURL = try tree.file("Example.app/Contents/Info.plist", bytes: 32)
            .deletingLastPathComponent().deletingLastPathComponent()
        let highCache = try tree.file("Library/Caches/com.vendor.example/data", bytes: 64).deletingLastPathComponent()
        let medDir = try tree.file("Library/Application Support/Example/note", bytes: 16).deletingLastPathComponent()
        let log = OperationLog(directory: tree.url.appendingPathComponent("audit"))

        var trashedPaths: [String] = []
        let lock = NSLock()
        let forgotten = LockedStrings()
        let trash = TrashService(log: log, home: tree.canonicalPath, recycle: { url in
            trashedPaths.append(url.path)
        })
        let uninstall = AppUninstallService(
            trashService: trash,
            runner: { executable, args in
                if executable == AppReceiptService.pkgutil, args.first == "--forget", let id = args.last {
                    lock.withLock { forgotten.append(id) }
                }
                return .init(status: 0, output: Data(), error: "")
            }
        )
        let leftover = AppLeftoverService(
            home: tree.canonicalPath,
            systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            receiptsRoot: tree.canonicalPath + "/receipts",
            zapCatalog: .init(rules: []),
            auditLogURL: log.fileURL
        )
        let defaults = UserDefaults(suiteName: "tessera.test.m5.\(UUID().uuidString)")!
        let model = AppsModel(
            defaults: defaults,
            trashService: trash,
            leftoverService: leftover,
            uninstallService: uninstall,
            fullDiskAccess: true
        )
        let app = record(appURL, receipts: ["com.vendor.example.pkg"])
        model.install([app])
        model.beginUninstall(for: app)

        let plan = leftover.buildUninstallPlan(for: app, allApps: [app], includeReceiptFiles: false)
        model.applyUninstallPlans([plan])
        // Only high confidence cache is selected by default; medium dir is unchecked.
        #expect(model.selectedLeftoverPaths.contains(highCache.resolvingSymlinksInPath().path))
        #expect(!model.selectedLeftoverPaths.contains(medDir.resolvingSymlinksInPath().path))

        await model.performTrash()
        guard case .finished(let report) = model.trashPhase else {
            Issue.record("Expected finished phase")
            return
        }
        #expect(report.failed.isEmpty)
        #expect(Set(trashedPaths) == [appURL.path, highCache.resolvingSymlinksInPath().path])
        #expect(lock.withLock { forgotten.values } == ["com.vendor.example.pkg"])
        #expect(model.lastPkgForgetResults.count == 1 && model.lastPkgForgetResults[0].succeeded)
    }

    @MainActor @Test func failedAppRemovalBlocksLeftoverDeletionAndPkgForget() async throws {
        let tree = try TemporaryTree()
        let appURL = try tree.file("Example.app/Contents/Info.plist", bytes: 32)
            .deletingLastPathComponent().deletingLastPathComponent()
        let highCache = try tree.file("Library/Caches/com.vendor.example/data", bytes: 64).deletingLastPathComponent()
        let log = OperationLog(directory: tree.url.appendingPathComponent("audit"))

        var trashedPaths: [String] = []
        let trash = TrashService(log: log, home: tree.canonicalPath, recycle: { url in
            trashedPaths.append(url.path)
        })
        let uninstall = AppUninstallService(
            trashService: trash,
            runner: { _, _ in
                Issue.record("pkgutil --forget must not run when app removal fails")
                return .init(status: 0, output: Data(), error: "")
            }
        )
        let leftover = AppLeftoverService(
            home: tree.canonicalPath,
            systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            receiptsRoot: tree.canonicalPath + "/receipts",
            zapCatalog: .init(rules: []),
            auditLogURL: log.fileURL
        )
        let defaults = UserDefaults(suiteName: "tessera.test.m5.fail.\(UUID().uuidString)")!
        let model = AppsModel(
            defaults: defaults,
            trashService: trash,
            leftoverService: leftover,
            uninstallService: uninstall,
            fullDiskAccess: true
        )
        let app = record(appURL, receipts: ["com.vendor.example.pkg"])
        model.install([app])
        model.beginUninstall(for: app)
        let plan = leftover.buildUninstallPlan(for: app, allApps: [app], includeReceiptFiles: false)
        model.applyUninstallPlans([plan])

        // Replace app bundle on disk AFTER review freeze so Phase 1 rejects it (identityChanged).
        try FileManager.default.moveItem(at: appURL, to: appURL.appendingPathExtension("old"))
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)

        await model.performTrash()
        guard case .finished(let report) = model.trashPhase else {
            Issue.record("Expected finished phase")
            return
        }
        #expect(trashedPaths.isEmpty)
        #expect(report.succeeded.isEmpty)
        #expect(report.failed.count == 2)
        #expect(FileManager.default.fileExists(atPath: highCache.path))
        #expect(model.lastPkgForgetResults.isEmpty)
    }

    @Test func zapExcludesUserContentIntermediateSymlinksAndRootLibraryJoinsCleanly() throws {
        // #12: Root `/Library` path joining never produces `//Library`.
        #expect(
            ZapRuleCatalog.expectedCanonicalPath(for: "/Library/LaunchAgents", under: "/Library")
                == "/Library/LaunchAgents"
        )
        // #1: Bundled rules never contain CloudStorage, Documents, Desktop, or Safari paths.
        for rule in ZapRuleCatalog.bundled.rules {
            for path in rule.trash {
                let lower = path.lowercased()
                #expect(!lower.hasPrefix("~/documents"))
                #expect(!lower.hasPrefix("~/desktop"))
                #expect(!lower.hasPrefix("~/library/cloudstorage"))
                #expect(!lower.hasPrefix("~/library/safari"))
            }
        }
        // #1 & #8: Runtime expansion rejects user-content folders AND intermediate symlinks inside Library.
        let tree = try TemporaryTree()
        let home = tree.canonicalPath
        try tree.file("Documents/Zoom/meeting.mp4", bytes: 32)
        try tree.file("Library/CloudStorage/Dropbox/secret.txt", bytes: 32)
        let victim = try tree.file("Library/Application Support/VictimApp/db.sqlite", bytes: 64)
        let googleDir = tree.url.appendingPathComponent("Library/Application Support/Google")
        try FileManager.default.createDirectory(at: googleDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: googleDir.appendingPathComponent("Chrome"),
            withDestinationURL: victim.deletingLastPathComponent()
        )
        #expect(ZapRuleCatalog.expandedPaths(for: "~/Documents/Zoom", home: home).isEmpty)
        #expect(ZapRuleCatalog.expandedPaths(for: "~/Library/CloudStorage/Dropbox", home: home).isEmpty)
        #expect(ZapRuleCatalog.expandedPaths(for: "~/Library/Application Support/Google/Chrome", home: home).isEmpty)
        #expect(ZapRuleCatalog.expandedPaths(for: "~/Library/Application Support/Google/Chrome/db.sqlite", home: home).isEmpty)
    }

    @Test func duplicateBundleIDAndOutOfInventoryBOMShareDowngradeAndFDAGate() throws {
        let tree = try TemporaryTree()
        let appA = try tree.file("Applications/Dup.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        let appB = try tree.file("UserApps/Dup.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        try tree.file("Library/Application Support/com.vendor.dup/data", bytes: 64)
        try tree.file("Library/Containers/com.vendor.dup/box", bytes: 64)

        let recA = record(appA, name: "Dup", bundleID: "com.vendor.dup", teamID: "")
        let recB = record(appB, name: "Dup", bundleID: "com.vendor.dup", teamID: "")

        // #3: Duplicate bundle ID copy forces ALL leftovers to Low & unchecked.
        let serviceWithFDA = AppLeftoverService(
            home: tree.canonicalPath,
            systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            zapCatalog: .init(rules: []),
            auditLogURL: nil,
            hasFullDiskAccess: true
        )
        let dupPlan = serviceWithFDA.buildUninstallPlan(for: recA, allApps: [recA, recB], includeReceiptFiles: false)
        #expect(!dupPlan.leftovers.isEmpty)
        #expect(dupPlan.leftovers.allSatisfy { $0.confidence == .low && !$0.defaultSelected && $0.reasonKey == "leftover.reason.sharedInstall" })

        // #4: Without FDA, `~/Library/Containers` is never enumerated.
        let serviceWithoutFDA = AppLeftoverService(
            home: tree.canonicalPath,
            systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            zapCatalog: .init(rules: []),
            auditLogURL: nil,
            hasFullDiskAccess: false
        )
        let noFDAPlan = serviceWithoutFDA.buildUninstallPlan(for: recA, allApps: [recA], includeReceiptFiles: false)
        #expect(!noFDAPlan.leftovers.contains { $0.kind == .containers })
        #expect(noFDAPlan.leftovers.contains { $0.kind == .applicationSupport })

        // #5: Cask info verifies configured appdir vs unverified fallback & multi-app casks.
        let json = try tree.file("opt/homebrew/Caskroom/dup/.metadata/1/a/Casks/dup.json", bytes: 0)
        let appsDirPath = tree.url.appendingPathComponent("Applications").standardizedFileURL.path
        try Data(#"{"config":{"explicit":{"appdir":"\#(appsDirPath)"}},"artifacts":[{"app":["Dup.app"]}]}"#.utf8).write(to: json)
        let unconfigured = try tree.file("opt/homebrew/Caskroom/custom/.metadata/1/a/Casks/custom.json", bytes: 0)
        try Data(#"{"artifacts":[{"app":["Custom.app"]}]}"#.utf8).write(to: unconfigured)
        let multi = try tree.file("opt/homebrew/Caskroom/suite/.metadata/1/a/Casks/suite.json", bytes: 0)
        try Data(#"{"config":{"default":{"appdir":"\#(appsDirPath)"}},"artifacts":[{"app":["SuiteA.app"]},{"app":["SuiteB.app"]}]}"#.utf8).write(to: multi)
        let casks = HomebrewCaskInfo(
            caskrooms: [tree.url.appendingPathComponent("opt/homebrew/Caskroom")],
            applicationsRoot: tree.url.appendingPathComponent("Applications")
        )
        #expect(casks.entry(for: appA)?.token == "dup")
        #expect(casks.entry(for: appA)?.isBrewUninstallable == true)
        #expect(casks.entry(for: appB) == nil)
        // Missing config.appdir -> NOT brew-uninstallable (could live in a custom --appdir!).
        let customApp = tree.url.appendingPathComponent("Applications/Custom.app")
        #expect(casks.entry(for: customApp)?.isBrewUninstallable == false)
        // Multi-app cask -> NOT single-app brew-uninstallable!
        let suiteA = tree.url.appendingPathComponent("Applications/SuiteA.app")
        #expect(casks.entry(for: suiteA)?.isMultiApp == true)
        #expect(casks.entry(for: suiteA)?.isBrewUninstallable == false)

        // P0 #3: Relative target with subdirectory (`Vendor/Tool.app`) preserves `Vendor/` and NEVER matches `/Applications/Tool.app`.
        let nestedCask = try tree.file("opt/homebrew/Caskroom/nested/.metadata/1/a/Casks/nested.json", bytes: 0)
        try Data(#"{"config":{"explicit":{"appdir":"\#(appsDirPath)"}},"artifacts":[{"app":["Tool.app",{"target":"Vendor/Tool.app"}]}]}"#.utf8)
            .write(to: nestedCask)
        // P1 #4: Multi-app cask installing same filename into two folders (`A/Tool.app` and `B/Tool.app`) is detected as multi-app!
        let sameNameMulti = try tree.file("opt/homebrew/Caskroom/twintool/.metadata/1/a/Casks/twintool.json", bytes: 0)
        try Data(#"{"config":{"explicit":{"appdir":"\#(appsDirPath)"}},"artifacts":[{"app":["A/Tool.app",{"target":"A/Tool.app"}]},{"app":["B/Tool.app",{"target":"B/Tool.app"}]}]}"#.utf8)
            .write(to: sameNameMulti)
        let casks2 = HomebrewCaskInfo(
            caskrooms: [tree.url.appendingPathComponent("opt/homebrew/Caskroom")],
            applicationsRoot: tree.url.appendingPathComponent("Applications")
        )
        #expect(casks2.entry(for: tree.url.appendingPathComponent("Applications/Tool.app")) == nil)
        #expect(casks2.entry(for: tree.url.appendingPathComponent("Applications/Vendor/Tool.app"))?.isBrewUninstallable == true)
        #expect(casks2.entry(for: tree.url.appendingPathComponent("Applications/A/Tool.app"))?.isMultiApp == true)
        #expect(casks2.entry(for: tree.url.appendingPathComponent("Applications/A/Tool.app"))?.isBrewUninstallable == false)
    }

    @MainActor @Test func spaceModeSwitchBackPreservesFDAGateAndUninstallerAuditErrorSurfaces() throws {
        // #13: Switching to By-App and back to Folders must NOT bypass FDA gate.
        let defaults = UserDefaults(suiteName: "tessera.test.space.fda.\(UUID().uuidString)")!
        let space = SpaceModel(defaults: defaults)
        space.updateFullDiskAccess(false)
        space.load(.home, userInitiated: false)
        #expect(space.phase == .awaitingAccess)
        space.setViewMode(.byApp)
        space.setViewMode(.folders)
        #expect(space.phase == .awaitingAccess)

        // Low/Note: Rejected bundled uninstaller still surfaces auditLogError when log write fails.
        let tree = try TemporaryTree()
        let blocked = try tree.file("audit-file", bytes: 4)
        let uninstall = AppUninstallService(trashService: TrashService(log: OperationLog(directory: blocked)))
        let res = uninstall.launchBundledUninstaller(
            at: "/nonexistent/Fake.app",
            expectedIdentity: nil,
            forApp: URL(fileURLWithPath: "/Applications/Fake.app"),
            expectedAppIdentity: nil
        )
        #expect(!res.succeeded)
        #expect(res.auditLogError != nil)
    }

    @MainActor @Test func symlinkAppParentChildRetentionFDARevocationAndReceiptsHardening() async throws {
        let tree = try TemporaryTree()
        let log = OperationLog(directory: tree.url.appendingPathComponent("audit"))

        // #1: Removing a `.app` symlink must NEVER trigger leftover cleanup or pkgutil --forget.
        let realTarget = try tree.file("External/Target.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        let symlinkApp = tree.url.appendingPathComponent("Applications/Target.app")
        try FileManager.default.createDirectory(at: symlinkApp.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkApp, withDestinationURL: realTarget)
        let targetCache = try tree.file("Library/Caches/com.vendor.target/cache", bytes: 64).deletingLastPathComponent()

        var trashed: [String] = []
        let trash = TrashService(log: log, home: tree.canonicalPath, recycle: { url in trashed.append(url.path) })
        let uninstall = AppUninstallService(trashService: trash, runner: { _, _ in
            Issue.record("No command should run for symlink .app removal")
            return .init(status: 0, output: Data(), error: "")
        })
        let leftover = AppLeftoverService(
            home: tree.canonicalPath,
            systemLibraryRoot: tree.canonicalPath + "/SystemLibrary",
            receiptsRoot: tree.canonicalPath + "/receipts",
            zapCatalog: .init(rules: []),
            auditLogURL: log.fileURL,
            hasFullDiskAccess: true
        )
        let defaults = UserDefaults(suiteName: "tessera.test.m5.p0.\(UUID().uuidString)")!
        let symModel = AppsModel(
            defaults: defaults, trashService: trash, leftoverService: leftover,
            uninstallService: uninstall, fullDiskAccess: true)
        let symRec = record(symlinkApp, name: "Target", bundleID: "com.vendor.target", receipts: ["com.vendor.target"])
        symModel.install([symRec])
        symModel.beginUninstall(for: symRec)
        await symModel.performTrash()
        #expect(trashed == [symlinkApp.path])
        #expect(FileManager.default.fileExists(atPath: targetCache.path))

        // #2: Batch parent/child retention — Chrome succeeds, 1Password fails -> Chrome parent dir skipped!
        let chromeApp = try tree.file("Applications/Chrome.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        let opApp = try tree.file("Applications/1Password.app/Contents/Info.plist", bytes: 16)
            .deletingLastPathComponent().deletingLastPathComponent()
        let chromeProfile = try tree.file("Library/Application Support/Google/Chrome/Default/prefs", bytes: 32)
            .deletingLastPathComponent().deletingLastPathComponent()
        let opBridge = try tree.file("Library/Application Support/Google/Chrome/NativeMessagingHosts/1p.json", bytes: 16)

        var batchTrashed: [String] = []
        let batchTrash = TrashService(log: log, home: tree.canonicalPath, recycle: { url in batchTrashed.append(url.path) })
        let batchModel = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.test.m5.batch.\(UUID().uuidString)")!,
            trashService: batchTrash, leftoverService: leftover,
            uninstallService: AppUninstallService(trashService: batchTrash), fullDiskAccess: true)
        let chromeRec = record(chromeApp, name: "Chrome", bundleID: "com.google.Chrome")
        let opRec = record(opApp, name: "1Password", bundleID: "com.1password.1password")
        batchModel.install([chromeRec, opRec])
        batchModel.setChecked(chromeRec, true)
        batchModel.setChecked(opRec, true)
        batchModel.beginTrashReview()
        let chromeItem = AppLeftoverItem(
            path: chromeProfile.resolvingSymlinksInPath().path, name: "Chrome", sizeBytes: 32,
            confidence: .high, kind: .zapRule, reasonKey: "leftover.reason.zap", reasonDetail: "google-chrome", requiresAdmin: false)
        let opItem = AppLeftoverItem(
            path: opBridge.resolvingSymlinksInPath().path, name: "1p.json", sizeBytes: 16,
            confidence: .high, kind: .zapRule, reasonKey: "leftover.reason.zap", reasonDetail: "1password", requiresAdmin: false)
        batchModel.applyUninstallPlans([
            AppUninstallPlan(app: chromeRec, leftovers: [chromeItem], pkgReceiptIDs: [], caskToken: nil, caskPrefix: nil, bundledUninstallerPath: nil, matchedZapRule: true),
            AppUninstallPlan(app: opRec, leftovers: [opItem], pkgReceiptIDs: [], caskToken: nil, caskPrefix: nil, bundledUninstallerPath: nil, matchedZapRule: true),
        ])
        // Simulate 1Password failing Phase 1 (replaced on disk after freeze).
        try FileManager.default.moveItem(at: opApp, to: opApp.appendingPathExtension("old"))
        try FileManager.default.createDirectory(at: opApp, withIntermediateDirectories: true)
        await batchModel.performTrash()
        #expect(batchTrashed == [chromeApp.path])
        #expect(FileManager.default.fileExists(atPath: opBridge.path))

        // #7: Revoking FDA (`true -> false`) clears stale cached footprints,
        // while a repeated `false -> false` probe does NOT wipe user review checkboxes!
        batchModel.applyFootprints([chromeRec.path: AppFootprintSummary(associatedBytes: 99, associatedCount: 1, highConfidenceBytes: 99, highConfidenceCount: 1, items: [chromeItem])])
        #expect(!batchModel.footprintsByAppPath.isEmpty)
        batchModel.updateFullDiskAccess(false)
        #expect(batchModel.footprintsByAppPath.isEmpty)

        let repeatModel = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.test.m5.repeatfda.\(UUID().uuidString)")!,
            trashService: batchTrash, leftoverService: leftover,
            uninstallService: AppUninstallService(trashService: batchTrash), fullDiskAccess: false)
        repeatModel.install([chromeRec])
        repeatModel.beginUninstall(for: chromeRec)
        repeatModel.applyUninstallPlans([
            AppUninstallPlan(app: chromeRec, leftovers: [chromeItem], pkgReceiptIDs: [], caskToken: nil, caskPrefix: nil, bundledUninstallerPath: nil, matchedZapRule: true)
        ])
        repeatModel.setLeftoverSelected(chromeItem, false)
        #expect(!repeatModel.isLeftoverSelected(chromeItem))
        repeatModel.updateFullDiskAccess(false)
        #expect(!repeatModel.isLeftoverSelected(chromeItem))

        // #8 & #11: Docker container forced to Low even on exact bundleID match; dot-segment & first-segment wildcards rejected.
        try tree.file("Library/Containers/com.docker.docker/Data/vms/disk.raw", bytes: 64)
        let dockerApp = record(tree.url.appendingPathComponent("Applications/Docker.app"), name: "Docker", bundleID: "com.docker.docker")
        let dockerItems = leftover.scanFootprint(for: dockerApp, allApps: [dockerApp]).items
        let dockerContainer = try #require(dockerItems.first { $0.name == "com.docker.docker" })
        #expect(dockerContainer.confidence == .low && !dockerContainer.defaultSelected)
        #expect(ZapRuleCatalog.expandedPaths(for: "~/*/cache", home: tree.canonicalPath).isEmpty)
        #expect(ZapRuleCatalog.expandedPaths(for: "/*/Library/Caches/foo", home: tree.canonicalPath).isEmpty)
        #expect(ZapRuleCatalog.expandedPaths(for: "~/./.android/keys", home: tree.canonicalPath).isEmpty)

        // #9 & #10: Root `/` prefix without FDA returns safe `/Library/...` payload while excluding `/var/db/receipts` descendants!
        let safeSysFile = try tree.file("SafePayload/agent.plist", bytes: 16)
        let receiptFile = try tree.file("receipts/com.vendor.root.plist", bytes: 16)
        let rootPkgInfo = try PropertyListSerialization.data(
            fromPropertyList: ["pkgid": "com.vendor.root", "volume": "/", "install-location": ""],
            format: .xml, options: 0)
        let relSafe = String(safeSysFile.resolvingSymlinksInPath().path.dropFirst())
        let relReceipt = String(receiptFile.resolvingSymlinksInPath().path.dropFirst())
        let receiptReader = AppReceiptService(
            home: tree.canonicalPath,
            selfBundle: URL(fileURLWithPath: "/Applications/FakeTessera.app"),
            auditLogURL: log.fileURL,
            hasFullDiskAccess: false,
            receiptsRoot: tree.url.appendingPathComponent("receipts").path,
            runner: { _, args in
                if args.first == "--pkg-info-plist" { return .init(status: 0, output: rootPkgInfo, error: "") }
                return .init(status: 0, output: Data("\(relSafe)\n\(relReceipt)\n".utf8), error: "")
            }
        )
        let payloadPaths = receiptReader.receiptPaths(for: ["com.vendor.root"])
        #expect(payloadPaths == [safeSysFile.resolvingSymlinksInPath().path])
    }
}

private final class LockedStrings: @unchecked Sendable {
    var values: [String] = []
    func append(_ value: String) { values.append(value) }
}
