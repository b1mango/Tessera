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

    // MARK: - Security Audit Regression Tests (P0 / P1 / P2)

    @Test func p0DuplicateCrossDirectoryOverlapNeverDeletesLastCopy() async throws {
        let temp = try TemporaryTree()
        let payload = Data((0..<(2 << 20)).map { UInt8(($0 &* 7) & 0xFF) })
        let cacheDir = temp.url.appendingPathComponent("Library/Caches/DupOwner")
        let insideCache = cacheDir.appendingPathComponent("shared.bin")
        let outsideCopy = temp.url.appendingPathComponent("Downloads/shared.bin")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try payload.write(to: insideCache)
        try payload.write(to: outsideCopy)

        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.runningOwnersProvider = { [] }
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }

        model.startDedupScan()
        await waitUntil { model.dedupPhase == .ready }

        let group = try #require(model.dedupReport?.groups.first)
        #expect(group.entries.count == 2)
        // L1 pre-selected `Library/Caches/DupOwner`, which covers `insideCache`.
        #expect(model.isChecked(CoreTree.canonicalPath(cacheDir.path)))
        // Therefore checking `outsideCopy` MUST be refused because no uncovered copy would remain!
        let outsidePath = CoreTree.canonicalPath(outsideCopy.path)
        #expect(!model.canCheckDuplicate(path: outsidePath, in: group))
        model.setDuplicateChecked(outsidePath, in: group, true)
        #expect(!model.isDuplicateChecked(outsidePath))
    }

    @Test func p0DuplicateBlocksWhenRetainedRemovedOrTargetMutatedInBothModes() async throws {
        for permanent in [false, true] {
            let temp = try TemporaryTree()
            let payload = Data((0..<(2 << 20)).map { UInt8(($0 &* 13) & 0xFF) })
            let keepURL = temp.url.appendingPathComponent("docs/keep.bin")
            let copyURL = temp.url.appendingPathComponent("Downloads/copy.bin")
            try FileManager.default.createDirectory(at: keepURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: copyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: keepURL)
            try payload.write(to: copyURL)

            let tree = try await scan(temp)
            let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
            var mutatedPaths: [String] = []
            let trash = TrashService(
                log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
                home: temp.canonicalPath,
                recycle: { url in
                    mutatedPaths.append(url.path)
                    try FileManager.default.removeItem(at: url)
                },
                removePermanently: { url, _ in
                    mutatedPaths.append(url.path)
                    try FileManager.default.removeItem(at: url)
                }
            )
            let model = CleanModel(exclusionStore: store, trashService: trash)
            model.runningOwnersProvider = { [] }
            model.updateFullDiskAccess(true)
            model.analyze(tree: tree, applyDefaultChecks: false)
            await waitUntil { model.phase == .ready }

            model.startDedupScan()
            await waitUntil { model.dedupPhase == .ready }

            let group = try #require(model.dedupReport?.groups.first)
            let keepPath = group.entries[group.recommendedKeepIndex].file.path
            let copyPath = group.entries[group.recommendedKeepIndex == 0 ? 1 : 0].file.path

            // Case A: Retained copy disappears after review opens.
            model.checkRecommendedDuplicates()
            model.beginReview()
            #expect(model.reviewItems.map(\.path) == [copyPath])
            try FileManager.default.removeItem(atPath: keepPath)
            await model.performTrash(permanent: permanent, forceStopRunning: false)
            #expect(mutatedPaths.isEmpty)
            #expect(FileManager.default.fileExists(atPath: copyPath))
            model.dismissReview()

            // Restore keepPath, re-scan, then Case B: Target is rewritten in place after review opens.
            try payload.write(to: URL(fileURLWithPath: keepPath))
            let tree2 = try await scan(temp)
            model.analyze(tree: tree2, applyDefaultChecks: false)
            await waitUntil { model.phase == .ready }
            model.startDedupScan()
            await waitUntil { model.dedupPhase == .ready }
            model.checkRecommendedDuplicates()
            model.beginReview()
            let updatedPayload = Data("unique-new-content".utf8)
            try updatedPayload.write(to: URL(fileURLWithPath: copyPath))
            await model.performTrash(permanent: permanent, forceStopRunning: false)
            #expect(mutatedPaths.isEmpty)
            #expect((try? Data(contentsOf: URL(fileURLWithPath: copyPath))) == updatedPayload)
        }
    }

    @Test func p0ExclusionAndPreferenceChangesInvalidateOpenReviewSheet() async throws {
        let temp = try TemporaryTree()
        try temp.file("Library/Caches/Alpha/blob.bin", bytes: 16_384)
        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.runningOwnersProvider = { [] }
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }

        let targetPath = try #require(model.report?.l1.first?.path)
        model.beginReview()
        model.requestPermanentDeleteConfirmation()
        #expect(model.reviewPhase == .confirmingPermanent)

        // Adding exclusion while permanent-delete sheet is open MUST invalidate it synchronously.
        model.addExclusion(path: targetPath)
        #expect(model.reviewPhase == nil)
        #expect(model.reviewItems.isEmpty)
        await waitUntil { model.exclusions.intersects(targetPath) }
    }

    @Test func p1MultiExclusionAtomicMergeAndCorruptStoreFailClosed() async throws {
        let temp = try TemporaryTree()
        let url = temp.url.appendingPathComponent("exclusions.json")
        let store = CleanExclusionStore(fileURL: url)
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        let p1 = temp.canonicalPath + "/one"
        let p2 = temp.canonicalPath + "/two"
        let p3 = temp.canonicalPath + "/three"
        model.addExclusions(paths: [p1, p2, p3])
        await waitUntil { model.exclusions.excludedPaths.count >= 3 }
        #expect(model.exclusions.intersects(p1))
        #expect(model.exclusions.intersects(p2))
        #expect(model.exclusions.intersects(p3))

        // Corrupt JSON must fail closed and block cleanup execution.
        try Data("{corrupt".utf8).write(to: url)
        let brokenModel = CleanModel(exclusionStore: CleanExclusionStore(fileURL: url), trashService: trash)
        await brokenModel.loadExclusionsIfNeeded(forceReload: true)
        #expect(brokenModel.exclusionStoreError != nil)
        #expect(!brokenModel.canExecuteCleanup)
    }

    @Test func p1CachedPreviewIsReadOnlyAndRunningAppCacheBlockedAtExecution() async throws {
        let temp = try TemporaryTree()
        try temp.file("Library/Caches/org.example.Runner/blob.bin", bytes: 16_384)
        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        var trashed: [String] = []
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath,
            recycle: { url in
                trashed.append(url.path)
                try FileManager.default.removeItem(at: url)
            }
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        var isRunningNow = false
        model.runningOwnersProvider = {
            isRunningNow
                ? [RunningCacheOwner(bundleID: "org.example.runner", name: "Runner", executable: "Runner")]
                : []
        }
        model.updateFullDiskAccess(true)

        // Cached preview stays strictly read-only.
        model.analyze(tree: tree, isCachedPreview: true, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }
        #expect(model.isShowingCachedPreview)
        #expect(model.totalCheckedCount == 0)
        #expect(!model.canExecuteCleanup)

        // Live tree unlocks selection, then launching the app before execution blocks cache deletion.
        model.analyze(tree: tree, isCachedPreview: false, applyDefaultChecks: true)
        await waitUntil { !model.isShowingCachedPreview && model.totalCheckedCount == 1 }
        model.beginReview()
        #expect(model.reviewItems.count == 1)
        isRunningNow = true
        await model.performTrash(permanent: false, forceStopRunning: false)
        #expect(trashed.isEmpty)
        if case .finished(let report, _, _) = model.reviewPhase {
            #expect(report.failed.count == 1)
            #expect(report.succeeded.isEmpty)
        } else {
            Issue.record("Expected finished review phase with skipped running app cache")
        }
    }

    @Test func p1ScanCacheCoordinatorClearAllOnlyUnlinksManagedRegularFiles() async throws {
        let temp = try TemporaryTree()
        let cacheDir = URL(fileURLWithPath: temp.canonicalPath + "/cache")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let managed = cacheDir.appendingPathComponent("space-1234abcd.tscache")
        let fakeDir = cacheDir.appendingPathComponent("space-deadbeef.tscache")
        let unrelated = cacheDir.appendingPathComponent("notes.txt")
        let external = URL(fileURLWithPath: temp.canonicalPath + "/outside.txt")
        let symlink = cacheDir.appendingPathComponent("space-abcd1234.tscache")
        try Data("ok".utf8).write(to: managed)
        try FileManager.default.createDirectory(at: fakeDir, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: unrelated)
        try Data("outside".utf8).write(to: external)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: external)

        let removed = try await ScanCacheCoordinator.shared.clearAll(in: cacheDir)
        #expect(removed == 1)
        #expect(!FileManager.default.fileExists(atPath: managed.path))
        #expect(FileManager.default.fileExists(atPath: fakeDir.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
        #expect(FileManager.default.fileExists(atPath: external.path))

        // A symlinked cache directory root MUST be rejected fail-closed.
        let redirectedDir = URL(fileURLWithPath: temp.canonicalPath + "/linked-cache")
        try FileManager.default.createSymbolicLink(at: redirectedDir, withDestinationURL: cacheDir)
        await #expect(throws: (any Error).self) {
            _ = try await ScanCacheCoordinator.shared.clearAll(in: redirectedDir)
        }
    }

    @Test func p2RepeatedFalseFDADoesNotClearOrdinaryFolderReport() async throws {
        let temp = try TemporaryTree()
        try temp.file("project/Cargo.toml", bytes: 128)
        let artifact = try temp.file("project/target/app.o", bytes: 16_384)
        let staleDate = Date(timeIntervalSinceNow: -30 * 86400)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: artifact.path)
        try FileManager.default.setAttributes(
            [.modificationDate: staleDate], ofItemAtPath: artifact.deletingLastPathComponent().path)
        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: "/Users/other-home-for-test"
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.runningOwnersProvider = { [] }
        model.updateFullDiskAccess(false)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }
        #expect(model.report?.l1.count == 1)

        // Repeated `false` probe (e.g. window re-activation) must keep the non-protected folder report.
        model.updateFullDiskAccess(false)
        #expect(model.report?.l1.count == 1)
        #expect(model.phase == .ready)
    }
}
