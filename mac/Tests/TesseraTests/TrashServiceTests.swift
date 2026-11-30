import Foundation
import Testing

@testable import Tessera

private struct RecycleFailure: LocalizedError {
    var errorDescription: String? { "simulated recycle failure" }
}

@Suite("Trash service: protected paths, execution and operation log")
@MainActor
struct TrashServiceTests {
    private let home = "/Users/tester"
    private let selfBundle = URL(fileURLWithPath: "/Applications/Tessera.app")

    private func rejection(_ path: String) -> TrashRejection? {
        TrashService.rejection(for: URL(fileURLWithPath: path), home: home, selfBundle: selfBundle)
    }

    @Test func refusesSystemAndProtectedPaths() {
        #expect(rejection("/") == .root)
        #expect(rejection("/System") == .protectedSystemPath("/System"))
        #expect(rejection("/System/Applications/Safari.app") == .protectedSystemPath("/System"))
        #expect(rejection("/System/Volumes/Data/Applications/Foo.app") == .protectedSystemPath("/System"))
        #expect(rejection("/usr") == .protectedSystemPath("/usr"))
        #expect(rejection("/usr/bin/true") == .protectedSystemPath("/usr"))
        #expect(rejection("/usr/local/bin/tool") == .protectedSystemPath("/usr"))
        #expect(rejection("/bin/ls") == .protectedSystemPath("/bin"))
        #expect(rejection("/sbin/mount") == .protectedSystemPath("/sbin"))
        #expect(rejection("/Library/Apple/System/Library/Foo") == .protectedSystemPath("/Library/Apple"))
        // `..` cannot escape into a protected tree.
        #expect(rejection("/Applications/../System/Library") == .protectedSystemPath("/System"))
        #expect(rejection("/Applications/./../usr/lib") == .protectedSystemPath("/usr"))
    }

    @Test func refusesHomeRootsAndProtectedFolders() {
        #expect(rejection(home) == .home)
        #expect(rejection(home + "/") == .home)
        #expect(rejection("/Users") == .home)  // an ancestor of home
        #expect(rejection("/Applications") == .protectedFolder("/Applications"))
        #expect(rejection("/Library") == .protectedFolder("/Library"))
        #expect(rejection(home + "/Applications") == .protectedFolder(home + "/Applications"))
        #expect(rejection(home + "/Downloads") == .protectedFolder(home + "/Downloads"))
        #expect(
            TrashService.rejection(for: URL(string: "Applications/Foo.app")!, home: home, selfBundle: selfBundle)
                == .notAbsolute)
    }

    @Test func refusesTesseraItself() {
        #expect(rejection("/Applications/Tessera.app") == .runningApplication)
        #expect(rejection("/Applications/Tessera.app/Contents/MacOS/Tessera") == .runningApplication)
        // The real running bundle is refused through the default argument too.
        let service = TrashService()
        #expect(service.rejection(for: Bundle.main.bundleURL) != nil)
    }

    @Test func allowsOrdinaryApplications() {
        #expect(rejection("/Applications/Foo.app") == nil)
        #expect(rejection("/Applications/Utilities/Bar.app") == nil)
        #expect(rejection(home + "/Applications/Baz.app") == nil)
        #expect(rejection("/Systemic/Foo.app") == nil)  // prefix match is per path component
        #expect(rejection("/usrlocal/Foo.app") == nil)
        #expect(rejection("/Applications/Tessera Helper.app") == nil)
    }

    @Test func movesItemsAndWritesJSONLines() async throws {
        let temp = try TemporaryTree("tessera-trash")
        let apps = temp.url.appendingPathComponent("Apps", isDirectory: true)
        let trash = temp.url.appendingPathComponent("Trash", isDirectory: true)
        let logs = temp.url.appendingPathComponent("Logs", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try temp.file("Apps/Good.app/Contents/Info.plist", bytes: 128)
        try temp.file("Apps/Broken.app/Contents/Info.plist", bytes: 64)
        try temp.file("Apps/Tessera.app/Contents/Info.plist", bytes: 32)

        let service = TrashService(
            log: OperationLog(directory: logs),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: apps.appendingPathComponent("Tessera.app"),
            quitTimeout: .milliseconds(200),
            recycle: { url in
                if url.lastPathComponent == "Broken.app" { throw RecycleFailure() }
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            })

        let targets = [
            TrashTarget(url: apps.appendingPathComponent("Good.app"), name: "Good", bytes: 4096),
            TrashTarget(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"), name: "Calculator", bytes: 10),
            TrashTarget(url: apps.appendingPathComponent("Missing.app"), name: "Missing", bytes: 20),
            TrashTarget(url: apps.appendingPathComponent("Tessera.app"), name: "Tessera", bytes: 30),
            TrashTarget(url: apps.appendingPathComponent("Broken.app"), name: "Broken", bytes: 40),
        ]
        let report = await service.trashApplications(targets)

        #expect(report.items.count == 5)
        #expect(report.succeeded.map(\.name) == ["Good"])
        #expect(report.failed.map(\.name) == ["Calculator", "Missing", "Tessera", "Broken"])
        #expect(report.freedBytes == 4096)
        #expect(report.failed.allSatisfy { !($0.error ?? "").isEmpty })
        #expect(report.failed.last?.error == "simulated recycle failure")
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("Good.app").path))
        #expect(!FileManager.default.fileExists(atPath: apps.appendingPathComponent("Good.app").path))
        #expect(FileManager.default.fileExists(atPath: apps.appendingPathComponent("Tessera.app").path))
        #expect(FileManager.default.fileExists(atPath: apps.appendingPathComponent("Broken.app").path))

        // One JSON object per line, keys sorted, readable back.
        // Valid items write an `intent` entry before mutation, followed by `result`.
        let text = try String(contentsOf: service.log.fileURL, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 7)  // 2 intents (Good, Broken) + 5 results
        #expect(text.hasSuffix("\n"))
        for line in lines {
            let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            #expect(Set(object.keys).isSuperset(of: ["timestamp", "action", "path", "bytes", "result", "operationID", "phase"]))
            #expect(line.hasPrefix(#"{"action":"trash.application""#))
        }
        let entries = try service.log.entries()
        let intentEntries = entries.filter { $0.phase == "intent" }
        let resultEntries = entries.filter { $0.phase == "result" }
        #expect(intentEntries.count == 2)
        #expect(intentEntries.allSatisfy { $0.result == "pending" })
        #expect(resultEntries.count == 5)
        // Each valid item's intent appears before its result with matching operationID.
        for intent in intentEntries {
            let intentIndex = try #require(entries.firstIndex(of: intent))
            let matchingResult = try #require(
                resultEntries.first { $0.operationID == intent.operationID && $0.path == intent.path })
            let resultIndex = try #require(entries.firstIndex(of: matchingResult))
            #expect(intentIndex < resultIndex)
        }
        let resultByPath = Dictionary(uniqueKeysWithValues: resultEntries.map { ($0.path, $0) })
        #expect(resultByPath[apps.appendingPathComponent("Good.app").path]?.result == "success")
        #expect(resultByPath["/System/Applications/Calculator.app"]?.result == "rejected")
        #expect(resultByPath[apps.appendingPathComponent("Missing.app").path]?.result == "rejected")
        #expect(resultByPath[apps.appendingPathComponent("Tessera.app").path]?.result == "rejected")
        #expect(resultByPath[apps.appendingPathComponent("Broken.app").path]?.result == "failed")
        let parser = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        #expect(entries.allSatisfy { (try? parser.parse($0.timestamp)) != nil })

        // A second batch appends instead of overwriting.
        _ = await service.trashApplications([targets[1]])
        #expect(try service.log.entries().count == 8)
    }

    @Test func defaultLogLocation() {
        #expect(OperationLog.defaultDirectory.path.hasSuffix("/Library/Logs/Tessera"))
        #expect(OperationLog().fileURL.lastPathComponent == "operations.jsonl")
    }

    @Test func appsModelReviewsTrashesAndClearsChecks() async throws {
        let temp = try TemporaryTree("tessera-trash-flow")
        let root = temp.url.appendingPathComponent("Apps", isDirectory: true)
        let trash = temp.url.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        try temp.file("Apps/One.app/Contents/Info.plist", bytes: 10)
        try temp.file("Apps/Two.app/Contents/Info.plist", bytes: 10)

        let suite = "tessera-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("Logs")),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"),
            recycle: { url in
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            })
        let apps = AppsModel(defaults: defaults, inventoryRoots: [root], trashService: service)

        func app(_ name: String, _ size: UInt64) -> AppRecord {
            AppRecord(
                path: root.appendingPathComponent("\(name).app").path, name: name, sizeBytes: size, version: "1",
                bundleID: "test.\(name)", minOS: "", publisher: "", certificate: "", signingKind: .adHoc, teamID: "",
                installDate: nil, modifiedDate: nil, lastUsedDate: nil, installSource: .manual,
                architecture: .unknown, isSystemLocation: false)
        }
        let one = app("One", 300)
        let two = app("Two", 700)
        apps.install([one, two])
        apps.setChecked(one, true)
        apps.setChecked(two, true)
        #expect(apps.checkedTotalBytes == 1_000)

        apps.beginTrashReview()
        #expect(apps.trashPhase == .review)
        #expect(apps.trashCandidates.map(\.name) == ["Two", "One"])  // largest first
        #expect(apps.trashCandidatesBytes == 1_000)
        #expect(apps.runningCandidatePaths.isEmpty)

        await apps.performTrash()
        guard case .finished(let report) = apps.trashPhase else {
            Issue.record("expected a finished report")
            return
        }
        #expect(report.succeeded.count == 2)
        #expect(report.freedBytes == 1_000)
        #expect(apps.checkedPaths.isEmpty)
        #expect(apps.records.isEmpty)
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("One.app").path))
        apps.dismissTrashFlow()
        #expect(apps.trashPhase == nil)
        #expect(apps.trashCandidates.isEmpty)
    }

    @Test func trashItemsBatchAndCancelledElevation() async throws {
        let temp = try TemporaryTree("tessera-space-trash")
        let logs = temp.url.appendingPathComponent("Logs", isDirectory: true)
        let trash = temp.url.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let a = try temp.file("data/a.bin", bytes: 512)
        let b = try temp.file("data/b.bin", bytes: 1024)

        var batchCallCount = 0
        let service = TrashService(
            log: OperationLog(directory: logs),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"),
            recycleBatch: { urls in
                batchCallCount += 1
                for url in urls {
                    try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
                }
            })

        let targets = [
            TrashTarget(url: a, name: "a.bin", bytes: 512),
            TrashTarget(url: b, name: "b.bin", bytes: 1024),
            TrashTarget(url: URL(fileURLWithPath: "/System/Library/CoreServices"), name: "CoreServices", bytes: 99),
        ]
        let report = await service.trashItems(targets)
        #expect(batchCallCount == 1)
        #expect(report.succeeded.map(\.name) == ["a.bin", "b.bin"])
        #expect(report.failed.map(\.name) == ["CoreServices"])
        #expect(report.freedBytes == 1536)

        let entries = try service.log.entries()
        let results = entries.filter { $0.phase == "result" }
        #expect(entries.filter { $0.phase == "intent" }.count == 2)
        #expect(results.count == 3)
        #expect(results.allSatisfy { $0.action == "trash.item" })
        #expect(Set(results.filter { $0.result == "success" }.map(\.path)) == Set([a.path, b.path]))
        #expect(results.filter { $0.result == "rejected" }.map(\.path) == ["/System/Library/CoreServices"])

        // Cancelled administrator auth marks every batch item failed with a localized message.
        let c = try temp.file("data/c.bin", bytes: 64)
        let d = try temp.file("data/d.bin", bytes: 64)
        let cancelService = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("LogsCancel")),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"),
            recycleBatch: { _ in
                throw NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)
            })
        let cancelled = await cancelService.trashItems([
            TrashTarget(url: c, name: "c.bin", bytes: 64),
            TrashTarget(url: d, name: "d.bin", bytes: 64),
        ])
        #expect(cancelled.succeeded.isEmpty)
        #expect(cancelled.failed.count == 2)
        #expect(cancelled.failed.allSatisfy { $0.error == L10n.string("trash.error.authCancelled") })
    }

    @Test func permanentDeleteEnforcesGuardsAndLogs() async throws {
        let temp = try TemporaryTree("tessera-perm-delete")
        let logs = temp.url.appendingPathComponent("Logs", isDirectory: true)
        let victim = try temp.file("cache/old.bin", bytes: 2048)
        let victimID = try #require(FileIdentity.capture(atPath: victim.path))

        let service = TrashService(
            log: OperationLog(directory: logs),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"))

        let report = await service.permanentlyDeleteItems([
            TrashTarget(url: victim, name: "old.bin", bytes: 2048, expectedIdentity: victimID),
            TrashTarget(url: URL(fileURLWithPath: "/usr/bin/env"), name: "env", bytes: 10),
            TrashTarget(url: URL(fileURLWithPath: "/"), name: "/", bytes: 10),
        ])
        #expect(report.succeeded.map(\.name) == ["old.bin"])
        #expect(report.failed.map(\.name) == ["env", "/"])
        #expect(!FileManager.default.fileExists(atPath: victim.path))

        let entries = try service.log.entries()
        let results = entries.filter { $0.phase == "result" }
        #expect(entries.filter { $0.phase == "intent" }.count == 1)
        #expect(results.count == 3)
        #expect(results.allSatisfy { $0.action == "delete.permanent" })
        #expect(results.filter { $0.result == "success" }.map(\.path) == [victim.path])
        #expect(Set(results.filter { $0.result == "rejected" }.map(\.path)) == Set(["/usr/bin/env", "/"]))
    }

    @Test func rejectsUnverifiedIdentityAndAuditLogDeletion() async throws {
        let temp = try TemporaryTree("tessera-unverified-audit")
        let auditRoot = temp.url.appendingPathComponent("audit-root", isDirectory: true)
        let logs = auditRoot.appendingPathComponent("nested/Logs", isDirectory: true)
        let victim = try temp.file("data/unverified.bin", bytes: 64)
        let service = TrashService(
            log: OperationLog(directory: logs),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"))

        // Permanent delete without expectedIdentity must fail closed and leave the file intact.
        let unverified = await service.permanentlyDeleteItems([
            TrashTarget(url: victim, name: "unverified.bin", bytes: 64, expectedIdentity: nil)
        ])
        #expect(unverified.succeeded.isEmpty)
        #expect(unverified.failed.first?.error == TrashRejection.unverifiedIdentity.message)
        #expect(FileManager.default.fileExists(atPath: victim.path))

        // Attempting to delete the audit log file itself or any ancestor directory must be refused.
        #expect(service.rejection(for: service.log.fileURL) == .protectedAuditLog)
        #expect(service.rejection(for: logs) == .protectedAuditLog)
        #expect(service.rejection(for: auditRoot) == .protectedAuditLog)

        // When operations.jsonl itself is a symlink, the target's parent directory is protected too.
        let realAuditDir = temp.url.appendingPathComponent("real-audit-dir", isDirectory: true)
        let realAuditFile = try temp.file("real-audit-dir/real.jsonl", bytes: 0)
        let symlinkLogs = auditRoot.appendingPathComponent("symlink-logs", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkLogs, withIntermediateDirectories: true)
        let symlinkService = TrashService(
            log: OperationLog(directory: symlinkLogs),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"))
        try FileManager.default.createSymbolicLink(
            atPath: symlinkService.log.fileURL.path, withDestinationPath: realAuditFile.path)
        #expect(symlinkService.rejection(for: realAuditFile) == .protectedAuditLog)
        #expect(symlinkService.rejection(for: realAuditDir) == .protectedAuditLog)
    }

    @Test func refusesCaseAliasesAndIntermediateSymlinksIntoProtectedTrees() throws {
        // Case-insensitive aliases on APFS must still be rejected.
        #expect(rejection("/system/library") == .protectedSystemPath("/System"))
        #expect(rejection("/USR/Bin/true") == .protectedSystemPath("/usr"))
        #expect(rejection("/users/TESTER") == .home)
        #expect(rejection("/users/tester/desktop") == .protectedFolder(home + "/Desktop"))
        #expect(rejection("/applications") == .protectedFolder("/Applications"))
        #expect(rejection("/applications/tessera.app") == .runningApplication)

        // Intermediate directory symlink pointing into /usr must be rejected.
        let temp = try TemporaryTree("tessera-symlink-guard")
        let linkToUsr = temp.url.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(atPath: linkToUsr.path, withDestinationPath: "/usr")
        let throughLink = linkToUsr.appendingPathComponent("bin/true")
        #expect(
            TrashService.rejection(
                for: throughLink, home: temp.url.appendingPathComponent("home").path, selfBundle: selfBundle,
                resolveLinks: true) == .protectedSystemPath("/usr"))

        // A leaf symlink inside a writable temp directory pointing at /System may still be unlinked as a link.
        let leafLink = temp.url.appendingPathComponent("sys-link")
        try FileManager.default.createSymbolicLink(atPath: leafLink.path, withDestinationPath: "/System")
        #expect(
            TrashService.rejection(
                for: leafLink, home: temp.url.appendingPathComponent("home").path, selfBundle: selfBundle,
                resolveLinks: true) == nil)
    }

    @Test func detectsReplacedFileBeforePermanentDeleteAndDoesNotFollowSymlinks() async throws {
        let temp = try TemporaryTree("tessera-toctou")
        let logs = temp.url.appendingPathComponent("Logs", isDirectory: true)
        let original = try temp.file("work/doc.txt", bytes: 100)
        let originalIdentity = try #require(FileIdentity.capture(atPath: original.path))

        // Simulate another process atomically replacing the file with a new inode at the same path.
        let replacement = temp.url.appendingPathComponent("work/doc.txt.new")
        try Data("important replacement".utf8).write(to: replacement)
        _ = try FileManager.default.replaceItemAt(original, withItemAt: replacement)

        let service = TrashService(
            log: OperationLog(directory: logs),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"))
        let report = await service.permanentlyDeleteItems([
            TrashTarget(url: original, name: "doc.txt", bytes: 100, expectedIdentity: originalIdentity)
        ])
        #expect(report.succeeded.isEmpty)
        #expect(report.failed.first?.error == TrashRejection.identityChanged.message)
        // Replacement file is untouched!
        #expect(try String(contentsOf: original, encoding: .utf8) == "important replacement")

        // Permanent deletion of a directory containing a symlink must NOT delete the symlink's target.
        let external = try temp.file("keep/precious.txt", bytes: 42)
        let victimDir = temp.url.appendingPathComponent("victim-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: victimDir, withIntermediateDirectories: true)
        try temp.file("victim-dir/nested/a.bin", bytes: 16)
        let nestedLink = victimDir.appendingPathComponent("link-to-precious")
        try FileManager.default.createSymbolicLink(atPath: nestedLink.path, withDestinationPath: external.path)
        let dirIdentity = try #require(FileIdentity.capture(atPath: victimDir.path))

        let dirReport = await service.permanentlyDeleteItems([
            TrashTarget(url: victimDir, name: "victim-dir", bytes: 16, expectedIdentity: dirIdentity)
        ])
        #expect(dirReport.succeeded.count == 1)
        #expect(!FileManager.default.fileExists(atPath: victimDir.path))
        #expect(FileManager.default.fileExists(atPath: external.path))
    }

    @Test func abortsDeletionWhenAuditLogCannotBeWritten() async throws {
        let temp = try TemporaryTree("tessera-unwritable-log")
        let victim = try temp.file("data/target.bin", bytes: 128)
        let victimID = try #require(FileIdentity.capture(atPath: victim.path))
        // Point OperationLog.directory at an existing regular file so directory creation fails.
        let blockingFile = try temp.file("not-a-directory", bytes: 4)

        let service = TrashService(
            log: OperationLog(directory: blockingFile),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"))

        let report = await service.permanentlyDeleteItems([
            TrashTarget(url: victim, name: "target.bin", bytes: 128, expectedIdentity: victimID)
        ])
        #expect(report.succeeded.isEmpty)
        #expect(report.failed.count == 1)
        #expect(report.auditLogError != nil)
        // Victim must remain untouched when write-ahead intent logging fails.
        #expect(FileManager.default.fileExists(atPath: victim.path))
    }

    @Test func autoRestoreRequiresFullDiskAccessForAncestorsOfProtectedFolders() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        #expect(SpaceModel.requiresFullDiskAccess(.folder(home + "/Library"), userInitiated: false))
        #expect(SpaceModel.requiresFullDiskAccess(.folder(home + "/Library/Application Support"), userInitiated: false))
        #expect(!SpaceModel.requiresFullDiskAccess(.folder(home + "/Library"), userInitiated: true))
    }

    @Test func staleFullDiskAccessResetOnlyTargetsMissingTesseraGrant() {
        #expect(SystemStatusService.shouldResetStaleFullDiskAccess(hasAccess: false, bundleID: "com.b1mango.tessera"))
        #expect(!SystemStatusService.shouldResetStaleFullDiskAccess(hasAccess: true, bundleID: "com.b1mango.tessera"))
        #expect(!SystemStatusService.shouldResetStaleFullDiskAccess(hasAccess: false, bundleID: nil))
        #expect(!SystemStatusService.shouldResetStaleFullDiskAccess(hasAccess: false, bundleID: "com.apple.dt.xctest"))
    }

    @Test func escalatesPermissionErrorsToElevatedFinderTrashInOneBatch() async throws {
        let temp = try TemporaryTree("tessera-elevated-trash")
        let trash = temp.url.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let appA = try temp.file("Apps/RootA.app/Contents/Info.plist", bytes: 32).deletingLastPathComponent()
            .deletingLastPathComponent()
        let appB = try temp.file("Apps/RootB.app/Contents/Info.plist", bytes: 32).deletingLastPathComponent()
            .deletingLastPathComponent()
        let idA = try #require(FileIdentity.capture(atPath: appA.path))
        let idB = try #require(FileIdentity.capture(atPath: appB.path))

        var elevatedBatches: [[URL]] = []
        let service = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("Logs")),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"),
            recycle: { _ in
                throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)
            },
            recycleElevated: { urls in
                elevatedBatches.append(urls)
                for url in urls {
                    try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
                }
            })

        let report = await service.trashApplications(
            [
                TrashTarget(url: appA, name: "RootA", bytes: 100, expectedIdentity: idA),
                TrashTarget(url: appB, name: "RootB", bytes: 200, expectedIdentity: idB),
            ], requireIdentity: true)

        #expect(elevatedBatches.count == 1)
        #expect(elevatedBatches[0].count == 2)
        #expect(report.succeeded.count == 2)
        #expect(report.failed.isEmpty)
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("RootA.app").path))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("RootB.app").path))

        #expect(TrashService.isPermissionError(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
        #expect(TrashService.isPermissionError(NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))))
        #expect(
            TrashService.isPermissionError(
                NSError(
                    domain: NSCocoaErrorDomain, code: 0,
                    userInfo: [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM))])))
        #expect(!TrashService.isPermissionError(RecycleFailure()))
    }

    @Test func detectsAndStopsRunningBundleHelperProcessBeforeTrashing() async throws {
        let temp = try TemporaryTree("tessera-running-helper")
        let trash = temp.url.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let bundle = temp.url.appendingPathComponent("RunningTool", isDirectory: true)
        let macosDir = bundle.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macosDir, withIntermediateDirectories: true)
        let helper = macosDir.appendingPathComponent("sleep-helper")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: helper)
        // Re-sign ad-hoc so AMFI allows executing the copied binary under `swift test`.
        let sign = Process()
        sign.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", helper.path]
        sign.standardOutput = FileHandle.nullDevice
        sign.standardError = FileHandle.nullDevice
        try sign.run()
        sign.waitUntilExit()
        #expect(sign.terminationStatus == 0)

        let proc = Process()
        proc.executableURL = helper
        proc.arguments = ["30"]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        defer {
            if proc.isRunning { proc.terminate() }
        }

        // Give the kernel a moment to publish the exec path.
        try await Task.sleep(for: .milliseconds(100))
        #expect(proc.isRunning)
        let id = try #require(FileIdentity.capture(atPath: bundle.path))
        let target = TrashTarget(url: bundle, name: "Running", bytes: 500, expectedIdentity: id)
        #expect(TrashService.isRunning(target))
        #expect(TrashService.runningPaths(of: [target]).contains(bundle.path))

        let service = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("Logs")),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"),
            quitTimeout: .seconds(2),
            recycle: { url in
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            })

        let report = await service.trashApplications([target], requireIdentity: true, forceStopRunning: true)
        #expect(report.succeeded.count == 1)
        #expect(!proc.isRunning)
        #expect(!TrashService.isRunning(target))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("RunningTool").path))
    }

    @Test func spaceModelMarksNormalizesAncestorsAndDeletes() async throws {
        let temp = try TemporaryTree("tessera-space-mark")
        try temp.file("dir/child.bin", bytes: 8_192)
        try temp.file("sibling.bin", bytes: 16_384)
        let trash = temp.url.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)

        let session = try #require(CoreScanSession(path: temp.url.path, threads: 2))
        let scanResult = try #require(await session.waitUntilFinished(timeout: .seconds(15)))
        let tree = try #require(scanResult.tree)

        let suite = "tessera-space-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("Logs")),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"),
            recycle: { url in
                try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
            })
        let space = SpaceModel(defaults: defaults, trashService: service)
        space.install(tree)

        let dirNode = try #require(tree.node(atPath: temp.canonicalPath + "/dir"))
        let childNode = try #require(tree.node(atPath: temp.canonicalPath + "/dir/child.bin"))
        let siblingNode = try #require(tree.node(atPath: temp.canonicalPath + "/sibling.bin"))

        // Mark child, then mark its parent dir -> parent replaces child (no double counting).
        space.toggleMark(node: childNode)
        #expect(space.markedItems.count == 1)
        #expect(space.markState(for: childNode) == .marked)

        space.toggleMark(node: dirNode)
        #expect(space.markedItems.count == 1)
        #expect(space.markState(for: dirNode) == .marked)
        #expect(space.markState(for: childNode) == .coveredByAncestor)

        // Toggling a child covered by an already-marked ancestor does not unmark the ancestor.
        space.toggleMark(node: childNode)
        #expect(space.markState(for: dirNode) == .marked)

        space.toggleMark(node: siblingNode)
        #expect(space.markedItems.count == 2)

        // Review -> permanent confirmation -> back -> execute trash.
        space.beginTrashReview()
        #expect(space.trashPhase == .review)
        space.requestPermanentDeleteConfirmation()
        #expect(space.trashPhase == .confirmingPermanent)
        space.cancelPermanentDeleteConfirmation()
        #expect(space.trashPhase == .review)

        await space.performTrash(permanent: false)
        guard case .finished(let report, let permanent) = space.trashPhase else {
            Issue.record("expected finished trash phase")
            return
        }
        #expect(permanent == false)
        #expect(report.succeeded.count == 2)
        #expect(space.markedItems.isEmpty)
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("dir").path))
        #expect(FileManager.default.fileExists(atPath: trash.appendingPathComponent("sibling.bin").path))

        space.dismissTrashFlow()
        #expect(space.trashPhase == nil)
    }
}
