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
        let text = try String(contentsOf: service.log.fileURL, encoding: .utf8)
        let lines = text.split(separator: "\n")
        #expect(lines.count == 5)
        #expect(text.hasSuffix("\n"))
        for line in lines {
            let object = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            #expect(Set(object.keys).isSuperset(of: ["timestamp", "action", "path", "bytes", "result"]))
            #expect(line.hasPrefix(#"{"action":"trash.application""#))
        }
        let entries = try service.log.entries()
        #expect(entries.map(\.result) == ["success", "rejected", "rejected", "rejected", "failed"])
        #expect(entries.map(\.bytes) == [4096, 10, 20, 30, 40])
        #expect(entries[0].path == apps.appendingPathComponent("Good.app").path)
        #expect(entries[0].error == nil)
        #expect(entries.dropFirst().allSatisfy { $0.error != nil })
        let parser = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        #expect(entries.allSatisfy { (try? parser.parse($0.timestamp)) != nil })

        // A second batch appends instead of overwriting.
        _ = await service.trashApplications([targets[1]])
        #expect(try service.log.entries().count == 6)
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
        #expect(entries.map(\.action) == ["trash.item", "trash.item", "trash.item"])
        #expect(entries.map(\.result) == ["success", "success", "rejected"])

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

        let service = TrashService(
            log: OperationLog(directory: logs),
            home: temp.url.appendingPathComponent("home").path,
            selfBundle: temp.url.appendingPathComponent("Tessera.app"))

        let report = await service.permanentlyDeleteItems([
            TrashTarget(url: victim, name: "old.bin", bytes: 2048),
            TrashTarget(url: URL(fileURLWithPath: "/usr/bin/env"), name: "env", bytes: 10),
            TrashTarget(url: URL(fileURLWithPath: "/"), name: "/", bytes: 10),
        ])
        #expect(report.succeeded.map(\.name) == ["old.bin"])
        #expect(report.failed.map(\.name) == ["env", "/"])
        #expect(!FileManager.default.fileExists(atPath: victim.path))

        let entries = try service.log.entries()
        #expect(entries.map(\.action) == ["delete.permanent", "delete.permanent", "delete.permanent"])
        #expect(entries.map(\.result) == ["success", "rejected", "rejected"])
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
