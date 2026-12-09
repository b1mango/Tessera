import Darwin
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

    @Test func directoryRulesSurviveStaging() throws {
        let temp = try TemporaryTree()
        let fm = FileManager.default
        for (relative, rule) in [
            ("Library/Containers/com.docker.docker/Data/vms", "vm-data"),
            ("Downloads/Vendor.pkg", "download-installer"),
            ("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", "browser-cache"),
            ("repo/target", "project-builds"),
        ] {
            try temp.file(relative + "/installer.pkg", bytes: 32)
            let original = URL(fileURLWithPath: temp.canonicalPath).appendingPathComponent(relative)
            let identity = try #require(FileIdentity.capture(atPath: original.path))
            let staged = original.deletingLastPathComponent().appendingPathComponent(".tessera-fixture")
            try fm.moveItem(at: original, to: staged)
            let anchored = rule == "project-builds"
            let anchor = original.deletingLastPathComponent().appendingPathComponent("Cargo.toml")
            if anchored { try Data().write(to: anchor) }
            let now = Date().addingTimeInterval(15 * 86400)
            func safe() -> Bool {
                CoreTree.directoryIsSafe(staged.path, originalPath: original.path, identity: identity,
                    excludedPaths: [], ruleID: rule, expectedAnchor: anchored ? "Cargo.toml" : nil,
                    minDormantDays: anchored ? 14 : 0, nowUnix: UInt32(now.timeIntervalSince1970))
            }
            #expect(safe())
            for denied in ["CloudKit", "Bookmarks", "Nested.app"] {
                let child = staged.appendingPathComponent(denied)
                try fm.createDirectory(at: child, withIntermediateDirectories: false)
                #expect(!safe())
                try fm.removeItem(at: child)
            }
            if anchored {
                try fm.removeItem(at: anchor)
                #expect(!safe())
                try Data().write(to: anchor)
                let fresh = staged.appendingPathComponent("new")
                try Data().write(to: fresh)
                try fm.setAttributes([.modificationDate: now], ofItemAtPath: fresh.path)
                #expect(!safe())
            }
        }
    }

    @Test(arguments: [false, true]) func rejectedStagedTargetRestoresNameIdentityAndBytes(directory: Bool) async throws {
        let temp = try TemporaryTree()
        let file = try temp.file(directory ? "candidate/content" : "candidate", bytes: 256)
        let original = URL(fileURLWithPath: temp.canonicalPath).appendingPathComponent("candidate")
        let identity = try #require(FileIdentity.capture(atPath: original.path))
        let data = try Data(contentsOf: file)
        await #expect(throws: TrashRejection.reviewRejected("fixture veto")) {
            try await TrashService.removeItemPermanentlyVerified(original, expected: identity, expectedVersion: nil) { staged in
                #expect(!FileManager.default.fileExists(atPath: original.path))
                #expect(FileIdentity.capture(atPath: staged.path) == identity)
                return "fixture veto"
            }
        }
        #expect(FileIdentity.capture(atPath: original.path) == identity)
        #expect(try Data(contentsOf: file) == data)
        #expect(try FileManager.default.contentsOfDirectory(atPath: temp.canonicalPath) == ["candidate"])
    }

    @Test func appModelAndItsSubmodelsAreReleased() {
        var app: AppModel? = AppModel()
        weak let root = app
        weak let clean = app?.clean
        weak let space = app?.space
        weak let apps = app?.apps
        weak let maintenance = app?.maintenance
        weak let permissions = app?.permissions
        weak let system = app?.system
        app = nil
        #expect(root == nil && clean == nil && space == nil && apps == nil)
        #expect(maintenance == nil && permissions == nil && system == nil)
    }

    @Test func lossySnapshotBlocksMarkReviewAndExecution() async throws {
        let temp = try TemporaryTree()
        let url = try temp.file("target", bytes: 4096)
        let tree = try await scan(temp)
        let cache = temp.url.appendingPathComponent("snapshot")
        #expect(tree.saveCache(to: cache))
        // APFS rejects invalid UTF-8 at creation. Use the persisted lossy bit
        // produced by scans of volumes that support byte-oriented names.
        var data = try Data(contentsOf: cache)
        data[12] = 1
        data.replaceSubrange(56..<60, with: [0, 0, 0, 0])
        var crc = UInt32.max
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xEDB88320) }
        }
        var checksum = (~crc).littleEndian
        withUnsafeBytes(of: &checksum) { data.replaceSubrange(56..<60, with: $0) }
        try data.write(to: cache)
        let lossy = try #require(CoreTree.loadCache(from: cache))
        #expect(lossy.isNamesLossy)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        defaults.set("folder:" + temp.canonicalPath, forKey: SpaceModel.locationKey)
        let model = SpaceModel(defaults: defaults, trashService: TrashService(home: temp.canonicalPath))
        let node = try #require(tree.node(atPath: CoreTree.canonicalPath(url.path)))
        model.install(tree)
        model.toggleMark(node: node)
        model.install(lossy)
        #expect(!model.canMark(node: node))
        model.beginTrashReview()
        #expect(model.trashPhase == nil)
        model.install(tree)
        model.beginTrashReview()
        #expect(model.trashPhase == .review)
        model.install(lossy)
        for permanent in [false, true] { await model.performTrash(permanent: permanent) }
        #expect(FileManager.default.fileExists(atPath: url.path))
        model.clearMarks()
        model.toggleMark(node: node)
        #expect(model.markedItems.isEmpty)
    }

    @Test(arguments: [false, true]) func addedProtectedDescendantBlocksReviewedDirectory(permanent: Bool) async throws {
        let temp = try TemporaryTree()
        let relative = "Library/Caches/Vendor/nested"
        try temp.file(relative + "/data", bytes: 4096)
        let model = CleanModel(exclusionStore: CleanExclusionStore(fileURL: temp.url.appendingPathComponent("policy")),
            trashService: TrashService(log: OperationLog(directory: temp.url.appendingPathComponent("log")),
                home: temp.canonicalPath, recycle: { try FileManager.default.removeItem(at: $0) }))
        model.runningOwnersProvider = { [] }
        model.updateFullDiskAccess(true)
        model.analyze(tree: try await scan(temp), applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }
        model.beginReview()
        #expect(model.reviewItems.map(\.path) == [temp.canonicalPath + "/Library/Caches/Vendor"])
        let protected = try temp.file(relative + "/Bookmarks", bytes: 128)
        await model.performTrash(permanent: permanent, forceStopRunning: false)
        guard case .finished(let report, _, _) = model.reviewPhase else { Issue.record("Expected a rejection report"); return }
        #expect(report.items.count == 1 && report.succeeded.isEmpty)
        #expect(FileManager.default.fileExists(atPath: protected.path))
    }

    @Test func retainedDigestMismatchWithOriginalMetadataBlocksPermanentDelete() async throws {
        let temp = try TemporaryTree()
        try temp.file("Docs/keep", bytes: 2 << 20)
        try temp.file("Downloads/copy", bytes: 2 << 20)
        let model = CleanModel(exclusionStore: CleanExclusionStore(fileURL: temp.url.appendingPathComponent("policy")),
            trashService: TrashService(log: OperationLog(directory: temp.url.appendingPathComponent("log")), home: temp.canonicalPath))
        model.updateFullDiskAccess(true)
        let tree = try await scan(temp)
        defer { withExtendedLifetime(tree) {} }
        model.analyze(tree: tree, applyDefaultChecks: false)
        await waitUntil { model.phase == .ready }
        try #require(model.isPolicyReadyForSelection)
        model.startDedupScan()
        await waitUntil { model.dedupPhase == .ready }
        try #require(model.dedupPhase == .ready)
        try #require(model.dedupReport?.groups.count == 1)
        model.checkRecommendedDuplicates()
        model.beginReview()
        let evidence = try #require(model.reviewItems.first?.duplicateEvidences.first)
        let retained = try #require(evidence.retainedCopies.first)
        let before = try #require(LibraryScanPaths.metadata(retained.path))
        let file = try FileHandle(forWritingTo: URL(fileURLWithPath: retained.path))
        try file.write(contentsOf: Data([0x55]))
        try file.close()
        let times = [before.st_atimespec, before.st_mtimespec]
        try #require(utimensat(AT_FDCWD, retained.path, times, 0) == 0)
        #expect(retained.matchesLiveDisk())
        await model.performTrash(permanent: true, forceStopRunning: false)
        guard case .finished(let report, _, _) = model.reviewPhase else { Issue.record("Expected a rejection report"); return }
        #expect(report.items.count == 1 && report.succeeded.isEmpty)
        #expect(FileManager.default.fileExists(atPath: evidence.target.path))
        #expect(FileManager.default.fileExists(atPath: retained.path))
    }

    @Test(arguments: [false, true]) func permanentDeleteVerifiesCoveredCopyAtStagedPath(rewrite: Bool) async throws {
        let temp = try TemporaryTree()
        let keep = try temp.file("Documents/keep", bytes: 2 << 20)
        let copy = try temp.file("Library/Caches/Vendor/nested/copy", bytes: 2 << 20)
        let directory = temp.canonicalPath + "/Library/Caches/Vendor"
        let model = CleanModel(exclusionStore: CleanExclusionStore(fileURL: temp.url.appendingPathComponent("policy")),
            trashService: TrashService(log: OperationLog(directory: temp.url.appendingPathComponent("log")), home: temp.canonicalPath))
        model.runningOwnersProvider = { [] }
        model.updateFullDiskAccess(true)
        let tree = try await scan(temp)
        defer { withExtendedLifetime(tree) {} }
        model.analyze(tree: tree, applyDefaultChecks: false)
        await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }
        model.startDedupScan()
        await waitUntil { model.dedupPhase == .ready }
        model.setChecked(directory, true)
        model.beginReview()
        let item = try #require(model.reviewItems.first)
        try #require(item.path == directory && item.duplicateEvidences.count == 1)
        if rewrite {
            let before = try #require(LibraryScanPaths.metadata(copy.path))
            let handle = try FileHandle(forWritingTo: copy)
            try handle.write(contentsOf: Data([1]))
            try handle.close()
            try #require(utimensat(AT_FDCWD, copy.path, [before.st_atimespec, before.st_mtimespec], 0) == 0)
        }
        await model.performTrash(permanent: true, forceStopRunning: false)
        guard case .finished(let report, _, _) = model.reviewPhase else { Issue.record("Missing result"); return }
        #expect(report.succeeded.count == (rewrite ? 0 : 1))
        #expect(FileManager.default.fileExists(atPath: copy.path) == rewrite)
        #expect(FileManager.default.fileExists(atPath: keep.path))
    }

    @Test func ordinaryFolderAnalysisRestartsAfterFDARevocation() async throws {
        let temp = try TemporaryTree()
        try temp.file("Library/Caches/Vendor/data", bytes: 4096)
        let model = CleanModel(exclusionStore: CleanExclusionStore(fileURL: temp.url.appendingPathComponent("policy")),
            trashService: TrashService(home: "/Users/other-home-for-test"))
        model.updateFullDiskAccess(true)
        model.analyze(tree: try await scan(temp), applyDefaultChecks: true)
        #expect(model.phase == .analyzing && model.report == nil)
        model.updateFullDiskAccess(false)
        await waitUntil { model.phase == .ready }
        #expect(model.report?.l1.count == 1 && model.checkedPaths.count == 1)
        #expect(model.report?.trash == nil)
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

    @Test func passiveUpdateKeepsReportUntilExplicitRefresh() async throws {
        let temp = try TemporaryTree()
        try temp.file("Library/Caches/One/data", bytes: 8192)
        let first = try await scan(temp)
        let model = CleanModel(exclusionStore: CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json")),
            trashService: TrashService(home: temp.canonicalPath))
        let initial = SpaceTreeSnapshotState(tree: first, isScanning: false, isAwaitingAccess: false,
            isFromCache: false, location: .folder(temp.canonicalPath), locationGeneration: 1, userInitiated: true)
        model.treeProvider = { initial }
        model.updateFullDiskAccess(true)
        model.activate()
        await waitUntil { model.report != nil }
        let firstDate = try #require(model.lastAnalyzedAt)
        try temp.file("Library/Caches/Two/data", bytes: 8192)
        var next = initial
        next.tree = try await scan(temp)
        next.isPassiveWatchUpdate = true
        model.onSpaceTreeUpdated(next)
        try await Task.sleep(for: .milliseconds(100))
        #expect(model.lastAnalyzedAt == firstDate && model.report?.l1.count == 1)
        next.isPassiveWatchUpdate = false
        model.onSpaceTreeUpdated(next)
        await waitUntil { model.report?.l1.count == 2 }
        #expect(model.report?.l1.count == 2)
    }

    @Test func cachedGroupsTrackSearchReportAndSelectionIndependently() async throws {
        let temp = try TemporaryTree()
        try temp.file("Library/Caches/One/data", bytes: 8192)
        try temp.file("Library/Caches/Two/data", bytes: 16384)
        try temp.file("Library/Developer/Xcode/Archives/app.xcarchive", bytes: 8192)
        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let model = CleanModel(exclusionStore: store, trashService: TrashService(home: temp.canonicalPath))
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }
        let one = temp.canonicalPath + "/Library/Caches/One"
        let two = temp.canonicalPath + "/Library/Caches/Two"
        #expect(model.l1Groups.flatMap(\.items).map(\.path) == [two, one])
        #expect(!model.l2Groups.isEmpty)
        model.searchText = "/ONE"
        #expect(model.l1Groups.flatMap(\.items).map(\.path) == [one])
        #expect(model.l2Groups.isEmpty)
        #expect(model.auditItemByPath[two] != nil)
        model.toggleChecked(one)
        #expect(!model.isChecked(one))
        #expect(model.l1Groups.flatMap(\.items).map(\.path) == [one])
        model.searchText = ""
        #expect(!model.l2Groups.isEmpty)
        model.addExclusion(path: two)
        await waitUntil { model.auditItemByPath[two] == nil }
        #expect(model.l1Groups.flatMap(\.items).map(\.path) == [one])
        #expect(model.auditItemByPath[two] == nil)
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
        model.runningOwnersProvider = { [] }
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
        model.runningOwnersProvider = {
            [RunningCacheOwner(bundleID: "org.example.runner", name: "Runner", executable: "Runner")]
        }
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

    // MARK: - Round 2 Exact Race-Window Regression Tests

    @Test func r2P0MidBatchRetainedRemovalAndPermanentAtomicVersionRollback() async throws {
        // Part A: Mid-batch mutation during item 1's deletion callback must block item 2 (duplicate copy).
        for permanent in [false, true] {
            let temp = try TemporaryTree()
            try temp.file("Library/Caches/BatchFirst/a.bin", bytes: 4 << 20)
            let payload = Data((0..<(2 << 20)).map { UInt8(($0 &* 17) & 0xFF) })
            let keepURL = temp.url.appendingPathComponent("docs/keep.bin")
            let copyURL = temp.url.appendingPathComponent("Downloads/copy.bin")
            try FileManager.default.createDirectory(at: keepURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: copyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: keepURL)
            try payload.write(to: copyURL)

            let tree = try await scan(temp)
            let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
            let keepCanonical = CoreTree.canonicalPath(keepURL.path)
            let copyCanonical = CoreTree.canonicalPath(copyURL.path)
            var mutated: [String] = []
            let onMutate: @MainActor (URL) throws -> Void = { url in
                mutated.append(url.path)
                try FileManager.default.removeItem(at: url)
                // Simulate external deletion of the retained original RIGHT AFTER item 1 succeeds,
                // BEFORE item 2 (copyURL) gets its turn inside the same TrashService batch!
                if url.path != copyCanonical, FileManager.default.fileExists(atPath: keepCanonical) {
                    try FileManager.default.removeItem(atPath: keepCanonical)
                }
            }
            let trash = TrashService(
                log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
                home: temp.canonicalPath,
                recycle: { url in try onMutate(url) },
                removePermanently: { url, _ in try onMutate(url) }
            )
            let model = CleanModel(exclusionStore: store, trashService: trash)
            model.runningOwnersProvider = { [] }
            model.updateFullDiskAccess(true)
            model.analyze(tree: tree, applyDefaultChecks: true)
            await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }
            model.startDedupScan()
            await waitUntil { model.dedupPhase == .ready }
            model.checkRecommendedDuplicates()
            model.beginReview()
            #expect(model.reviewItems.count == 2)

            await model.performTrash(permanent: permanent, forceStopRunning: false)
            // Item 1 (4MB cache) succeeded; item 2 (2MB duplicate) MUST have been blocked mid-batch!
            #expect(!mutated.contains(copyCanonical))
            #expect(FileManager.default.fileExists(atPath: copyCanonical))
        }

        // Part B: Direct atomic permanent deletion rolls back when file is rewritten in-place with same inode.
        let temp = try TemporaryTree()
        let file = try temp.file("target.bin", bytes: 4096)
        let canonical = CoreTree.canonicalPath(file.path)
        let id = try #require(FileIdentity.capture(atPath: canonical))
        let st = try #require(LibraryScanPaths.metadata(canonical))
        let staleVersion = FileContentVersion(
            logicalSize: UInt64(st.st_size),
            mtimeSeconds: Int64(st.st_mtimespec.tv_sec),
            mtimeNanoseconds: UInt32(st.st_mtimespec.tv_nsec)
        )
        // Rewrite file in-place (preserving inode, changing size).
        let fh = try FileHandle(forWritingTo: URL(fileURLWithPath: canonical))
        try fh.truncate(atOffset: 0)
        try fh.write(contentsOf: Data("new-unique-data".utf8))
        try fh.close()

        await #expect(throws: TrashRejection.identityChanged) {
            try await TrashService.removeItemPermanentlyVerified(
                URL(fileURLWithPath: canonical), expected: id, expectedVersion: staleVersion)
        }
        #expect((try? Data(contentsOf: URL(fileURLWithPath: canonical))) == Data("new-unique-data".utf8))
    }

    @Test func r2P0PolicyMutationWindowAndCachedToLiveWindowBlockReview() async throws {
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
        // Before initial policy load finishes, fail closed.
        #expect(!model.loadedExclusions)
        #expect(!model.isPolicyReadyForSelection)

        model.updateFullDiskAccess(true)
        // Cached preview first:
        model.analyze(tree: tree, isCachedPreview: true, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready }
        #expect(model.isShowingCachedPreview)

        // Immediately start live analysis while old cached report is still displayed:
        // `isShowingCachedPreview` MUST stay true until the live result replaces `report`.
        model.analyze(tree: tree, isCachedPreview: false, applyDefaultChecks: true)
        #expect(model.isShowingCachedPreview)
        #expect(!model.canExecuteCleanup)
        model.beginReview()
        #expect(model.reviewPhase == nil)
        await waitUntil { !model.isShowingCachedPreview && model.totalCheckedCount == 1 }

        // Mutate preferences: synchronously locks review until save + re-analysis completes.
        model.updatePreferences { $0.buildDormantDays = 30 }
        #expect(model.pendingPolicyMutations > 0)
        #expect(!model.isPolicyReadyForSelection)
        #expect(!model.canExecuteCleanup)
        model.beginReview()
        #expect(model.reviewPhase == nil)
        await waitUntil { model.pendingPolicyMutations == 0 && model.reportPolicyEpoch == model.policyEpoch }
        #expect(model.isPolicyReadyForSelection)
    }

    @Test func r2P1ScanCacheClearAllowsSubsequentSaves() async throws {
        let temp = try TemporaryTree()
        try temp.file("a.txt", bytes: 4096)
        let tree = try await scan(temp)
        let cacheDir = URL(fileURLWithPath: temp.canonicalPath + "/cache")
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        let epochBefore = await ScanCacheCoordinator.shared.currentClearEpoch()
        _ = await ScanCacheCoordinator.shared.saveIfLatest(
            tree: tree, rootPath: temp.canonicalPath, generation: 1, expectedClearEpoch: epochBefore)
        _ = try await ScanCacheCoordinator.shared.clearAll(in: cacheDir)
        let epochAfter = await ScanCacheCoordinator.shared.currentClearEpoch()
        #expect(epochAfter != epochBefore)

        // Stale save from before clear is dropped, while a fresh scan at epochAfter succeeds.
        let staleSaved = await ScanCacheCoordinator.shared.saveIfLatest(
            tree: tree, rootPath: temp.canonicalPath, generation: 2, expectedClearEpoch: epochBefore)
        #expect(!staleSaved)
        let freshSaved = await ScanCacheCoordinator.shared.saveIfLatest(
            tree: tree, rootPath: temp.canonicalPath, generation: 1, expectedClearEpoch: epochAfter)
        #expect(freshSaved)
    }

    @Test func r2P1FdaRevokeClearsFinishedTrashSummaryOnOrdinaryFolder() async throws {
        let temp = try TemporaryTree()
        try temp.file("project/Cargo.toml", bytes: 128)
        let artifact = try temp.file("project/target/app.o", bytes: 16_384)
        let staleDate = Date(timeIntervalSinceNow: -30 * 86400)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: artifact.path)
        try FileManager.default.setAttributes(
            [.modificationDate: staleDate], ofItemAtPath: artifact.deletingLastPathComponent().path)
        try temp.file(".Trash/old.txt", bytes: 8192)

        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: temp.canonicalPath,
            recycle: { url in try FileManager.default.removeItem(at: url) }
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.runningOwnersProvider = { [] }
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready && model.totalCheckedCount == 1 }
        model.beginReview()
        await model.performTrash(permanent: false, forceStopRunning: false)
        if case .finished(_, _, let summaryBefore) = model.reviewPhase {
            #expect(summaryBefore != nil)
        } else {
            Issue.record("Expected finished review phase with Trash summary before FDA revoke")
        }

        // Revoking FDA MUST scrub `trashSummary` even when all finished items were ordinary paths.
        model.updateFullDiskAccess(false)
        if case .finished(_, _, let summaryAfter) = model.reviewPhase {
            #expect(summaryAfter == nil)
        }
    }

    // MARK: - Round 3 Final Gate Regression Tests

    @Test func r3P0AuditDirectoryInheritsDuplicateRetainedProtection() async throws {
        for permanent in [false, true] {
            let temp = try TemporaryTree()
            let payload = Data((0..<(2 << 20)).map { UInt8(($0 &* 29) & 0xFF) })
            let cacheDir = temp.url.appendingPathComponent("Library/Caches/DupHost")
            let insideCopy = cacheDir.appendingPathComponent("copy.bin")
            let outsideKeep = temp.url.appendingPathComponent("docs/original.bin")
            try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: outsideKeep.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: insideCopy)
            try payload.write(to: outsideKeep)

            let tree = try await scan(temp)
            let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
            var mutated: [String] = []
            let trash = TrashService(
                log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
                home: temp.canonicalPath,
                recycle: { url in
                    mutated.append(url.path)
                    try FileManager.default.removeItem(at: url)
                },
                removePermanently: { url, _ in
                    mutated.append(url.path)
                    try FileManager.default.removeItem(at: url)
                }
            )
            let model = CleanModel(exclusionStore: store, trashService: trash)
            model.runningOwnersProvider = { [] }
            model.updateFullDiskAccess(true)
            model.analyze(tree: tree, applyDefaultChecks: false)
            await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }
            model.startDedupScan()
            await waitUntil { model.dedupPhase == .ready }

            let group = try #require(model.dedupReport?.groups.first)
            let insidePath = CoreTree.canonicalPath(insideCopy.path)
            let outsidePath = CoreTree.canonicalPath(outsideKeep.path)
            let cacheDirPath = CoreTree.canonicalPath(cacheDir.path)

            // User checks BOTH the duplicate copy inside `cacheDir` AND `cacheDir` itself!
            model.setDuplicateChecked(insidePath, in: group, true)
            model.setChecked(cacheDirPath, true)
            model.beginReview()
            let reviewItem = try #require(model.reviewItems.first { $0.path == cacheDirPath })
            #expect(!reviewItem.duplicateEvidences.isEmpty)

            // Now the outside retained original disappears before execution.
            try FileManager.default.removeItem(atPath: outsidePath)
            await model.performTrash(permanent: permanent, forceStopRunning: false)
            // Deleting `cacheDir` MUST be blocked so `insideCopy` (now the last surviving copy) is preserved!
            #expect(mutated.isEmpty)
            #expect(FileManager.default.fileExists(atPath: insidePath))
        }
    }

    @Test func r3P1StaleSnapshotAnalysisDuringPolicyMutationCannotUnlockNewEpoch() async throws {
        let temp = try TemporaryTree()
        try temp.file("Library/Caches/One/blob.bin", bytes: 16_384)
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
        await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }

        // Start a policy mutation and immediately trigger a tree analysis before the write finishes.
        model.updatePreferences { $0.buildDormantDays = 60 }
        let targetEpoch = model.policyEpoch
        #expect(model.savedPolicyEpoch < targetEpoch)
        model.analyze(tree: tree, applyDefaultChecks: false)
        // Must remain locked until the saved policy epoch catches up AND re-analysis finishes.
        #expect(!model.isPolicyReadyForSelection)
        await waitUntil {
            model.pendingPolicyMutations == 0
                && model.savedPolicyEpoch == targetEpoch
                && model.reportPolicyEpoch == targetEpoch
        }
        #expect(model.isPolicyReadyForSelection)
    }

    @Test func r3P1OrdinaryRootFdaRevokeCancelsDedupAndClearsFinishedTrashSummary() async throws {
        let temp = try TemporaryTree()
        let fakeHome = try TemporaryTree()
        try temp.file("project/Cargo.toml", bytes: 128)
        let artifact = try temp.file("project/target/app.o", bytes: 16_384)
        let staleDate = Date(timeIntervalSinceNow: -30 * 86400)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: artifact.path)
        try FileManager.default.setAttributes(
            [.modificationDate: staleDate], ofItemAtPath: artifact.deletingLastPathComponent().path)
        try fakeHome.file(".Trash/item.bin", bytes: 8192)

        let tree = try await scan(temp)
        let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
        let trash = TrashService(
            log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
            home: fakeHome.canonicalPath,
            recycle: { url in try FileManager.default.removeItem(at: url) }
        )
        let model = CleanModel(exclusionStore: store, trashService: trash)
        model.runningOwnersProvider = { [] }
        model.updateFullDiskAccess(true)
        model.analyze(tree: tree, applyDefaultChecks: true)
        await waitUntil { model.phase == .ready && model.totalCheckedCount == 1 }
        model.beginReview()
        await model.performTrash(permanent: false, forceStopRunning: false)
        guard case .finished(_, _, let summaryBefore) = model.reviewPhase else {
            Issue.record("Expected finished review phase before FDA revoke")
            return
        }
        #expect(summaryBefore != nil)

        model.startDedupScan()
        #expect(model.isRunningDedup)

        // Revoke FDA on an ordinary non-protected root (temp != fakeHome):
        // ordinary report stays, dedup is cancelled cleanly, finished sheet stays, and trashSummary is cleared.
        model.updateFullDiskAccess(false)
        #expect(!model.isRunningDedup)
        #expect(model.report != nil)
        #expect(model.report?.trash == nil)
        guard case .finished(let finishedReport, _, let summaryAfter) = model.reviewPhase else {
            Issue.record("Expected ordinary finished sheet to remain visible with nil trashSummary")
            return
        }
        #expect(!finishedReport.items.isEmpty)
        #expect(summaryAfter == nil)
    }

    // MARK: - Round 4 Final Gate Regression Tests

    @Test func r4P0ThreeCopyGroupAuditDirInheritsRetainedEvidenceWithoutCheckingInsideCopy() async throws {
        // Group has A (checked), B (inside selected audit directory, NOT individually checked),
        // and C (retained outside). After A is removed, C disappears mid-batch -> B's parent
        // directory MUST be blocked in both Trash and permanent-delete modes!
        for permanent in [false, true] {
            let temp = try TemporaryTree()
            let payload = Data((0..<(2 << 20)).map { UInt8(($0 &* 31) & 0xFF) })
            let copyA = temp.url.appendingPathComponent("Downloads/copyA.bin")
            let dirB = temp.url.appendingPathComponent("Library/Caches/HostB")
            let copyB = dirB.appendingPathComponent("copyB.bin")
            let keepC = temp.url.appendingPathComponent("docs/keepC.bin")
            try FileManager.default.createDirectory(at: copyA.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: keepC.deletingLastPathComponent(), withIntermediateDirectories: true)
            try payload.write(to: copyA)
            try payload.write(to: copyB)
            try payload.write(to: keepC)
            // Make copyA slightly larger in review ordering or put an extra file in dirB?
            // Review sorts largest first; put a small extra file in copyA's sibling? Instead,
            // both have 2MB; ensure whichever runs first deletes keepC right after succeeding!
            let tree = try await scan(temp)
            let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
            let pathA = CoreTree.canonicalPath(copyA.path)
            let pathDirB = CoreTree.canonicalPath(dirB.path)
            let pathB = CoreTree.canonicalPath(copyB.path)
            let pathC = CoreTree.canonicalPath(keepC.path)

            var mutated: [String] = []
            let onMutate: @MainActor (URL) throws -> Void = { url in
                mutated.append(url.path)
                try FileManager.default.removeItem(at: url)
                // As soon as the first item (A or dirB) is removed, remove C externally before item 2 runs!
                if FileManager.default.fileExists(atPath: pathC) {
                    try FileManager.default.removeItem(atPath: pathC)
                }
            }
            let trash = TrashService(
                log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
                home: temp.canonicalPath,
                recycle: { url in try onMutate(url) },
                removePermanently: { url, _ in try onMutate(url) }
            )
            let model = CleanModel(exclusionStore: store, trashService: trash)
            model.runningOwnersProvider = { [] }
            model.updateFullDiskAccess(true)
            model.analyze(tree: tree, applyDefaultChecks: false)
            await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }
            model.startDedupScan()
            await waitUntil { model.dedupPhase == .ready }

            let group = try #require(model.dedupReport?.groups.first)
            #expect(group.entries.count == 3)
            // User checks A in duplicates AND dirB in L1 caches; does NOT individually check B!
            model.setDuplicateChecked(pathA, in: group, true)
            model.setChecked(pathDirB, true)
            #expect(!model.isDuplicateChecked(pathB))

            model.beginReview()
            #expect(model.reviewItems.count == 2)
            let dirReview = try #require(model.reviewItems.first { $0.path == pathDirB })
            #expect(!dirReview.duplicateEvidences.isEmpty)

            await model.performTrash(permanent: permanent, forceStopRunning: false)
            // Exactly ONE of {pathA, pathDirB} could proceed before C vanished; the other MUST survive!
            #expect(mutated.count == 1)
            let aAlive = FileManager.default.fileExists(atPath: pathA)
            let bAlive = FileManager.default.fileExists(atPath: pathB)
            #expect(aAlive || bAlive)
        }
    }

    @Test func r4P2RetryReloadRecoversAfterWriteFailure() async throws {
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
        await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }

        // Force a write failure via an invalid relative exclusion path.
        model.addExclusion(path: "relative-invalid-path")
        await waitUntil { model.exclusionStoreError != nil && model.pendingPolicyMutations == 0 }
        #expect(!model.isPolicyReadyForSelection)

        // Clicking Retry (`loadExclusionsIfNeeded(forceReload: true)`) recovers cleanly to disk state.
        await model.loadExclusionsIfNeeded(forceReload: true)
        await waitUntil { model.isPolicyReadyForSelection }
        #expect(model.exclusionStoreError == nil)
        #expect(model.savedPolicyEpoch == model.policyEpoch)
        #expect(model.reportPolicyEpoch == model.policyEpoch)
    }

    // MARK: - Round 5 Final Gate Regression Tests

    @Test func r5P0TwoAuditDirsCoveringDuplicatePairBindRetainedEvidenceAfterDroppingKeepDir() async throws {
        // User checks ONLY two L1 audit directories A and B that hold the two copies of a
        // duplicate pair. `beginReview` drops dir A (preserving its copy) AND binds dir A's
        // copy as retained evidence onto dir B. If copy A disappears before execution, dir B
        // MUST be skipped in both Trash and permanent-delete modes!
        for permanent in [false, true] {
            let temp = try TemporaryTree()
            let payload = Data((0..<(2 << 20)).map { UInt8(($0 &* 37) & 0xFF) })
            let dirA = temp.url.appendingPathComponent("Library/Caches/DirA")
            let dirB = temp.url.appendingPathComponent("Library/Caches/DirB")
            let copyA = dirA.appendingPathComponent("same.bin")
            let copyB = dirB.appendingPathComponent("same.bin")
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try payload.write(to: copyA)
            try payload.write(to: copyB)

            let tree = try await scan(temp)
            let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
            var mutated: [String] = []
            let trash = TrashService(
                log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
                home: temp.canonicalPath,
                recycle: { url in
                    mutated.append(url.path)
                    try FileManager.default.removeItem(at: url)
                },
                removePermanently: { url, _ in
                    mutated.append(url.path)
                    try FileManager.default.removeItem(at: url)
                }
            )
            let model = CleanModel(exclusionStore: store, trashService: trash)
            model.runningOwnersProvider = { [] }
            model.updateFullDiskAccess(true)
            model.analyze(tree: tree, applyDefaultChecks: true)
            await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }
            model.startDedupScan()
            await waitUntil { model.dedupPhase == .ready }

            let group = try #require(model.dedupReport?.groups.first)
            #expect(group.entries.count == 2)
            let keepEntryPath = group.entries[group.recommendedKeepIndex].file.path
            let otherEntryPath = group.entries[group.recommendedKeepIndex == 0 ? 1 : 0].file.path

            // Both L1 directories are checked; neither duplicate checkbox is checked.
            #expect(model.checkedDuplicatePaths.isEmpty)
            model.beginReview()
            #expect(model.reviewItems.count == 1)
            let remainingDirItem = try #require(model.reviewItems.first)
            #expect(ProtectedLocations.isSameOrInside(otherEntryPath, remainingDirItem.path))
            #expect(!remainingDirItem.duplicateEvidences.isEmpty)

            // Now the retained copy inside the dropped directory disappears before execution.
            try FileManager.default.removeItem(atPath: keepEntryPath)
            await model.performTrash(permanent: permanent, forceStopRunning: false)
            #expect(mutated.isEmpty)
            #expect(FileManager.default.fileExists(atPath: otherEntryPath))
        }
    }

    @Test func r5P1ConcurrentFailedAndSucceededPolicyMutationsStayLockedInBothOrders() async throws {
        for failFirst in [true, false] {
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
            await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }

            if failFirst {
                model.addExclusion(path: "relative-invalid-path")
                model.updatePreferences { $0.buildDormantDays = 30 }
            } else {
                model.updatePreferences { $0.buildDormantDays = 30 }
                model.addExclusion(path: "relative-invalid-path")
            }
            await waitUntil { model.pendingPolicyMutations == 0 }
            #expect(model.exclusionStoreError != nil)
            #expect(!model.isPolicyReadyForSelection)
            #expect(!model.canExecuteCleanup)

            // Explicit retry recovers cleanly.
            await model.loadExclusionsIfNeeded(forceReload: true)
            await waitUntil { model.isPolicyReadyForSelection }
            #expect(model.exclusionStoreError == nil)
        }
    }

    // MARK: - Round 6 Final Gate Regression Test

    @Test func r6P0TwoDuplicateGroupsInSameDirectoryPairBothBindRetainedEvidence() async throws {
        // Directories A and B each contain two distinct duplicate files `x` and `y` (2 groups).
        // Pass 1 drops dir A; Pass 2 MUST bind retained evidence for BOTH `x` and `y` onto dir B.
        // Removing ONLY the second group's retained copy (`A/y`) while `A/x` stays intact MUST
        // block deleting dir B in both Trash and permanent-delete modes!
        for permanent in [false, true] {
            let temp = try TemporaryTree()
            let payloadX = Data((0..<(2 << 20)).map { UInt8(($0 &* 41) & 0xFF) })
            let payloadY = Data((0..<(2 << 20)).map { UInt8(($0 &* 53) & 0xFF) })
            let dirA = temp.url.appendingPathComponent("Library/Caches/PairA")
            let dirB = temp.url.appendingPathComponent("Library/Caches/PairB")
            try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
            try payloadX.write(to: dirA.appendingPathComponent("x.bin"))
            try payloadX.write(to: dirB.appendingPathComponent("x.bin"))
            try payloadY.write(to: dirA.appendingPathComponent("y.bin"))
            try payloadY.write(to: dirB.appendingPathComponent("y.bin"))

            let tree = try await scan(temp)
            let store = CleanExclusionStore(fileURL: temp.url.appendingPathComponent("exclusions.json"))
            var mutated: [String] = []
            let trash = TrashService(
                log: OperationLog(directory: temp.url.appendingPathComponent("logs")),
                home: temp.canonicalPath,
                recycle: { url in
                    mutated.append(url.path)
                    try FileManager.default.removeItem(at: url)
                },
                removePermanently: { url, _ in
                    mutated.append(url.path)
                    try FileManager.default.removeItem(at: url)
                }
            )
            let model = CleanModel(exclusionStore: store, trashService: trash)
            model.runningOwnersProvider = { [] }
            model.updateFullDiskAccess(true)
            model.analyze(tree: tree, applyDefaultChecks: true)
            await waitUntil { model.phase == .ready && model.isPolicyReadyForSelection }
            model.startDedupScan()
            await waitUntil { model.dedupPhase == .ready }

            let groups = try #require(model.dedupReport?.groups)
            #expect(groups.count == 2)
            #expect(model.checkedDuplicatePaths.isEmpty)

            model.beginReview()
            #expect(model.reviewItems.count == 1)
            let remainingDir = try #require(model.reviewItems.first)
            // Must inherit evidences for BOTH duplicate groups (x and y).
            #expect(remainingDir.duplicateEvidences.count == 2)

            // Remove ONLY the second group's retained copy outside `remainingDir`, leaving the first intact.
            let secondRetained = try #require(remainingDir.duplicateEvidences.last?.retainedCopies.first?.path)
            let secondTarget = try #require(remainingDir.duplicateEvidences.last?.target.path)
            try FileManager.default.removeItem(atPath: secondRetained)

            await model.performTrash(permanent: permanent, forceStopRunning: false)
            #expect(mutated.isEmpty)
            #expect(FileManager.default.fileExists(atPath: secondTarget))
        }
    }
}
