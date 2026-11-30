import Foundation
import Testing

@testable import Tessera

/// Writes a minimal, unsigned `.app` bundle with a thin arm64 Mach-O header.
private func makeFakeApp(
    in directory: URL, name: String, info: [String: Any], machHeader: [UInt8]? = nil
) throws -> URL {
    let app = directory.appendingPathComponent("\(name).app")
    let macOS = app.appendingPathComponent("Contents/MacOS")
    try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
    var plist = info
    plist["CFBundleExecutable"] = name
    let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    try data.write(to: app.appendingPathComponent("Contents/Info.plist"))
    var header = machHeader ?? [0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01]
    header += [UInt8](repeating: 0, count: 64_000)
    try Data(header).write(to: macOS.appendingPathComponent(name))
    return app
}

private func record(
    _ name: String, size: UInt64, publisher: String = "", bundleID: String = "",
    signing: AppSigningKind = .developerID, source: AppInstallSource = .manual, installDate: Date? = nil
) -> AppRecord {
    AppRecord(
        path: "/Applications/\(name).app", name: name, sizeBytes: size, version: "1.0", bundleID: bundleID,
        minOS: "14.0", publisher: publisher, certificate: "", signingKind: signing, teamID: "",
        installDate: installDate, modifiedDate: nil, lastUsedDate: nil, installSource: source,
        architecture: .appleSilicon, isSystemLocation: false)
}

@Suite("Apps inventory")
struct AppInventoryTests {
    @Test func readsMetadataOfABundle() throws {
        let temp = try TemporaryTree("tessera-apps")
        let app = try makeFakeApp(
            in: temp.url, name: "Fixture",
            info: [
                "CFBundleIdentifier": "com.example.fixture",
                "CFBundleShortVersionString": "1.2",
                "CFBundleVersion": "34",
                "LSMinimumSystemVersion": "14.0",
                "NSHumanReadableCopyright": "Copyright © 2021-2024 Acme Corp. All rights reserved.",
            ])

        let record = try #require(AppInventoryService.record(for: app))
        #expect(record.name == "Fixture")
        #expect(record.version == "1.2 (34)")
        #expect(record.bundleID == "com.example.fixture")
        #expect(record.minOS == "14.0")
        #expect(record.architecture == .appleSilicon)
        #expect(record.signingKind == .unsigned || record.signingKind == .adHoc)
        #expect(record.publisher == "Acme Corp")
        #expect(record.installSource == .manual)
        #expect(record.sizeBytes >= 64_000)
        #expect(record.installDate != nil)
        #expect(record.modifiedDate != nil)
        #expect(record.path == app.path)
        #expect(record.installLocation == temp.url.path)
        #expect(AppInventoryService.record(for: temp.url.appendingPathComponent("Missing.app")) == nil)
    }

    @Test func findsNestedBundlesAndScansConcurrently() async throws {
        let temp = try TemporaryTree("tessera-apps")
        _ = try makeFakeApp(in: temp.url, name: "Top", info: ["CFBundleIdentifier": "com.example.top"])
        _ = try makeFakeApp(
            in: temp.url.appendingPathComponent("Utilities"), name: "Nested",
            info: ["CFBundleIdentifier": "com.example.nested"])
        try temp.file("readme.txt", bytes: 10)

        let bundles = AppInventoryService.appBundles(in: [temp.url, temp.url])
        #expect(Set(bundles.map(\.lastPathComponent)) == ["Top.app", "Nested.app"])

        let records = await AppInventoryService().scan(
            options: .init(includeSystem: false, roots: [temp.url], maxConcurrency: 2))
        #expect(Set(records.map(\.bundleID)) == ["com.example.top", "com.example.nested"])
    }

    @Test func readsRealSystemAppSignature() throws {
        let calculator = URL(fileURLWithPath: "/System/Applications/Calculator.app")
        guard FileManager.default.fileExists(atPath: calculator.path) else { return }
        let record = try #require(AppInventoryService.record(for: calculator))
        #expect(record.signingKind == .apple)
        #expect(record.installSource == .apple)
        #expect(record.publisher == "Apple Inc.")
        #expect(record.bundleID == "com.apple.calculator")
        #expect(!record.certificate.isEmpty)
        #expect([.universal, .appleSilicon].contains(record.architecture))
        #expect(record.isApple)
    }

    @Test func classifiesCertificatesAndParsesNames() {
        #expect(
            AppInventoryService.classify(
                leafCommonName: "Developer ID Application: Google LLC (EQHXZ8M8AV)", rootCommonName: "Apple Root CA")
                == .developerID)
        #expect(
            AppInventoryService.classify(
                leafCommonName: "Apple Mac OS Application Signing", rootCommonName: "Apple Root CA") == .appStore)
        #expect(AppInventoryService.classify(leafCommonName: "Software Signing", rootCommonName: "Apple Root CA") == .apple)
        #expect(
            AppInventoryService.classify(leafCommonName: "Apple Development: a@b.c (X)", rootCommonName: "Apple Root CA")
                == .development)
        #expect(AppInventoryService.classify(leafCommonName: "Tessera Dev", rootCommonName: nil) == .selfSigned)
        #expect(
            AppInventoryService.organization(fromCommonName: "Developer ID Application: Google LLC (EQHXZ8M8AV)")
                == "Google LLC")
        #expect(AppInventoryService.publisher(fromCopyright: "© 2024 Foo Bar Ltd") == "Foo Bar Ltd")
        #expect(AppInventoryService.publisher(fromCopyright: "") == nil)
    }

    @Test func readsMachOArchitectures() {
        func fat(_ cpus: [UInt32]) -> Data {
            var bytes: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, UInt8(cpus.count)]
            for cpu in cpus {
                bytes += withUnsafeBytes(of: cpu.bigEndian, Array.init)
                bytes += [UInt8](repeating: 0, count: 16)
            }
            return Data(bytes)
        }
        let arm = AppInventoryService.cpuTypeARM64
        let intel = AppInventoryService.cpuTypeX86_64
        #expect(AppInventoryService.architecture(ofHeader: fat([intel, arm])) == .universal)
        #expect(AppInventoryService.architecture(ofHeader: fat([arm])) == .appleSilicon)
        #expect(
            AppInventoryService.architecture(ofHeader: Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0, 0, 0x01])) == .intel)
        #expect(AppInventoryService.architecture(ofHeader: Data("#!/bin/sh\n".utf8)) == .unknown)
    }

    @Test func recognisesHomebrewCaskMetadata() throws {
        let room = try TemporaryTree("tessera-caskroom")
        try room.file("firefox/.metadata/130.0/20240101000000.000/Casks/firefox.json", bytes: 0)
        let json = room.url.appendingPathComponent("firefox/.metadata/130.0/20240101000000.000/Casks/firefox.json")
        try Data(#"{"artifacts":[{"app":["Firefox.app"]}]}"#.utf8).write(to: json)
        let names = AppInventoryService.homebrewCaskApps(caskrooms: [room.url])
        #expect(names.contains("Firefox.app"))
    }
}

@Suite("Apps table query and columns")
struct AppQueryTests {
    private let records = [
        record("Visual Studio Code", size: 600, publisher: "Microsoft Corporation", bundleID: "com.microsoft.VSCode",
            source: .homebrew, installDate: Date(timeIntervalSince1970: 300)),
        record("Safari", size: 200, publisher: "Apple Inc.", bundleID: "com.apple.Safari", signing: .apple,
            source: .apple, installDate: Date(timeIntervalSince1970: 100)),
        record("Fixture", size: 900, publisher: "", bundleID: "dev.local.fixture", signing: .unsigned,
            installDate: Date(timeIntervalSince1970: 200)),
        record("Pages", size: 450, publisher: "Apple Inc.", bundleID: "com.apple.iWork.Pages", signing: .appStore,
            source: .appStore),
    ]

    @Test func sortsByAnyColumnBothWays() {
        var query = AppQuery(sortColumn: .size, ascending: false)
        #expect(query.apply(records).map(\.name) == ["Fixture", "Visual Studio Code", "Pages", "Safari"])
        query.ascending = true
        #expect(query.apply(records).map(\.name) == ["Safari", "Pages", "Visual Studio Code", "Fixture"])
        query = AppQuery(sortColumn: .name, ascending: true)
        #expect(query.apply(records).map(\.name) == ["Fixture", "Pages", "Safari", "Visual Studio Code"])
        query = AppQuery(sortColumn: .installDate, ascending: false)
        #expect(query.apply(records).first?.name == "Visual Studio Code")
        #expect(query.apply(records).last?.name == "Pages")  // no date sorts last
        query = AppQuery(sortColumn: .certificate, ascending: true)
        #expect(query.apply(records).first?.signingKind == .apple)
    }

    @Test func searchesFieldsAndFuzzyNames() {
        func names(_ text: String) -> Set<String> { Set(AppQuery(searchText: text).apply(records).map(\.name)) }
        #expect(names("microsoft") == ["Visual Studio Code"])
        #expect(names("vsc") == ["Visual Studio Code"])  // subsequence of the name
        #expect(names("com.apple") == ["Safari", "Pages"])
        #expect(names("APPLE inc") == ["Safari", "Pages"])  // tokens, case-insensitive
        #expect(names("fixture local") == ["Fixture"])
        #expect(names("/applications/pag") == ["Pages"])  // path
        #expect(names("zzz").isEmpty)
        #expect(names("  ").count == 4)
    }

    @Test func filtersBySource() {
        func names(_ filter: AppSourceFilter) -> Set<String> {
            Set(AppQuery(source: filter).apply(records).map(\.name))
        }
        #expect(names(.all).count == 4)
        #expect(names(.apple) == ["Safari"])
        #expect(names(.thirdParty) == ["Visual Studio Code", "Fixture", "Pages"])
        #expect(names(.homebrew) == ["Visual Studio Code"])
        #expect(names(.appStore) == ["Pages"])
        #expect(names(.unsigned) == ["Fixture"])
        let summary = AppInventorySummary(records)
        #expect(summary.count == 4 && summary.totalBytes == 2_150 && summary.unsigned == 1 && summary.homebrew == 1)
    }

    @Test func columnSettingsPersistAndKeepName() throws {
        let suite = "tessera-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(AppColumn.allCases.count == 16)
        #expect(AppColumn.defaultVisible.count == 7)
        var settings = AppColumnSettings.load(from: defaults)
        #expect(settings.visible == AppColumn.defaultVisible)
        settings.toggle(.bundleID)
        settings.setVisible(.publisher, false)
        settings.setVisible(.name, false)  // ignored
        settings.save(to: defaults)

        let restored = AppColumnSettings.load(from: defaults)
        #expect(restored.isVisible(.bundleID))
        #expect(!restored.isVisible(.publisher))
        #expect(restored.isVisible(.name))
        #expect(restored == settings)
        #expect(AppColumn.size.text(for: records[0]) == Format.bytes(UInt64(600)))
    }
}

@Suite("No folder prompts without Full Disk Access")
struct ProtectedLocationTests {
    @Test func recognisesGuardedFolders() {
        let home = "/Users/tester"
        #expect(ProtectedLocations.contains("/Users/tester/Desktop", home: home))
        #expect(ProtectedLocations.contains("/Users/tester/Documents/Work/App.app", home: home))
        #expect(ProtectedLocations.contains("/Users/tester/Downloads", home: home))
        #expect(ProtectedLocations.contains("/Users/tester/Library/Mail/V10", home: home))
        #expect(ProtectedLocations.contains("/System/Volumes/Data/Users/tester/Desktop", home: home))
        #expect(ProtectedLocations.contains("/Volumes/External/App.app", home: home))
        #expect(ProtectedLocations.contains("/Users/tester/Applications/../Downloads/X.app", home: home))
        #expect(!ProtectedLocations.contains("/Users/tester", home: home))
        #expect(!ProtectedLocations.contains("/Users/tester/Applications/Foo.app", home: home))
        #expect(!ProtectedLocations.contains("/Users/tester/DesktopPictures", home: home))
        #expect(!ProtectedLocations.contains("/Applications/Foo.app", home: home))
        #expect(!ProtectedLocations.contains("/Users/tester/code", home: home))
    }

    @Test func skipsAppLinksIntoGuardedFoldersWithoutTouchingThem() throws {
        let temp = try TemporaryTree("tessera-links")
        // Directory listings report `/private/var/…`; keep every path canonical.
        let base = URL(fileURLWithPath: temp.canonicalPath, isDirectory: true)
        let home = base.appendingPathComponent("home").path
        let root = base.appendingPathComponent("Applications", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        _ = try makeFakeApp(in: root, name: "Plain", info: [:])
        // Targets need not exist: the check is lexical and never reads them.
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("Linked.app").path,
            withDestinationPath: home + "/Downloads/Linked.app")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("Relative.app").path,
            withDestinationPath: "../home/Desktop/Relative.app")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("Docs").path,
            withDestinationPath: home + "/Documents/Apps")
        // A link chain that only later enters a guarded folder.
        let hop = base.appendingPathComponent("hop.app").path
        try fm.createSymbolicLink(atPath: hop, withDestinationPath: home + "/Downloads/Deep.app")
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("Chained.app").path, withDestinationPath: hop)

        let guarded = AppInventoryService.appBundles(in: [root], skippingProtectedLinks: true, home: home)
        #expect(guarded.map(\.lastPathComponent) == ["Plain.app"])

        let open = AppInventoryService.appBundles(in: [root], skippingProtectedLinks: false, home: home)
        #expect(Set(open.map(\.lastPathComponent)) == ["Plain.app", "Linked.app", "Relative.app", "Chained.app"])

        #expect(AppInventoryService.leadsIntoProtectedLocation(root.appendingPathComponent("Chained.app"), home: home))
        #expect(!AppInventoryService.leadsIntoProtectedLocation(root.appendingPathComponent("Plain.app"), home: home))
        // A guarded root (for example ~/Applications linked into ~/Desktop) is skipped as a whole.
        let linkedRoot = base.appendingPathComponent("LinkedRoot").path
        try fm.createSymbolicLink(atPath: linkedRoot, withDestinationPath: home + "/Desktop/Apps")
        #expect(
            AppInventoryService.appBundles(
                in: [URL(fileURLWithPath: linkedRoot)], skippingProtectedLinks: true, home: home
            ).isEmpty)
    }
}

@Suite("Apps checkboxes for batch deletion")
@MainActor
struct AppsCheckTests {
    private func makeModel() throws -> (AppsModel, UserDefaults, String) {
        let suite = "tessera-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let service = TrashService(
            log: OperationLog(directory: FileManager.default.temporaryDirectory.appendingPathComponent(suite)),
            home: "/Users/tester",
            selfBundle: URL(fileURLWithPath: "/Applications/Tessera.app"))
        return (AppsModel(defaults: defaults, inventoryRoots: [], trashService: service), defaults, suite)
    }

    private var sample: [AppRecord] {
        var calculator = record("Calculator", size: 50, publisher: "Apple Inc.", signing: .apple, source: .apple)
        calculator.path = "/System/Applications/Calculator.app"
        calculator.isSystemLocation = true
        var tessera = record("Tessera", size: 5, signing: .selfSigned)
        tessera.path = "/Applications/Tessera.app"
        return [
            record("Visual Studio Code", size: 600, publisher: "Microsoft Corporation", source: .homebrew),
            record("Fixture", size: 900, signing: .unsigned),
            record("Pages", size: 450, publisher: "Apple Inc.", signing: .appStore, source: .appStore),
            calculator,
            tessera,
        ]
    }

    @Test func checksRowsAndTotalsSizes() throws {
        let (apps, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let records = sample
        apps.install(records)

        apps.setChecked(records[0], true)
        apps.setChecked(records[1], true)
        #expect(apps.checkedPaths.count == 2)
        #expect(apps.checkedApps.map(\.name) == ["Fixture", "Visual Studio Code"])
        #expect(apps.checkedTotalBytes == 1_500)

        apps.toggleChecked(records[1])
        #expect(apps.checkedApps.map(\.name) == ["Visual Studio Code"])
        #expect(apps.checkedTotalBytes == 600)
        apps.setChecked(records[0], false)
        #expect(apps.checkedPaths.isEmpty && apps.checkedTotalBytes == 0)
    }

    @Test func systemAppsAndTesseraCannotBeChecked() throws {
        let (apps, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        let records = sample
        apps.install(records)

        #expect(!apps.canCheck(records[3]))  // /System/Applications
        #expect(!apps.canCheck(records[4]))  // Tessera itself
        #expect(apps.canCheck(records[2]))  // App Store apps outside /System may be deleted
        apps.setChecked(records[3], true)
        apps.setChecked(records[4], true)
        #expect(apps.checkedPaths.isEmpty)
    }

    @Test func checkAllFollowsSearchAndFilter() throws {
        let (apps, defaults, suite) = try makeModel()
        defer { defaults.removePersistentDomain(forName: suite) }
        apps.install(sample)

        #expect(apps.checkableVisibleCount == 3)
        apps.checkAllVisible()
        #expect(Set(apps.checkedApps.map(\.name)) == ["Visual Studio Code", "Fixture", "Pages"])
        #expect(apps.checkedTotalBytes == 1_950)
        apps.uncheckAll()
        #expect(apps.checkedPaths.isEmpty)

        apps.query.searchText = "microsoft"
        apps.checkAllVisible()
        #expect(apps.checkedApps.map(\.name) == ["Visual Studio Code"])

        apps.query.searchText = ""
        apps.query.source = .unsigned
        apps.checkAllVisible()
        #expect(Set(apps.checkedApps.map(\.name)) == ["Visual Studio Code", "Fixture"])

        apps.query.source = .apple
        #expect(apps.checkableVisibleCount == 0)  // only Calculator, which is protected

        // Checks of apps that disappear after a reload are dropped.
        apps.install(sample.filter { $0.name != "Fixture" })
        #expect(apps.checkedApps.map(\.name) == ["Visual Studio Code"])
        #expect(apps.checkedTotalBytes == 600)
    }
}

@Suite("Space waits for Full Disk Access")
@MainActor
struct SpaceAccessGateTests {
    private func makeSpace(location: String) throws -> (SpaceModel, UserDefaults, String) {
        let suite = "tessera-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(location, forKey: SpaceModel.locationKey)
        return (SpaceModel(defaults: defaults), defaults, suite)
    }

    @Test func homeAndStartupDiskNeverScanWithoutAccess() throws {
        for location in ["home", "startupDisk"] {
            let (space, defaults, suite) = try makeSpace(location: location)
            defer { defaults.removePersistentDomain(forName: suite) }

            // Access not known yet: nothing starts.
            space.activate()
            #expect(space.phase == .awaitingAccess)
            #expect(!space.isScanning && !space.hasTree && space.progress == nil)

            // Access known to be missing: still nothing.
            space.updateFullDiskAccess(false)
            #expect(space.phase == .awaitingAccess)
            space.rescan()
            #expect(space.phase == .awaitingAccess && !space.isScanning)
            space.load(.home)
            #expect(space.phase == .awaitingAccess)
            space.load(.startupDisk)
            #expect(space.phase == .awaitingAccess)
            #expect(!space.isScanning && !space.hasTree)
        }
    }

    @Test func alternativesWorkWithoutAccess() throws {
        let (space, defaults, suite) = try makeSpace(location: "home")
        defer { defaults.removePersistentDomain(forName: suite) }
        space.updateFullDiskAccess(false)
        space.activate()
        #expect(space.phase == .awaitingAccess)

        space.load(.demo)
        #expect(space.phase == .ready)
        #expect(space.hasTree)
        // A protected folder restored at launch waits; the same folder picked by the user does not.
        let desktop = SpaceLocation.homePath + "/Desktop"
        #expect(SpaceModel.requiresFullDiskAccess(.folder(desktop), userInitiated: false))
        #expect(!SpaceModel.requiresFullDiskAccess(.folder(desktop), userInitiated: true))
        #expect(!SpaceModel.requiresFullDiskAccess(.folder("/Applications"), userInitiated: false))
        #expect(SpaceModel.requiresFullDiskAccess(.home, userInitiated: true))
        #expect(SpaceModel.requiresFullDiskAccess(.startupDisk, userInitiated: true))
        #expect(!SpaceModel.requiresFullDiskAccess(.demo, userInitiated: false))
    }

    @Test func grantingAccessStartsTheHeldBackLocation() throws {
        let (space, defaults, suite) = try makeSpace(location: "startupDisk")
        defer { defaults.removePersistentDomain(forName: suite) }
        space.updateFullDiskAccess(false)
        space.activate()
        #expect(space.phase == .awaitingAccess)

        space.updateFullDiskAccess(true)
        #expect(space.fullDiskAccess == true)
        #expect(space.phase != .awaitingAccess)
        #expect(space.location == .startupDisk)
        // Stop before any real work runs (the cache read task has not started yet).
        space.load(.demo)
        #expect(space.phase == .ready)
    }
}
