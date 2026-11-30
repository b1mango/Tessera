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
        #expect(!apps.resetTCCBeforeUninstall)
        #expect(apps.resettableTCCAppCandidates.map { $0.bundleID } == ["com.vendor.unique"])
        apps.resetTCCBeforeUninstall = true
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

        // P1 #1b: Active uncheckpointed WAL database in a clean writable dir recovers WAL rows
        // inside a private temp snapshot while creating ZERO `-shm` file in the source directory.
        let liveWALDir = fixture.url("LiveWALSource")
        try FileManager.default.createDirectory(at: liveWALDir, withIntermediateDirectories: true)
        let liveSrcDB = liveWALDir.appendingPathComponent("TCC.db")
        var liveWriter: OpaquePointer?
        #expect(sqlite3_open(liveSrcDB.path, &liveWriter) == SQLITE_OK)
        #expect(sqlite3_exec(liveWriter, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER, last_modified INTEGER, indirect_object_identifier TEXT);
            INSERT INTO access VALUES ('kTCCServiceCamera', 'com.vendor.walonly', 0, 2, 1750000000, 'UNUSED');
            """, nil, nil, nil) == SQLITE_OK)
        // Copy only TCC.db + TCC.db-wal (no -shm) to a clean writable directory to prove our scan never creates -shm at source.
        let cleanWALDir = fixture.url("CleanWALOnly")
        try FileManager.default.createDirectory(at: cleanWALDir, withIntermediateDirectories: true)
        let cleanWALDB = cleanWALDir.appendingPathComponent("TCC.db")
        try FileManager.default.copyItem(at: liveSrcDB, to: cleanWALDB)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: liveSrcDB.path + "-wal"), to: URL(fileURLWithPath: cleanWALDB.path + "-wal"))
        sqlite3_close(liveWriter)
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
        #expect(!FileManager.default.fileExists(atPath: cleanWALDB.path + "-shm"))
        #expect(walReport.entries.contains { $0.client == "com.vendor.walonly" && $0.authState == .allowed })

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
}
