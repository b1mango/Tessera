import Foundation
import Testing

@testable import Tessera

@Suite("M10 & M11 CleanModel and SpaceModel UI state")
@MainActor
struct M10CleanModelTests {
    private func scan(_ temp: TemporaryTree) async throws -> CoreTree {
        let session = try #require(CoreScanSession(path: temp.canonicalPath, threads: 2))
        let result = try #require(await session.waitUntilFinished())
        #expect(result.progress.state == .complete)
        return try #require(result.tree)
    }

    private func waitUntil(_ condition: () -> Bool, timeout: Duration = .seconds(5)) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func l1PreselectedAndL2UncheckedByDefault() async throws {
        let temp = try TemporaryTree()
        // L1: safe cache subitem
        try temp.file("Library/Caches/IdleCache/blob.bin", bytes: 16_384)
        // L2: Xcode Archives
        try temp.file("Library/Developer/Xcode/Archives/app.xcarchive", bytes: 16_384)

        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }

        let report = try #require(model.report)
        #expect(report.l1.count == 1)
        #expect(report.l2.count == 1)
        #expect(model.isChecked(report.l1[0].path))
        #expect(!model.isChecked(report.l2[0].path))
        #expect(model.totalCheckedCount == 1)
    }

    @Test func duplicateKeepAtLeastOneInvariantAndTrashFlow() async throws {
        let temp = try TemporaryTree()
        let payload = Data((0..<(2 << 20)).map { UInt8($0 & 0xFF) })
        let keepURL = temp.url.appendingPathComponent("docs/original.bin")
        let copyURL = temp.url.appendingPathComponent("Downloads/original copy.bin")
        try FileManager.default.createDirectory(at: keepURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: copyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: keepURL)
        try payload.write(to: copyURL)

        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        var trashedPaths: [String] = []
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath,
            recycle: { url in
                trashedPaths.append(url.path)
                try FileManager.default.removeItem(at: url)
            }
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }

        model.startDedupScan()
        await waitUntil { model.dedupPhase == .ready }

        let group = try #require(model.dedupReport?.groups.first)
        #expect(group.entries.count == 2)
        let keepPath = group.entries[group.recommendedKeepIndex].file.path
        let copyIndex = group.recommendedKeepIndex == 0 ? 1 : 0
        let copyPath = group.entries[copyIndex].file.path
        #expect(keepPath.hasSuffix("/docs/original.bin"))

        // Selecting recommended copies checks only the non-recommended copy, and locks the last remaining one.
        model.checkRecommendedDuplicates()
        #expect(model.isDuplicateChecked(copyPath))
        #expect(!model.isDuplicateChecked(keepPath))
        #expect(!model.canCheckDuplicate(path: keepPath, in: group))

        // Attempting to force-check the last copy must be ignored.
        model.setDuplicateChecked(keepPath, in: group, true)
        #expect(!model.isDuplicateChecked(keepPath))

        // Review & trash removes only the copy; original remains intact on disk.
        model.beginReview()
        #expect(model.reviewItems.map(\.path) == [copyPath])
        await model.performTrash(permanent: false, forceStopRunning: false)
        #expect(trashedPaths == [copyPath])
        #expect(FileManager.default.fileExists(atPath: keepPath))
        #expect(!FileManager.default.fileExists(atPath: copyPath))
        #expect(model.dedupReport?.groups.isEmpty == true)
    }

    @Test func exclusionWhitelistRemovesItemImmediatelyAndFdaRevokeClearsState() async throws {
        let temp = try TemporaryTree()
        try temp.file("Library/Caches/KeepMe/data.bin", bytes: 16_384)
        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }

        let itemPath = try #require(model.report?.l1.first?.path)
        #expect(model.isChecked(itemPath))

        model.addExclusion(path: itemPath)
        await waitUntil { model.report?.l1.isEmpty == true }
        #expect(!model.isChecked(itemPath))

        // Revoking FDA clears protected state cleanly.
        model.updateFullDiskAccess(false)
        #expect(model.report == nil)
        #expect(model.dedupReport == nil)
        #expect(model.totalCheckedCount == 0)
    }

    @Test func spaceModelDetectsEmptyDirectoryFocus() async throws {
        let temp = try TemporaryTree()
        let empty = temp.url.appendingPathComponent("empty-folder")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let tree = try await scan(temp)

        let defaults = UserDefaults(suiteName: "tessera.test.m11.\(UUID().uuidString)")!
        let space = SpaceModel(defaults: defaults)
        space.updateFullDiskAccess(true)
        space.install(tree)

        let emptyNode = try #require(tree.node(atPath: CoreTree.canonicalPath(empty.path)))
        space.setFocus(emptyNode)
        #expect(space.focusDetail?.info.isDirectory == true)
        #expect(space.focusDetail?.info.hasChildren == false)
    }
}
