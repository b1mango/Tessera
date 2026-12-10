import Foundation
import SQLite3
import Testing

@testable import Tessera

private struct M7Fixture {
    let tree: TemporaryTree

    init() throws { tree = try TemporaryTree("tessera-m7") }

    func url(_ path: String) -> URL {
        URL(fileURLWithPath: ZapRuleCatalog.joinPath(tree.canonicalPath, path))
    }

    @discardableResult
    func file(_ path: String, bytes: Int = 512) throws -> URL {
        try tree.file(path, bytes: bytes)
        return url(path)
    }

    @discardableResult
    func plist(_ path: String, _ values: [String: Any]) throws -> URL {
        let u = url(path)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: u)
        return u
    }

    func bundle(_ path: String, id: String) throws {
        try plist(path + "/Contents/Info.plist", ["CFBundleIdentifier": id])
    }

    func app(
        _ path: String,
        id: String,
        name: String,
        isApple: Bool = false,
        lastUsedDate: Date? = nil
    ) throws -> AppRecord {
        try bundle(path, id: id)
        return AppRecord(
            path: url(path).path,
            name: name,
            sizeBytes: 1024,
            version: "1.0",
            bundleID: id,
            minOS: "14.0",
            publisher: isApple ? "Apple Inc." : "Vendor",
            certificate: "",
            signingKind: isApple ? .apple : .developerID,
            teamID: "",
            installDate: nil,
            modifiedDate: nil,
            lastUsedDate: lastUsedDate,
            installSource: .manual,
            architecture: .appleSilicon,
            isSystemLocation: isApple
        )
    }

    func createSQLiteDB(_ relativePath: String, sql: String) throws -> URL {
        let dbURL = url(relativePath)
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var db: OpaquePointer?
        try #require(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if let errMsg {
            let msg = String(cString: errMsg)
            sqlite3_free(errMsg)
            Issue.record("SQLite fixture error: \(msg)")
        }
        try #require(rc == SQLITE_OK)
        return dbURL
    }
}

private final class LockedCommands: @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(String, [String])] = []

    func record(_ executable: String, _ args: [String]) {
        lock.withLock { log.append((executable, args)) }
    }

    var all: [(String, [String])] {
        lock.withLock { log }
    }
}

@Suite("M7 TCC audit, reset and uninstall integration")
struct M7TCCAuditTests {
    @Test func missingUserDatabaseIsOptionalButSymlinksAndMissingSystemDatabaseAreErrors() throws {
        let fixture = try M7Fixture()
        let system = try fixture.createSQLiteDB("System/TCC.db", sql: """
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, allowed INTEGER);
            INSERT INTO access VALUES ('kTCCServiceCamera', 'com.vendor.cam', 0, 1);
            """)
        func scan(_ user: String, _ systemPath: String) -> TCCAuditReport {
            TCCAuditService(userDatabasePath: fixture.url(user).path, systemDatabasePath: systemPath,
                hasFullDiskAccess: true, systemAppRoots: [], runningBundleIDsProvider: { [] },
                isBundleIDRegistered: { _ in false }).scan(installedApps: [])
        }
        for path in ["AbsentParent/TCC.db", "System/absent.db"] {
            let report = scan(path, system.path)
            #expect(report.userDatabaseError == nil && report.systemDatabaseError == nil)
            #expect(report.entries.count == 1 && report.entries.first?.scope == .system)
        }
        try FileManager.default.createSymbolicLink(at: fixture.url("db-link"), withDestinationURL: system)
        try FileManager.default.createSymbolicLink(at: fixture.url("dir-link"), withDestinationURL: system.deletingLastPathComponent())
        for path in ["db-link", "dir-link/TCC.db"] {
            let report = scan(path, system.path)
            #expect(report.userDatabaseError != nil && report.systemDatabaseError == nil)
            #expect(report.entries.count == 1 && report.entries.first?.scope == .system)
        }
        #expect(scan("System/TCC.db", fixture.url("MissingSystem/TCC.db").path).systemDatabaseError != nil)
    }

    @Test func requiresFullDiskAccessWithoutTouchingDatabases() throws {
        let fixture = try M7Fixture()
        let userDB = try fixture.createSQLiteDB(
            "User/TCC.db",
            sql: """
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, last_modified INTEGER, indirect_object_identifier TEXT);
            INSERT INTO access VALUES ('kTCCServiceCamera', 'com.vendor.cam', 0, 2, 1700000000, 'UNUSED');
            """
        )
        let service = TCCAuditService(
            userDatabasePath: userDB.path,
            systemDatabasePath: fixture.url("System/Missing.db").path,
            hasFullDiskAccess: false,
            systemAppRoots: [],
            runningBundleIDsProvider: { [] },
            isBundleIDRegistered: { _ in false }
        )
        let report = service.scan(installedApps: [])
        #expect(report.requiresFullDiskAccess)
        #expect(report.entries.isEmpty)
        #expect(report.userDatabaseError == nil && report.systemDatabaseError == nil)
    }

    @Test func readsModernAndLegacySchemasRejectsSymlinksAndHandlesReadOnlyDirectory() throws {
        let fixture = try M7Fixture()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldDate = now.addingTimeInterval(-45 * 86_400)
        let recentDate = now.addingTimeInterval(-3 * 86_400)

        let dormantApp = try fixture.app("Applications/Dormant.app", id: "com.vendor.dormant", name: "Dormant", lastUsedDate: oldDate)
        let activeApp = try fixture.app("Applications/Active.app", id: "com.vendor.active", name: "Active", lastUsedDate: recentDate)
        try fixture.bundle("Applications/Active.app/Contents/Library/LoginItems/Helper.app", id: "com.vendor.active.helper")
        let appleApp = try fixture.app("Applications/Notes.app", id: "com.apple.Notes", name: "Notes", isApple: true, lastUsedDate: oldDate)
        let liveBin = try fixture.file("Tools/live-cli")
        let missingBin = fixture.url("Tools/deleted-cli").path

        let userDB = try fixture.createSQLiteDB(
            "User/TCC.db",
            sql: """
            PRAGMA journal_mode=WAL;
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, last_modified INTEGER, indirect_object_identifier TEXT);
            INSERT INTO access VALUES ('kTCCServiceScreenCapture', 'com.vendor.dormant', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceCamera', 'com.vendor.active', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceMicrophone', 'com.vendor.active.helper', 0, 3, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceAppleEvents', 'com.vendor.active', 0, 2, 1750000000, 'com.apple.finder');
            INSERT INTO access VALUES ('kTCCServiceAccessibility', 'com.vendor.uninstalled', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyAllFiles', 'com.b1mango.tessera', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyAllFiles', 'com.apple.Notes', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceUnknownCustom', 'com.vendor.active', 0, 0, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyDesktopFolder', '\(liveBin.path)', 1, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyDocumentsFolder', '\(missingBin)', 1, 2, 1750000000, 'UNUSED');
            """
        )
        // Legacy schema using `allowed` column inside a read-only parent directory (tests immutable=1 fallback).
        let sysDB = try fixture.createSQLiteDB(
            "SystemRO/TCC.db",
            sql: """
            PRAGMA journal_mode=WAL;
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, allowed INTEGER);
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyAllFiles', 'com.vendor.dormant', 0, 1);
            INSERT INTO access VALUES ('kTCCServiceListenEvent', '/usr/libexec/sshd-keygen-wrapper', 1, 1);
            """
        )
        let roDir = sysDB.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: roDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }

        let service = TCCAuditService(
            userDatabasePath: userDB.path,
            systemDatabasePath: sysDB.path,
            hasFullDiskAccess: true,
            systemAppRoots: [],
            runningBundleIDsProvider: { [] },
            isBundleIDRegistered: { _ in false },
            now: { now }
        )
        let report = service.scan(installedApps: [dormantApp, activeApp, appleApp])
        #expect(!report.requiresFullDiskAccess)
        #expect(report.userDatabaseError == nil)
        #expect(report.systemDatabaseError == nil)
        #expect(report.entries.count == 12)

        // Dormant high-risk app must be flagged and resettable.
        let dormantScreen = try #require(report.entries.first { $0.client == "com.vendor.dormant" && $0.rawService == "kTCCServiceScreenCapture" })
        #expect(dormantScreen.isHighRiskDormant && !dormantScreen.isOrphan && dormantScreen.canResetClient)
        let dormantFDA = try #require(report.entries.first { $0.client == "com.vendor.dormant" && $0.scope == .system })
        #expect(dormantFDA.authState == .allowed && dormantFDA.isHighRiskDormant && dormantFDA.canResetClient)

        // Embedded LoginItem helper belongs to Active app -> NOT orphan.
        let helperEntry = try #require(report.entries.first { $0.client == "com.vendor.active.helper" })
        #expect(!helperEntry.isOrphan && helperEntry.authState == .limited && helperEntry.appName == "Active")

        // Automation indirect target preserved (`UNUSED` normalized to nil).
        let automation = try #require(report.entries.first { $0.rawService == "kTCCServiceAppleEvents" })
        #expect(automation.indirectObject == "com.apple.finder")
        #expect(dormantScreen.indirectObject == nil)

        // Orphan bundle ID -> isOrphan == true, canResetClient == false (avoids macOS -10814).
        let orphan = try #require(report.entries.first { $0.client == "com.vendor.uninstalled" })
        #expect(orphan.isOrphan && !orphan.canResetClient)

        // Apple & Tessera & unknown service & binary clients -> canResetClient == false.
        let tessera = try #require(report.entries.first { $0.client == "com.b1mango.tessera" })
        #expect(tessera.isTessera && !tessera.canResetClient && !tessera.isOrphan)
        let apple = try #require(report.entries.first { $0.client == "com.apple.Notes" })
        #expect(apple.isApple && !apple.canResetClient && !apple.isHighRiskDormant)
        let appleBin = try #require(report.entries.first { $0.client == "/usr/libexec/sshd-keygen-wrapper" })
        #expect(appleBin.isApple && !appleBin.canResetClient)
        let unknown = try #require(report.entries.first { $0.rawService == "kTCCServiceUnknownCustom" })
        #expect(unknown.descriptor.resetName == nil && !unknown.canResetClient)

        // client_type == 1 existing vs missing binary.
        let liveBinaryEntry = try #require(report.entries.first { $0.client == liveBin.path })
        let missingBinaryEntry = try #require(report.entries.first { $0.client == missingBin })
        #expect(!liveBinaryEntry.isOrphan && !liveBinaryEntry.canResetClient)
        #expect(missingBinaryEntry.isOrphan && !missingBinaryEntry.canResetClient)

        // Symlinked TCC.db must be rejected.
        let symLink = fixture.url("Sym/TCC.db")
        try FileManager.default.createDirectory(at: symLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symLink, withDestinationURL: userDB)
        var symService = service
        symService.userDatabasePath = symLink.path
        symService.systemDatabasePath = symLink.path
        let symReport = symService.scan(installedApps: [])
        #expect(symReport.entries.isEmpty)
        #expect(symReport.userDatabaseError != nil && symReport.systemDatabaseError != nil)
    }

    @MainActor
    @Test func resetServiceValidatesAllowlistProtectsAppleTesseraAndLogsWriteAhead() async throws {
        let fixture = try M7Fixture()
        let log = OperationLog(directory: fixture.url("Logs"))
        let recorded = LockedCommands()
        let resetService = TCCResetService(
            log: log,
            runner: { exec, args in
                recorded.record(exec, args)
                return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
            }
        )

        let okApp = await resetService.resetAppPermission(service: "Camera", bundleID: "com.vendor.cam")
        #expect(okApp.succeeded)
        let okWhole = await resetService.resetWholeService("ScreenCapture")
        #expect(okWhole.succeeded)
        let okUninstall = await resetService.resetAppBeforeUninstall(bundleID: "com.vendor.cam", services: ["All", "All"])
        #expect(okUninstall.count == 1 && okUninstall[0].succeeded)

        // Rejections: Apple, Tessera, invalid bundle ID, unknown service, whole-service "All".
        let badApple = await resetService.resetAppPermission(service: "Camera", bundleID: "com.apple.Safari")
        let badTessera = await resetService.resetAppPermission(service: "SystemPolicyAllFiles", bundleID: "com.b1mango.tessera")
        let badID = await resetService.resetAppPermission(service: "Camera", bundleID: "-evil..id")
        let badDot = await resetService.resetAppPermission(service: "Camera", bundleID: ".")
        let badLeadingDot = await resetService.resetAppPermission(service: "Camera", bundleID: ".vendor")
        let badTrailingDot = await resetService.resetAppPermission(service: "Camera", bundleID: "vendor.")
        let badSvc = await resetService.resetAppPermission(service: "NotAService", bundleID: "com.vendor.cam")
        let badWholeAll = await resetService.resetWholeService("All")
        #expect(!badApple.succeeded && !badTessera.succeeded && !badID.succeeded && !badSvc.succeeded && !badWholeAll.succeeded)
        #expect(!badDot.succeeded && !badLeadingDot.succeeded && !badTrailingDot.succeeded)

        #expect(recorded.all.count == 3)
        #expect(recorded.all[0].1 == ["reset", "Camera", "com.vendor.cam"])
        #expect(recorded.all[1].1 == ["reset", "ScreenCapture"])
        #expect(recorded.all[2].1 == ["reset", "All", "com.vendor.cam"])

        let entries = try log.entries()
        #expect(entries.contains { $0.action == "tcc_reset_app" && $0.phase == "intent" })
        #expect(entries.contains { $0.action == "tcc_reset_app" && $0.phase == "result" && $0.result == "success" })
        #expect(entries.contains { $0.action == "tcc_reset_service" && $0.result == "rejected" })

        // Fail-closed when audit log cannot be written.
        let blockingFile = try fixture.file("UnwritableDir")
        let badLogReset = TCCResetService(
            log: OperationLog(directory: blockingFile),
            runner: { exec, args in
                recorded.record(exec, args)
                return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
            }
        )
        let blocked = await badLogReset.resetAppPermission(service: "Camera", bundleID: "com.vendor.cam")
        #expect(!blocked.succeeded && blocked.auditLogError != nil)
        #expect(recorded.all.count == 3)
    }

    @MainActor
    @Test func permissionsModelHandlesFDARevocationAndResetFlow() async throws {
        let fixture = try M7Fixture()
        let app = try fixture.app("Applications/Cam.app", id: "com.vendor.cam", name: "Cam")
        let userDB = try fixture.createSQLiteDB(
            "User/TCC.db",
            sql: """
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, last_modified INTEGER, indirect_object_identifier TEXT);
            INSERT INTO access VALUES ('kTCCServiceCamera', 'com.vendor.cam', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceAccessibility', 'com.vendor.gone', 0, 2, 1750000000, 'UNUSED');
            """
        )
        let audit = TCCAuditService(
            userDatabasePath: userDB.path,
            systemDatabasePath: fixture.url("System/None.db").path,
            hasFullDiskAccess: true,
            systemAppRoots: [],
            runningBundleIDsProvider: { [] },
            isBundleIDRegistered: { _ in false }
        )
        let recorded = LockedCommands()
        let reset = TCCResetService(
            log: OperationLog(directory: fixture.url("Logs")),
            runner: { exec, args in
                recorded.record(exec, args)
                return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
            }
        )
        @MainActor final class InvBox {
            var ready = false
            var records: [AppRecord] = []
        }
        let inv = InvBox()
        let model = PermissionsModel(auditService: audit, resetService: reset, fullDiskAccess: true)
        model.installedAppsProvider = { (inv.records, inv.ready, 1) }

        // Must wait until installed apps are ready before scanning.
        model.activate()
        #expect(model.isScanning && !model.hasScanned)
        inv.records = [app]
        inv.ready = true
        model.onInstalledAppsUpdated(ready: true)
        for _ in 0..<200 where model.isScanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.hasScanned && model.totalCount == 2 && model.orphanCount == 1)
        #expect(model.serviceGroups.count == 2 && model.appGroups.count == 2)

        // Reset app permission through confirmation sheet.
        let camEntry = try #require(model.report.entries.first { $0.client == "com.vendor.cam" })
        model.requestResetApp(camEntry)
        #expect(model.activeSheet == PermissionsActionSheet.confirmResetApp(camEntry))
        await model.performActiveReset()
        #expect(recorded.all.count == 1)
        if case .result(let res) = model.activeSheet {
            #expect(res.succeeded)
        } else {
            Issue.record("Expected .result sheet")
        }

        // Revoking FDA immediately clears protected TCC entries and open sheet.
        model.updateFullDiskAccess(false)
        #expect(model.report.requiresFullDiskAccess)
        #expect(model.report.entries.isEmpty)
        #expect(model.activeSheet == nil)
    }

    @MainActor
    @Test func uninstallResetsTCCBeforeTrashingAndSkipsDuplicatesAndSymlinks() async throws {
        let fixture = try M7Fixture()
        let uniqueApp = try fixture.app("Applications/Unique.app", id: "com.vendor.unique", name: "Unique")
        let dupA = try fixture.app("Applications/DupA.app", id: "com.vendor.dup", name: "Dup")
        let dupB = try fixture.app("Applications/DupB.app", id: "com.vendor.dup", name: "Dup")
        let realTarget = try fixture.app("Elsewhere/Real.app", id: "com.vendor.linked", name: "Linked")
        let symURL = fixture.url("Applications/Linked.app")
        try FileManager.default.createSymbolicLink(at: symURL, withDestinationURL: realTarget.url)
        var symRecord = realTarget
        symRecord.path = symURL.path

        let events = LockedCommands()
        let log = OperationLog(directory: fixture.url("Logs"))
        let trashService = TrashService(
            log: log,
            home: fixture.url("Home").path,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { url in
                events.record("trash", [url.path])
                try FileManager.default.removeItem(at: url)
            }
        )
        let tccReset = TCCResetService(
            log: log,
            runner: { exec, args in
                events.record("tccutil", args)
                return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
            }
        )
        let leftover = AppLeftoverService(
            home: fixture.url("Home").path,
            systemLibraryRoot: fixture.url("System/Library").path,
            zapCatalog: .init(rules: []),
            hasFullDiskAccess: true
        )
        let defaults = UserDefaults(suiteName: "tessera.m7.\(UUID().uuidString)")!
        let apps = AppsModel(
            defaults: defaults,
            trashService: trashService,
            leftoverService: leftover,
            tccResetService: tccReset,
            fullDiskAccess: true
        )
        apps.install([uniqueApp, dupA, dupB, symRecord])
        apps.setChecked(uniqueApp, true)
        apps.setChecked(dupA, true)
        apps.setChecked(symRecord, true)
        apps.beginTrashReview()
        for _ in 0..<200 where apps.isScanningPlans {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Only `uniqueApp` is eligible for pre-trash TCC reset (`dupA` has `dupB` remaining; `symRecord` is a symlink).
        // Default is enabled so uninstalled apps don't leave unremovable orphan TCC rows behind.
        #expect(apps.resetTCCBeforeUninstall)
        #expect(apps.resettableTCCAppCandidates.map { $0.bundleID } == ["com.vendor.unique"])
        await apps.performTrash()

        let sequence = events.all
        let tccIndex = try #require(sequence.firstIndex { $0.0 == "tccutil" })
        let firstTrashIndex = try #require(sequence.firstIndex { $0.0 == "trash" })
        #expect(tccIndex < firstTrashIndex)
        #expect(sequence[tccIndex].1 == ["reset", "All", "com.vendor.unique"])
        #expect(apps.lastTCCResetResults.count == 1 && apps.lastTCCResetResults[0].succeeded)
    }

    @MainActor
    @Test func hardeningZeroSidecarsUnverifiedDormantExternalCopyFDASelfResetAndMidRunRevoke() async throws {
        let fixture = try M7Fixture()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let oldDate = now.addingTimeInterval(-45 * 86_400)

        // P1 #4: Registration probes never touch TCC.db.
        #expect(SystemStatusService.fullDiskAccessRegistrationProbes.allSatisfy { !$0.contains("TCC.db") })

        // P1 #1: Scanning a WAL-mode DB in a writable directory creates ZERO sidecar files in source dir.
        let srcDir = fixture.url("CleanSourceDir")
        let dbURL = try fixture.createSQLiteDB(
            "CleanSourceDir/TCC.db",
            sql: """
            PRAGMA journal_mode=WAL;
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, last_modified INTEGER, indirect_object_identifier TEXT);
            INSERT INTO access VALUES ('kTCCServiceScreenCapture', 'com.vendor.nilused', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceScreenCapture', 'com.vendor.runningold', 0, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyDesktopFolder', '/Volumes/TesseraOfflineVol999/tool', 1, 2, 1750000000, 'UNUSED');
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyDesktopFolder', '/usr/libexec/missing-apple-tool', 1, 2, 1750000000, 'UNUSED');
            """
        )
        // Remove any sidecars created by fixture creation before scanning, then assert scan leaves ZERO sidecars!
        try? FileManager.default.removeItem(atPath: dbURL.path + "-shm")
        try? FileManager.default.removeItem(atPath: dbURL.path + "-wal")
        let nilUsedApp = try fixture.app("Applications/NilUsed.app", id: "com.vendor.nilused", name: "NilUsed", lastUsedDate: nil)
        let runningOldApp = try fixture.app("Applications/RunningOld.app", id: "com.vendor.runningold", name: "RunningOld", lastUsedDate: oldDate)

        let audit = TCCAuditService(
            userDatabasePath: dbURL.path,
            systemDatabasePath: fixture.url("NoSys/TCC.db").path,
            hasFullDiskAccess: true,
            systemAppRoots: [],
            runningBundleIDsProvider: { ["com.vendor.runningold"] },
            isBundleIDRegistered: { _ in false },
            now: { now }
        )
        let report = audit.scan(installedApps: [nilUsedApp, runningOldApp])
        #expect(!FileManager.default.fileExists(atPath: dbURL.path + "-shm"))
        #expect(!FileManager.default.fileExists(atPath: dbURL.path + "-wal"))
        #expect(report.entries.count == 4)

        // P1 #1b: Active uncheckpointed WAL database in a clean writable dir recovers committed
        // WAL rows strictly in memory (zero temp files, zero `-shm`, source DB/WAL byte-for-byte
        // and directory entries unchanged), while discarding uncommitted trailing WAL frames.
        let liveWALDir = fixture.url("LiveWALSource")
        try FileManager.default.createDirectory(at: liveWALDir, withIntermediateDirectories: true)
        let liveSrcDB = liveWALDir.appendingPathComponent("TCC.db")
        var liveWriter: OpaquePointer?
        #expect(sqlite3_open(liveSrcDB.path, &liveWriter) == SQLITE_OK)
        #expect(sqlite3_exec(liveWriter, """
            PRAGMA page_size=512;
            PRAGMA journal_mode=WAL;
            PRAGMA wal_autocheckpoint=0;
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, last_modified INTEGER, indirect_object_identifier TEXT);
            INSERT INTO access VALUES ('kTCCServiceCamera', 'com.vendor.walonly', 0, 2, 1750000000, 'UNUSED');
            """, nil, nil, nil) == SQLITE_OK)
        // Execute a second multi-page transaction so SQLite emits multiple genuine salt/checksum-valid
        // WAL frames (`dbSizeInPages == 0`) followed by a final commit frame (`dbSizeInPages > 0`).
        // Dropping ONLY that final commit frame yields an authentic uncommitted trailing WAL!
        var secondTxnSQL = "BEGIN IMMEDIATE;\n"
        for i in 0..<12 {
            secondTxnSQL += "INSERT INTO access VALUES ('kTCCServiceCamera', 'com.vendor.uncommitted.\(i).\(String(repeating: "u", count: 350))', 0, 2, 1750000000, 'UNUSED');\n"
        }
        secondTxnSQL += "COMMIT;"
        #expect(sqlite3_exec(liveWriter, secondTxnSQL, nil, nil, nil) == SQLITE_OK)
        // Copy TCC.db and the WAL truncated right before the second transaction's commit frame
        // into a clean writable directory (no -shm) to prove our scan never mutates source.
        let cleanWALDir = fixture.url("CleanWALOnly")
        try FileManager.default.createDirectory(at: cleanWALDir, withIntermediateDirectories: true)
        let cleanWALDB = cleanWALDir.appendingPathComponent("TCC.db")
        let cleanWALFile = URL(fileURLWithPath: cleanWALDB.path + "-wal")
        try FileManager.default.copyItem(at: liveSrcDB, to: cleanWALDB)
        let fullWALBytes = try Data(contentsOf: URL(fileURLWithPath: liveSrcDB.path + "-wal"))
        sqlite3_close(liveWriter)

        let fullWAL = [UInt8](fullWALBytes)
        #expect(fullWAL.count >= 32)
        let fullBE32: (Int) -> UInt32 = { off in
            (UInt32(fullWAL[off]) << 24) | (UInt32(fullWAL[off + 1]) << 16)
                | (UInt32(fullWAL[off + 2]) << 8) | UInt32(fullWAL[off + 3])
        }
        let walPageSize = Int(fullBE32(8))
        let walFrameStride = 24 + walPageSize
        #expect(fullWAL.count > 32 + walFrameStride * 2)
        let truncatedUncommittedWAL = Data(fullWAL.dropLast(walFrameStride))
        try truncatedUncommittedWAL.write(to: cleanWALFile)

        let dirBefore = try FileManager.default.contentsOfDirectory(atPath: cleanWALDir.path).sorted()
        let dbBytesBefore = try Data(contentsOf: cleanWALDB)
        let walBytesBefore = try Data(contentsOf: cleanWALFile)

        // Prove the WAL fixture ACTUALLY contains at least one complete uncommitted trailing
        // frame (`dbSizeInPages == 0`) AFTER the last commit frame carrying `com.vendor.uncommitted`.
        do {
            let w = [UInt8](walBytesBefore)
            #expect(w.count >= 32)
            let be32: (Int) -> UInt32 = { off in
                (UInt32(w[off]) << 24) | (UInt32(w[off + 1]) << 16) | (UInt32(w[off + 2]) << 8) | UInt32(w[off + 3])
            }
            let walPS = Int(be32(8))
            let walSalt1 = be32(16)
            let walSalt2 = be32(20)
            let stride = 24 + walPS
            var off = 32
            var lastCommitIndex = -1
            var trailingUncommittedFrameHasMarker = false
            var frameIdx = 0
            let marker = Data("com.vendor.uncommitted".utf8)
            while off + stride <= w.count {
                let dbSize = be32(off + 4)
                let s1 = be32(off + 8)
                let s2 = be32(off + 12)
                if s1 != walSalt1 || s2 != walSalt2 { break }
                if dbSize > 0 {
                    lastCommitIndex = frameIdx
                    trailingUncommittedFrameHasMarker = false
                } else if lastCommitIndex >= 0 {
                    let pageData = Data(w[(off + 24)..<(off + stride)])
                    if pageData.range(of: marker) != nil {
                        trailingUncommittedFrameHasMarker = true
                    }
                }
                frameIdx += 1
                off += stride
            }
            #expect(lastCommitIndex >= 0)
            #expect(trailingUncommittedFrameHasMarker)
        }

        let walAudit = TCCAuditService(
            userDatabasePath: cleanWALDB.path,
            systemDatabasePath: fixture.url("NoSys/TCC.db").path,
            hasFullDiskAccess: true,
            systemAppRoots: [],
            runningBundleIDsProvider: { [] },
            isBundleIDRegistered: { _ in false },
            now: { now }
        )
        let walReport = walAudit.scan(installedApps: [])
        let dirAfter = try FileManager.default.contentsOfDirectory(atPath: cleanWALDir.path).sorted()
        let dbBytesAfter = try Data(contentsOf: cleanWALDB)
        let walBytesAfter = try Data(contentsOf: cleanWALFile)
        #expect(dirBefore == dirAfter)
        #expect(dbBytesBefore == dbBytesAfter)
        #expect(walBytesBefore == walBytesAfter)
        #expect(!FileManager.default.fileExists(atPath: cleanWALDB.path + "-shm"))
        #expect(walReport.entries.contains { $0.client == "com.vendor.walonly" && $0.authState == .allowed })
        #expect(!walReport.entries.contains { $0.client.hasPrefix("com.vendor.uncommitted") })

        // P1 #1c: Symlinked parent directory AND non-regular FIFO must be rejected immediately without blocking.
        let symParent = fixture.url("SymParent")
        try FileManager.default.createSymbolicLink(at: symParent, withDestinationURL: cleanWALDir)
        let symParentAudit = TCCAuditService(
            userDatabasePath: symParent.appendingPathComponent("TCC.db").path,
            systemDatabasePath: fixture.url("NoSys/TCC.db").path,
            hasFullDiskAccess: true,
            systemAppRoots: [],
            runningBundleIDsProvider: { [] },
            isBundleIDRegistered: { _ in false },
            now: { now }
        )
        let symParentReport = symParentAudit.scan(installedApps: [])
        #expect(symParentReport.entries.isEmpty && symParentReport.userDatabaseError != nil)

        let fifoDir = fixture.url("FIFODir")
        try FileManager.default.createDirectory(at: fifoDir, withIntermediateDirectories: true)
        let fifoPath = fifoDir.appendingPathComponent("TCC.db").path
        #expect(mkfifo(fifoPath, 0o600) == 0)
        let fifoAudit = TCCAuditService(
            userDatabasePath: fifoPath,
            systemDatabasePath: fixture.url("NoSys/TCC.db").path,
            hasFullDiskAccess: true,
            systemAppRoots: [],
            runningBundleIDsProvider: { [] },
            isBundleIDRegistered: { _ in false },
            now: { now }
        )
        let fifoReport = fifoAudit.scan(installedApps: [])
        #expect(fifoReport.entries.isEmpty && fifoReport.userDatabaseError != nil)

        // P1 #4 & #7: `openNoFollow` rejects leaf and parent symlinks so FDA probes cannot be redirected.
        let realProbeDir = fixture.url("RealProbeDir")
        try FileManager.default.createDirectory(at: realProbeDir, withIntermediateDirectories: true)
        let realProbeFile = try fixture.file("RealProbeDir/Bookmarks.plist")
        let leafSymlink = fixture.url("RedirectedSafari")
        try FileManager.default.createSymbolicLink(at: leafSymlink, withDestinationURL: realProbeDir)
        let parentSymlinkFile = leafSymlink.appendingPathComponent("Bookmarks.plist")
        let okRealDirFD = SystemStatusService.openNoFollow(path: realProbeDir.path, expectDirectory: true)
        #expect(okRealDirFD >= 0)
        if okRealDirFD >= 0 { close(okRealDirFD) }
        let okRealFileFD = SystemStatusService.openNoFollow(path: realProbeFile.path, expectDirectory: false)
        #expect(okRealFileFD >= 0)
        if okRealFileFD >= 0 { close(okRealFileFD) }
        #expect(SystemStatusService.openNoFollow(path: leafSymlink.path, expectDirectory: true) == -1)
        #expect(SystemStatusService.openNoFollow(path: parentSymlinkFile.path, expectDirectory: false) == -1)
        #expect(SystemStatusService.touchFullDiskAccessProbes([leafSymlink.path, parentSymlinkFile.path]) == 0)

        // P1 #5 & #4: Mount-table verification preserves case and verifies real Trash directories.
        #expect(TCCAuditService.isOnUnmountedVolume("/Volumes/LeftoverMount/App.app", mountedRoots: ["/"]))
        #expect(!TCCAuditService.isOnUnmountedVolume("/Volumes/MountedDisk/App.app", mountedRoots: ["/", "/Volumes/MountedDisk"]))
        // Different case without matching physical `(dev, ino)` is treated as unmounted (case-sensitive safe).
        #expect(TCCAuditService.isOnUnmountedVolume("/Volumes/mounteddisk/App.app", mountedRoots: ["/", "/Volumes/MountedDisk"]))
        #expect(TCCAuditService.isOnUnmountedVolume("/Volumes/MountedDisk/App.app", mountedRoots: nil))

        // Arbitrary `.Trash` directories, symlinked Trash, and symlinks escaping Trash are NEVER exempted.
        let realHomeTrash = fixture.url("Home/.Trash")
        try FileManager.default.createDirectory(at: realHomeTrash, withIntermediateDirectories: true)
        let fakeTrashTarget = fixture.url("Home/ApplicationsKeep")
        try FileManager.default.createDirectory(at: fakeTrashTarget, withIntermediateDirectories: true)
        let escapingLinkInTrash = realHomeTrash.appendingPathComponent("Escape")
        try FileManager.default.createSymbolicLink(at: escapingLinkInTrash, withDestinationURL: fakeTrashTarget)
        #expect(!TCCAuditService.isConfirmedSystemTrash("/Applications/.Trash/Keep.app", home: fixture.url("Home").path, mountedRoots: ["/"]))
        #expect(TCCAuditService.isConfirmedSystemTrash(realHomeTrash.appendingPathComponent("Old.app").path, home: fixture.url("Home").path, mountedRoots: ["/"]))
        #expect(!TCCAuditService.isConfirmedSystemTrash(escapingLinkInTrash.appendingPathComponent("Live.app").path, home: fixture.url("Home").path, mountedRoots: ["/"]))
        // Symlinked `~/.Trash` itself must never exempt its target directory.
        let symHome = fixture.url("SymTrashHome")
        try FileManager.default.createDirectory(at: symHome, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symHome.appendingPathComponent(".Trash"), withDestinationURL: fakeTrashTarget)
        #expect(!TCCAuditService.isConfirmedSystemTrash(fakeTrashTarget.appendingPathComponent("Live.app").path, home: symHome.path, mountedRoots: ["/"]))

        // P1 #5: nil lastUsedDate and running apps are NOT flagged dormant;
        // offline external volume & missing Apple binary are `.unverified`, NOT `.orphan`.
        let nilUsedEntry = try #require(report.entries.first { $0.client == "com.vendor.nilused" })
        let runningEntry = try #require(report.entries.first { $0.client == "com.vendor.runningold" })
        let offlineEntry = try #require(report.entries.first { $0.client == "/Volumes/TesseraOfflineVol999/tool" })
        let appleMissing = try #require(report.entries.first { $0.client == "/usr/libexec/missing-apple-tool" })
        #expect(!nilUsedEntry.isHighRiskDormant)
        #expect(!runningEntry.isHighRiskDormant)
        #expect(offlineEntry.clientStatus == .unverified && !offlineEntry.isOrphan)
        #expect(appleMissing.clientStatus == .unverified && !appleMissing.isOrphan && appleMissing.isApple)

        // P1 #2: External LaunchServices copy outside `AppsModel.records` skips Phase 0 TCC reset.
        let inApps = try fixture.app("Applications/ExtApp.app", id: "com.vendor.ext", name: "ExtApp")
        let externalCopy = try fixture.app("OutsideRoot/ExtApp.app", id: "com.vendor.ext", name: "ExtApp")
        let extEvents = LockedCommands()
        let extLog = OperationLog(directory: fixture.url("LogsExt"))
        let extTrash = TrashService(
            log: extLog,
            home: fixture.url("Home").path,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { try FileManager.default.removeItem(at: $0) }
        )
        let extTCC = TCCResetService(
            log: extLog,
            runner: { _, args in
                extEvents.record("tccutil", args)
                return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
            }
        )
        let extApps = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.m7.ext.\(UUID().uuidString)")!,
            trashService: extTrash,
            leftoverService: AppLeftoverService(
                home: fixture.url("Home").path,
                systemLibraryRoot: fixture.url("SysLib").path,
                zapCatalog: .init(rules: []),
                hasFullDiskAccess: true
            ),
            tccResetService: extTCC,
            registeredApplicationURLsProvider: { id in
                id == "com.vendor.ext" ? [inApps.url, externalCopy.url] : []
            },
            fullDiskAccess: true
        )
        extApps.install([inApps])
        extApps.setChecked(inApps, true)
        extApps.beginTrashReview()
        for _ in 0..<200 where extApps.isScanningPlans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(extApps.resettableTCCAppCandidates.isEmpty)
        extApps.resetTCCBeforeUninstall = true
        await extApps.performTrash()
        #expect(extEvents.all.isEmpty)

        // P1 #3: Whole-service SystemPolicyAllFiles reset immediately invalidates FDA & clears data.
        var invalidatedCalled = false
        let fdaModel = PermissionsModel(
            auditService: audit,
            resetService: TCCResetService(
                log: OperationLog(directory: fixture.url("LogsFDA")),
                runner: { _, _ in AppReceiptService.CommandOutput(status: 0, output: Data(), error: "") }
            ),
            fullDiskAccess: true
        )
        fdaModel.installedAppsProvider = { ([nilUsedApp, runningOldApp], true, 1) }
        fdaModel.onFullDiskAccessInvalidated = { invalidatedCalled = true }
        fdaModel.scan()
        for _ in 0..<200 where fdaModel.isScanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(fdaModel.totalCount == 4)
        fdaModel.selectedEntryID = fdaModel.report.entries.first?.id
        fdaModel.requestResetWholeService(TCCServiceDescriptor.forService("kTCCServiceSystemPolicyAllFiles"))
        await fdaModel.performActiveReset()
        #expect(invalidatedCalled)
        #expect(fdaModel.fullDiskAccess == false)
        #expect(fdaModel.report.requiresFullDiskAccess && fdaModel.report.entries.isEmpty)
        #expect(fdaModel.selectedEntryID == nil)

        // P2 #2: Real mid-execution FDA revocation while tccutil runner is suspended.
        final class RunnerGate: @unchecked Sendable {
            private let lock = NSLock()
            private var didEnter = false
            private let releaseSem = DispatchSemaphore(value: 0)
            var entered: Bool { lock.withLock { didEnter } }
            func enterAndWait() {
                lock.withLock { didEnter = true }
                _ = releaseSem.wait(timeout: .now() + 5)
            }
            func release() { releaseSem.signal() }
        }
        let gate = RunnerGate()
        let pauseModel = PermissionsModel(
            auditService: audit,
            resetService: TCCResetService(
                log: OperationLog(directory: fixture.url("LogsPause")),
                runner: { _, _ in
                    gate.enterAndWait()
                    return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
                }
            ),
            fullDiskAccess: true
        )
        pauseModel.installedAppsProvider = { ([nilUsedApp, runningOldApp], true, 1) }
        pauseModel.scan()
        for _ in 0..<200 where pauseModel.isScanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        let targetEntry = try #require(pauseModel.report.entries.first { $0.canResetClient })
        pauseModel.selectedEntryID = targetEntry.id
        pauseModel.requestResetApp(targetEntry)
        let resetTask = Task { await pauseModel.performActiveReset() }
        for _ in 0..<200 where !gate.entered {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(gate.entered)
        #expect(pauseModel.isExecutingReset)
        // Revoke FDA mid-execution before runner finishes.
        pauseModel.updateFullDiskAccess(false)
        gate.release()
        await resetTask.value
        #expect(pauseModel.report.requiresFullDiskAccess && pauseModel.report.entries.isEmpty)
        #expect(pauseModel.selectedEntryID == nil)
        #expect(pauseModel.activeSheet == nil)
        #expect(!pauseModel.isExecutingReset)
        _ = srcDir
    }

    @MainActor
    @Test func movedDuplicateCopyBlocksPhase0ResetAndMidRunFDARevokeBlocksProtectedLeftovers() async throws {
        let fixture = try M7Fixture()

        // Case A: Both copies of `com.vendor.moved` are checked and frozen in the batch,
        // then one copy is moved to another path (keeping its original dev/ino) before execution.
        // Phase 0 MUST detect the path/identity mismatch and invoke `tccutil` ZERO times.
        let dup1 = try fixture.app("Applications/Moved1.app", id: "com.vendor.moved", name: "Moved1")
        let dup2 = try fixture.app("Applications/Moved2.app", id: "com.vendor.moved", name: "Moved2")
        let relocatedURL = fixture.url("Relocated/Moved2.app")
        try FileManager.default.createDirectory(at: relocatedURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        final class RegisteredBox: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [URL]
            init(_ urls: [URL]) { self.urls = urls }
            func set(_ urls: [URL]) { lock.withLock { self.urls = urls } }
            func get() -> [URL] { lock.withLock { urls } }
        }
        let regBox = RegisteredBox([dup1.url, dup2.url])
        let movedCommands = LockedCommands()
        let logA = OperationLog(directory: fixture.url("LogsMoved"))
        let trashA = TrashService(
            log: logA,
            home: fixture.url("Home").path,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { url in
                movedCommands.record("trash", [url.path])
                try FileManager.default.removeItem(at: url)
            }
        )
        let tccA = TCCResetService(
            log: logA,
            runner: { _, args in
                movedCommands.record("tccutil", args)
                return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
            }
        )
        let appsA = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.m7.moved.\(UUID().uuidString)")!,
            trashService: trashA,
            leftoverService: AppLeftoverService(
                home: fixture.url("Home").path,
                systemLibraryRoot: fixture.url("SysLib").path,
                zapCatalog: .init(rules: []),
                hasFullDiskAccess: true
            ),
            tccResetService: tccA,
            registeredApplicationURLsProvider: { id in id == "com.vendor.moved" ? regBox.get() : [] },
            mountedVolumeRootsProvider: { ["/"] },
            fullDiskAccess: true
        )
        appsA.install([dup1, dup2])
        appsA.setChecked(dup1, true)
        appsA.setChecked(dup2, true)
        appsA.beginTrashReview()
        for _ in 0..<200 where appsA.isScanningPlans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appsA.resettableTCCAppCandidates.map(\.bundleID) == ["com.vendor.moved"])
        appsA.resetTCCBeforeUninstall = true

        // Move `dup2` out of the reviewed path (preserving its `(dev, ino)`) before Phase 0 executes.
        try FileManager.default.moveItem(at: dup2.url, to: relocatedURL)
        regBox.set([dup1.url, relocatedURL])
        await appsA.performTrash()
        #expect(movedCommands.all.filter { $0.0 == "tccutil" }.isEmpty)
        #expect(FileManager.default.fileExists(atPath: relocatedURL.path))

        // Case A2: Even if LaunchServices has NOT refreshed yet (still listing the original two paths),
        // Phase 0 re-verifies EVERY frozen batch copy's path & identity and blocks `tccutil reset All`.
        let stale1 = try fixture.app("Applications/Stale1.app", id: "com.vendor.stalels", name: "Stale1")
        let stale2 = try fixture.app("Applications/Stale2.app", id: "com.vendor.stalels", name: "Stale2")
        let staleRelocated = fixture.url("Relocated/Stale2.app")
        let staleCommands = LockedCommands()
        let logA2 = OperationLog(directory: fixture.url("LogsStaleLS"))
        let appsA2 = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.m7.stalels.\(UUID().uuidString)")!,
            trashService: TrashService(
                log: logA2,
                home: fixture.url("Home").path,
                selfBundle: fixture.url("Self/Tessera.app"),
                recycle: { url in
                    staleCommands.record("trash", [url.path])
                    try FileManager.default.removeItem(at: url)
                }
            ),
            leftoverService: AppLeftoverService(
                home: fixture.url("Home").path,
                systemLibraryRoot: fixture.url("SysLib").path,
                zapCatalog: .init(rules: []),
                hasFullDiskAccess: true
            ),
            tccResetService: TCCResetService(
                log: logA2,
                runner: { _, args in
                    staleCommands.record("tccutil", args)
                    return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
                }
            ),
            registeredApplicationURLsProvider: { id in id == "com.vendor.stalels" ? [stale1.url, stale2.url] : [] },
            mountedVolumeRootsProvider: { ["/"] },
            fullDiskAccess: true
        )
        appsA2.install([stale1, stale2])
        appsA2.setChecked(stale1, true)
        appsA2.setChecked(stale2, true)
        appsA2.beginTrashReview()
        for _ in 0..<200 where appsA2.isScanningPlans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appsA2.resettableTCCAppCandidates.map(\.bundleID) == ["com.vendor.stalels"])
        appsA2.resetTCCBeforeUninstall = true
        try FileManager.default.moveItem(at: stale2.url, to: staleRelocated)
        await appsA2.performTrash()
        #expect(staleCommands.all.filter { $0.0 == "tccutil" }.isEmpty)
        #expect(appsA2.lastTCCResetResults.allSatisfy { !$0.succeeded })

        // Case A3: Missing identity on ANY same-ID candidate disables reset for the entire bundle ID,
        // AND relocating a parent directory while replacing it with a symlink (keeping item+parent inode)
        // is caught by the frozen review-time canonical path check.
        let goodCopy = try fixture.app("Applications/GoodPair.app", id: "com.vendor.missingid", name: "GoodPair")
        let phantomCopy = AppRecord(
            path: fixture.url("Applications/MissingPair.app").path,
            name: "MissingPair", sizeBytes: 1024, version: "1.0", bundleID: "com.vendor.missingid",
            minOS: "14.0", publisher: "Vendor", certificate: "", signingKind: .developerID,
            teamID: "", installDate: nil, modifiedDate: nil, lastUsedDate: nil,
            installSource: .manual, architecture: .appleSilicon, isSystemLocation: false
        )
        let missingCommands = LockedCommands()
        let logA3 = OperationLog(directory: fixture.url("LogsMissingID"))
        let appsA3 = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.m7.missingid.\(UUID().uuidString)")!,
            trashService: TrashService(
                log: logA3,
                home: fixture.url("Home").path,
                selfBundle: fixture.url("Self/Tessera.app"),
                recycle: { try FileManager.default.removeItem(at: $0) }
            ),
            leftoverService: AppLeftoverService(
                home: fixture.url("Home").path,
                systemLibraryRoot: fixture.url("SysLib").path,
                zapCatalog: .init(rules: []),
                hasFullDiskAccess: true
            ),
            tccResetService: TCCResetService(
                log: logA3,
                runner: { _, args in
                    missingCommands.record("tccutil", args)
                    return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
                }
            ),
            registeredApplicationURLsProvider: { _ in [] },
            mountedVolumeRootsProvider: { ["/"] },
            fullDiskAccess: true
        )
        appsA3.install([goodCopy, phantomCopy])
        appsA3.setChecked(goodCopy, true)
        appsA3.setChecked(phantomCopy, true)
        appsA3.beginTrashReview()
        for _ in 0..<200 where appsA3.isScanningPlans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appsA3.resettableTCCAppCandidates.isEmpty)
        appsA3.resetTCCBeforeUninstall = true
        await appsA3.performTrash()
        #expect(missingCommands.all.isEmpty)

        // Parent directory relocated + symlinked back (same item & immediate parent inode, different canonical path).
        let nestedApp = try fixture.app("ParentDir/Nested.app", id: "com.vendor.parentmove", name: "Nested")
        let parentDir = fixture.url("ParentDir")
        let movedParentDir = fixture.url("MovedParentDir")
        let parentCommands = LockedCommands()
        let logA4 = OperationLog(directory: fixture.url("LogsParentMove"))
        let appsA4 = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.m7.parentmove.\(UUID().uuidString)")!,
            trashService: TrashService(
                log: logA4,
                home: fixture.url("Home").path,
                selfBundle: fixture.url("Self/Tessera.app"),
                recycle: { try FileManager.default.removeItem(at: $0) }
            ),
            leftoverService: AppLeftoverService(
                home: fixture.url("Home").path,
                systemLibraryRoot: fixture.url("SysLib").path,
                zapCatalog: .init(rules: []),
                hasFullDiskAccess: true
            ),
            tccResetService: TCCResetService(
                log: logA4,
                runner: { _, args in
                    parentCommands.record("tccutil", args)
                    return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
                }
            ),
            registeredApplicationURLsProvider: { id in id == "com.vendor.parentmove" ? [nestedApp.url] : [] },
            mountedVolumeRootsProvider: { ["/"] },
            fullDiskAccess: true
        )
        appsA4.install([nestedApp])
        appsA4.setChecked(nestedApp, true)
        appsA4.beginTrashReview()
        for _ in 0..<200 where appsA4.isScanningPlans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appsA4.resettableTCCAppCandidates.map(\.bundleID) == ["com.vendor.parentmove"])
        appsA4.resetTCCBeforeUninstall = true
        try FileManager.default.moveItem(at: parentDir, to: movedParentDir)
        try FileManager.default.createSymbolicLink(at: parentDir, withDestinationURL: movedParentDir)
        await appsA4.performTrash()
        #expect(parentCommands.all.isEmpty)

        // Case B: Mid-uninstall FDA revocation during Phase 1 prevents Phase 2 from dispatching
        // protected leftovers (e.g. `~/Library/Containers/<bundleID>`).
        let midApp = try fixture.app("Applications/MidRevoke.app", id: "com.vendor.midrevoke", name: "MidRevoke")
        let protectedContainer = fixture.url("Home/Library/Containers/com.vendor.midrevoke")
        try FileManager.default.createDirectory(at: protectedContainer, withIntermediateDirectories: true)
        _ = try fixture.file("Home/Library/Containers/com.vendor.midrevoke/data.bin")

        let midTrashed = LockedCommands()
        let logB = OperationLog(directory: fixture.url("LogsMid"))
        @MainActor final class ModelRef { var model: AppsModel? }
        let ref = ModelRef()
        let trashB = TrashService(
            log: logB,
            home: fixture.url("Home").path,
            selfBundle: fixture.url("Self/Tessera.app"),
            recycle: { url in
                midTrashed.record("trash", [url.path])
                try FileManager.default.removeItem(at: url)
                if url.path == midApp.path {
                    await MainActor.run {
                        ref.model?.updateFullDiskAccess(false)
                    }
                }
            }
        )
        let appsB = AppsModel(
            defaults: UserDefaults(suiteName: "tessera.m7.mid.\(UUID().uuidString)")!,
            trashService: trashB,
            leftoverService: AppLeftoverService(
                home: fixture.url("Home").path,
                systemLibraryRoot: fixture.url("SysLib").path,
                zapCatalog: .init(rules: []),
                hasFullDiskAccess: true
            ),
            registeredApplicationURLsProvider: { _ in [] },
            mountedVolumeRootsProvider: { ["/"] },
            fullDiskAccess: true
        )
        ref.model = appsB
        appsB.install([midApp])
        appsB.setChecked(midApp, true)
        appsB.beginTrashReview()
        for _ in 0..<200 where appsB.isScanningPlans {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(appsB.selectedLeftoverPaths.contains { CoreTree.canonicalPath($0) == CoreTree.canonicalPath(protectedContainer.path) })
        await appsB.performTrash()
        #expect(midTrashed.all.map(\.1) == [[midApp.path]])
        #expect(FileManager.default.fileExists(atPath: protectedContainer.path))
    }

    @MainActor
    @Test func lateFDAProbeCannotUndoGlobalInvalidationAndClearsAllFourSections() async throws {
        let fixture = try M7Fixture()
        let appRec = try fixture.app("Applications/Scoped.app", id: "com.vendor.scoped", name: "Scoped")
        let dbURL = try fixture.createSQLiteDB(
            "User/TCC.db",
            sql: """
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, last_modified INTEGER, indirect_object_identifier TEXT);
            INSERT INTO access VALUES ('kTCCServiceSystemPolicyAllFiles', 'com.vendor.scoped', 0, 2, 1750000000, 'UNUSED');
            """
        )
        let audit = TCCAuditService(
            userDatabasePath: dbURL.path,
            systemDatabasePath: fixture.url("NoSys/TCC.db").path,
            hasFullDiskAccess: true,
            systemAppRoots: [],
            runningBundleIDsProvider: { [] },
            isBundleIDRegistered: { _ in false }
        )
        let permModel = PermissionsModel(
            auditService: audit,
            resetService: TCCResetService(
                log: OperationLog(directory: fixture.url("LogsGlobal")),
                runner: { _, _ in AppReceiptService.CommandOutput(status: 0, output: Data(), error: "") }
            ),
            fullDiskAccess: true
        )
        let defaults = UserDefaults(suiteName: "tessera.m7.global.\(UUID().uuidString)")!
        let appsModel = AppsModel(
            defaults: defaults,
            trashService: TrashService(
                log: OperationLog(directory: fixture.url("LogsGlobalApps")),
                home: fixture.url("Home").path,
                selfBundle: fixture.url("Self/Tessera.app")
            ),
            leftoverService: AppLeftoverService(
                home: fixture.url("Home").path,
                systemLibraryRoot: fixture.url("SysLib").path,
                zapCatalog: .init(rules: []),
                hasFullDiskAccess: true
            ),
            fullDiskAccess: true
        )
        let spaceModel = SpaceModel(
            defaults: defaults,
            trashService: TrashService(
                log: OperationLog(directory: fixture.url("LogsGlobalSpace")),
                home: fixture.url("Home").path,
                selfBundle: fixture.url("Self/Tessera.app")
            )
        )
        let maintenanceModel = AppsMaintenanceModel()
        let appModel = AppModel(
            defaults: defaults,
            apps: appsModel,
            maintenance: maintenanceModel,
            space: spaceModel,
            permissions: permModel
        )
        // Seed all 4 sections with granted FDA and populated protected state.
        appsModel.install([appRec])
        let protectedFootprint = AppFootprintSummary(
            associatedBytes: 4096,
            associatedCount: 1,
            highConfidenceBytes: 4096,
            highConfidenceCount: 1,
            items: [
                AppLeftoverItem(
                    path: fixture.url("Home/Library/Containers/com.vendor.scoped").path,
                    name: "com.vendor.scoped",
                    sizeBytes: 4096,
                    confidence: .high,
                    kind: .containers,
                    reasonKey: "leftover.reason.bundleID",
                    reasonDetail: nil,
                    requiresAdmin: false
                )
            ]
        )
        appsModel.applyFootprints([appRec.path: protectedFootprint])
        appModel.system.onFullDiskAccessChange?(true)
        if let demo = CoreTree.demo() {
            spaceModel.install(demo)
            spaceModel.select(CoreTree.rootNode)
        }
        #expect(spaceModel.tree != nil && spaceModel.selectedDetail != nil)
        #expect(!appsModel.footprintsByAppPath.isEmpty)

        permModel.installedAppsProvider = { ([appRec], true, 1) }
        permModel.scan()
        for _ in 0..<200 where permModel.isScanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(permModel.totalCount == 1)

        // Start a stale FDA probe that sampled `true` BEFORE `SystemPolicyAllFiles` reset,
        // hold it suspended until AFTER global invalidation completes.
        final class StaleProbeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var callCount = 0
            private var firstEntered = false
            private let releaseFirst = DispatchSemaphore(value: 0)

            var didStartFirst: Bool { lock.withLock { firstEntered } }

            func probe() -> Bool {
                let index = lock.withLock { () -> Int in
                    callCount += 1
                    if callCount == 1 { firstEntered = true }
                    return callCount
                }
                if index == 1 {
                    _ = releaseFirst.wait(timeout: .now() + 5)
                    return true // Stale pre-reset reading!
                }
                return false // Fresh post-reset reading!
            }

            func releaseStale() { releaseFirst.signal() }
        }
        let probeGate = StaleProbeGate()
        appModel.system.volumeProvider = { nil }
        appModel.system.fdaProbeProvider = { probeGate.probe() }

        let staleRefreshTask = appModel.system.refresh()
        for _ in 0..<200 where !probeGate.didStartFirst {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(probeGate.didStartFirst)

        // Execute whole-service `SystemPolicyAllFiles` reset while the stale `true` probe is in flight.
        permModel.requestResetWholeService(TCCServiceDescriptor.forService("kTCCServiceSystemPolicyAllFiles"))
        await permModel.performActiveReset()

        // Immediately (synchronously) after global invalidation, protected footprints & space tree are gone.
        #expect(appsModel.fullDiskAccess == false && appsModel.footprintsByAppPath.isEmpty)
        #expect(spaceModel.tree == nil && spaceModel.selectedDetail == nil && spaceModel.focusDetail == nil)

        // Release the stale probe and wait for it to finish; monotonic generation MUST discard it.
        probeGate.releaseStale()
        await staleRefreshTask.value
        try await Task.sleep(for: .milliseconds(50))

        // All 4 sections stay revoked, protected space/footprint/TCC data stays scrubbed, and result sheet remains visible.
        #expect(appModel.system.hasFullDiskAccess == false)
        #expect(permModel.fullDiskAccess == false)
        #expect(permModel.report.requiresFullDiskAccess && permModel.report.entries.isEmpty)
        if case .result(let res) = permModel.activeSheet {
            #expect(res.succeeded)
        } else {
            Issue.record("Expected result sheet to stay visible after whole-service SystemPolicyAllFiles reset")
        }
        #expect(appsModel.fullDiskAccess == false)
        #expect(appsModel.footprintsByAppPath.values.allSatisfy { $0.associatedBytes == 0 && $0.items.isEmpty })
        #expect(maintenanceModel.fullDiskAccess == false)
        #expect(spaceModel.fullDiskAccess == false)
        #expect(spaceModel.phase == .awaitingAccess)
        #expect(spaceModel.tree == nil && spaceModel.selectedDetail == nil && spaceModel.focusDetail == nil)
        #expect(spaceModel.suggestions.isEmpty && spaceModel.check == nil)

        // Also verify `.byApp` mode synchronously drops protected footprint nodes on FDA revocation.
        appModel.system.onFullDiskAccessChange?(true)
        appsModel.applyFootprints([appRec.path: protectedFootprint])
        spaceModel.setViewMode(.byApp)
        let bytesWithFDA = spaceModel.tree?.nodeInfo(CoreTree.rootNode)?.allocSize ?? 0
        #expect(bytesWithFDA == appRec.sizeBytes + 4096)
        appModel.system.onFullDiskAccessChange?(false)
        let bytesAfterRevoke = spaceModel.tree?.nodeInfo(CoreTree.rootNode)?.allocSize ?? 0
        #expect(bytesAfterRevoke == appRec.sizeBytes)

        // Verify non-protected folder scan in SpaceModel completes cleanly across an FDA toggle (never stalls).
        let plainDir = fixture.url("PlainFolder")
        _ = try fixture.file("PlainFolder/alpha.txt", bytes: 2048)
        spaceModel.load(.folder(plainDir.path), userInitiated: true)
        spaceModel.updateFullDiskAccess(true)
        for _ in 0..<200 where spaceModel.phase != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(spaceModel.phase == .ready && spaceModel.tree != nil)

        // Verify permanent delete stops dispatching subsequent items after FDA revocation
        // and scrubs protected paths from the UI sheet.
        let pFile1 = try fixture.file("Home/Documents/p1.bin", bytes: 512)
        let pFile2 = try fixture.file("Home/Documents/p2.bin", bytes: 512)
        let permDeleted = LockedCommands()
        @MainActor final class SpaceRef { var model: SpaceModel? }
        let sRef = SpaceRef()
        let permSpace = SpaceModel(
            defaults: UserDefaults(suiteName: "tessera.m7.perm.\(UUID().uuidString)")!,
            trashService: TrashService(
                log: OperationLog(directory: fixture.url("LogsPermSpace")),
                home: fixture.url("Home").path,
                selfBundle: fixture.url("Self/Tessera.app"),
                removePermanently: { url, _ in
                    permDeleted.record("perm", [url.path])
                    try FileManager.default.removeItem(at: url)
                    await MainActor.run {
                        sRef.model?.updateFullDiskAccess(false)
                    }
                }
            )
        )
        sRef.model = permSpace
        permSpace.updateFullDiskAccess(true)
        let docsDir = fixture.url("Home/Documents")
        permSpace.load(.folder(docsDir.path), userInitiated: true)
        for _ in 0..<200 where permSpace.phase != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        if let tree = permSpace.tree,
            let n1 = tree.node(atPath: pFile1.path),
            let n2 = tree.node(atPath: pFile2.path)
        {
            permSpace.toggleMark(node: n1)
            permSpace.toggleMark(node: n2)
            permSpace.beginTrashReview()
            await permSpace.performTrash(permanent: true, forceStopRunning: false)
            #expect(permDeleted.all.count == 1)
            #expect(permSpace.trashPhase == nil)
        } else {
            Issue.record("Expected test files in scanned tree")
        }

        // Verify a symlink alias pointing into a protected location (e.g. `Alias -> Home/Documents`)
        // is detected as protected and scrubbed cleanly on FDA revocation.
        let aliasToDocs = fixture.url("AliasToDocs")
        try FileManager.default.createSymbolicLink(at: aliasToDocs, withDestinationURL: docsDir)
        let aliasSpace = SpaceModel(
            defaults: UserDefaults(suiteName: "tessera.m7.alias.\(UUID().uuidString)")!,
            trashService: TrashService(
                log: OperationLog(directory: fixture.url("LogsAliasSpace")),
                home: fixture.url("Home").path,
                selfBundle: fixture.url("Self/Tessera.app")
            )
        )
        aliasSpace.updateFullDiskAccess(true)
        aliasSpace.load(.folder(aliasToDocs.path), userInitiated: true)
        for _ in 0..<200 where aliasSpace.phase != .ready {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(aliasSpace.phase == .ready && aliasSpace.tree != nil)
        aliasSpace.updateFullDiskAccess(false)
        #expect(aliasSpace.phase == .awaitingAccess && aliasSpace.tree == nil)

        // Verify an earlier whole-service `SystemPolicyAllFiles` reset completing after a
        // `false -> true` FDA flicker cancels any newly-opened confirmation sheet.
        final class FlickerGate: @unchecked Sendable {
            private let lock = NSLock()
            private var enteredFlag = false
            private let sem = DispatchSemaphore(value: 0)
            var entered: Bool { lock.withLock { enteredFlag } }
            func wait() {
                lock.withLock { enteredFlag = true }
                _ = sem.wait(timeout: .now() + 5)
            }
            func release() { sem.signal() }
        }
        let flickerGate = FlickerGate()
        let flickerPerm = PermissionsModel(
            auditService: audit,
            resetService: TCCResetService(
                log: OperationLog(directory: fixture.url("LogsFlicker")),
                runner: { _, _ in
                    flickerGate.wait()
                    return AppReceiptService.CommandOutput(status: 0, output: Data(), error: "")
                }
            ),
            fullDiskAccess: true
        )
        flickerPerm.installedAppsProvider = { ([appRec], true, 1) }
        flickerPerm.scan()
        for _ in 0..<200 where flickerPerm.isScanning {
            try await Task.sleep(for: .milliseconds(10))
        }
        flickerPerm.requestResetWholeService(TCCServiceDescriptor.forService("kTCCServiceSystemPolicyAllFiles"))
        let firstResetTask = Task { await flickerPerm.performActiveReset() }
        for _ in 0..<200 where !flickerGate.entered {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Flicker FDA off and back on, then open a different confirmation sheet while first reset is still running.
        flickerPerm.updateFullDiskAccess(false)
        flickerPerm.updateFullDiskAccess(true)
        flickerPerm.requestResetWholeService(TCCServiceDescriptor.forService("kTCCServiceCamera"))
        #expect(flickerPerm.activeSheet != nil)
        flickerGate.release()
        await firstResetTask.value
        #expect(flickerPerm.fullDiskAccess == false)
        #expect(flickerPerm.activeSheet == nil)
    }
}
