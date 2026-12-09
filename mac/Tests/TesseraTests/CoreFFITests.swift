import CTesseraCore
import Foundation
import Testing

@testable import Tessera

/// Builds a small directory tree on disk and removes it afterwards.
final class TemporaryTree {
    let url: URL

    init(_ name: String = "tessera-ffi") throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    /// Canonical path, as the core reports it (`/var` → `/private/var`).
    var canonicalPath: String { CoreTree.canonicalPath(url.path) }

    @discardableResult
    func file(_ relative: String, bytes: Int) throws -> URL {
        let file = url.appendingPathComponent(relative)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: file)
        return file
    }
}

private func scan(_ path: String) async throws -> CoreTree {
    let session = try #require(CoreScanSession(path: path, threads: 2))
    let result = try #require(await session.waitUntilFinished(timeout: .seconds(30)))
    #expect(result.progress.state == .complete)
    #expect(result.progress.files > 0)
    #expect(session.errorMessage == nil)
    return try #require(result.tree)
}

@Suite("M2 core FFI bridge", .serialized)
struct CoreFFITests {
    @Test func scanReportsNodesNamesAndPaths() async throws {
        let temp = try TemporaryTree()
        try temp.file("big.bin", bytes: 600_000)
        try temp.file("docs/a.txt", bytes: 9_000)
        try temp.file("docs/nested/b.txt", bytes: 5_000)

        let tree = try await scan(temp.url.path)
        #expect(tree.rootPath == temp.canonicalPath)
        #expect(tree.nodeCount >= 6)

        let root = try #require(tree.nodeInfo(CoreTree.rootNode))
        #expect(root.isDirectory)
        #expect(root.parent == nil)
        #expect(root.fileCount == 3)
        #expect(root.allocSize >= 600_000)
        #expect(tree.nodeInfo(UInt32(tree.nodeCount)) == nil)
        #expect(tree.nodeName(UInt32(tree.nodeCount)) == nil)

        // Children are sorted largest first.
        let children = tree.children(of: CoreTree.rootNode)
        #expect(children.count == 2)
        #expect(tree.nodeName(children[0]) == "big.bin")
        #expect(tree.nodeName(children[1]) == "docs")
        let sizes = children.compactMap { tree.nodeInfo($0)?.allocSize }
        #expect(sizes == sizes.sorted(by: >))

        let nestedPath = temp.canonicalPath + "/docs/nested/b.txt"
        let nested = try #require(tree.node(atPath: nestedPath))
        #expect(tree.nodeName(nested) == "b.txt")
        #expect(tree.nodePath(nested) == nestedPath)
        #expect(tree.nodePath(CoreTree.rootNode) == temp.canonicalPath)
        #expect(tree.ancestry(of: nested).first == CoreTree.rootNode)
        #expect(tree.ancestry(of: nested).count == 4)
        let info = try #require(tree.nodeInfo(nested))
        #expect(info.kind == .file)
        #expect(info.logicalSize == 5_000)
        #expect(info.modified != nil)
        #expect(tree.noPermissionCount() == 0)
    }

    @Test func cacheRoundTripsAndRejectsGarbage() async throws {
        let temp = try TemporaryTree()
        try temp.file("data/one.bin", bytes: 40_000)
        try temp.file("data/two.bin", bytes: 20_000)
        let tree = try await scan(temp.url.path)

        let cacheDirectory = try TemporaryTree("tessera-cache")
        let cacheURL = ScanCache.url(forRoot: temp.canonicalPath, in: cacheDirectory.url.appendingPathComponent("sub"))
        #expect(tree.saveCache(to: cacheURL))

        let loaded = try #require(CoreTree.loadCache(from: cacheURL))
        #expect(loaded.nodeCount == tree.nodeCount)
        #expect(loaded.rootPath == tree.rootPath)
        #expect(loaded.nodeInfo(CoreTree.rootNode)?.allocSize == tree.nodeInfo(CoreTree.rootNode)?.allocSize)
        let path = temp.canonicalPath + "/data/two.bin"
        #expect(loaded.node(atPath: path).flatMap(loaded.nodePath) == path)

        #expect(CoreTree.loadCache(from: cacheDirectory.url.appendingPathComponent("missing")) == nil)
        // Non-canonical spellings of a path resolve to the same node.
        #expect(loaded.node(atPath: temp.url.path + "/data/./two.bin") == loaded.node(atPath: path))
        let garbage = try cacheDirectory.file("garbage.tscache", bytes: 64)
        #expect(CoreTree.loadCache(from: garbage) == nil)

        // Stable, path-specific cache names.
        #expect(ScanCache.stableHash("/Users/a") == ScanCache.stableHash("/Users/a"))
        #expect(ScanCache.stableHash("/Users/a") != ScanCache.stableHash("/Users/b"))
    }

    @Test func viewLayoutMergesSmallBlocksIntoAggregates() async throws {
        let temp = try TemporaryTree()
        try temp.file("huge.bin", bytes: 8_000_000)
        for index in 0..<240 {
            try temp.file("many/f\(index).txt", bytes: 4_096)
        }
        let tree = try await scan(temp.url.path)

        let layout = try #require(
            tree.computeViewLayout(width: 160, height: 100, maxDepth: 0, minSizePt: 4))
        var aggregateIndex: Int?
        layout.withRectsBuffer { rects in
            #expect(rects.first?.depth == 0)
            #expect(rects.first?.w == 160 && rects.first?.h == 100)
            aggregateIndex = rects.firstIndex { $0.isAggregate }
            if let index = aggregateIndex {
                #expect(rects[index].node == CoreTree.noNode)
            }
            for rect in rects {
                #expect(rect.x >= 0 && rect.y >= 0)
                #expect(rect.x + rect.w <= 160.001 && rect.y + rect.h <= 100.001)
            }
        }
        let index = try #require(aggregateIndex, "240 tiny files must merge into «N more items»")
        let aggregate = try #require(layout.aggregate(at: index))
        #expect(aggregate.count > 1)
        #expect(aggregate.allocSize > 0)
        let parent = try #require(tree.node(atPath: temp.canonicalPath + "/many"))
        #expect(aggregate.parent == parent)
        #expect(layout.aggregate(at: 0) == nil)
        #expect(layout.aggregate(at: -1) == nil)

        // Without the threshold nothing is merged.
        let unmerged = try #require(tree.computeViewLayout(width: 160, height: 100, minSizePt: 0))
        #expect(unmerged.withRectsBuffer { rects in rects.allSatisfy { !$0.isAggregate } })

        // Depth limit.
        let shallow = try #require(tree.computeViewLayout(width: 320, height: 200, maxDepth: 1))
        #expect(shallow.withRectsBuffer { rects in rects.allSatisfy { $0.depth <= 1 } })

        // A sub-root fills the canvas.
        let focused = try #require(tree.computeViewLayout(root: parent, width: 300, height: 300))
        #expect(focused.withRectsBuffer { $0.first?.node } == parent)
        #expect(tree.computeViewLayout(root: CoreTree.noNode, width: 10, height: 10) == nil)
    }

    @Test func suggestionsComeFromRustRules() async throws {
        let temp = try TemporaryTree()
        try temp.file("web/node_modules/pkg/index.js", bytes: 120_000)
        try temp.file("web/src/app.js", bytes: 2_000)
        let tree = try await scan(temp.url.path)

        let suggestions = tree.suggestions()
        let javascript = try #require(suggestions.first { $0.ruleID == "javascript-dependencies" })
        let modules = try #require(tree.node(atPath: temp.canonicalPath + "/web/node_modules"))
        #expect(javascript.nodeIDs.contains(modules))
        #expect(javascript.regenerable)
        #expect(javascript.cleanable)
        #expect(javascript.allocSize >= 120_000)
        #expect(!javascript.name(chinese: true).isEmpty)
        #expect(!javascript.name(chinese: false).isEmpty)
        #expect(!javascript.reason(chinese: true).isEmpty)
        #expect(!javascript.regenerateHow(chinese: false).isEmpty)
        #expect(tree.nodeInfo(modules)?.isCleanable == true)

        // The demo tree also exposes rule hits through the same API.
        let demo = try #require(CoreTree.demo())
        #expect(demo.rootPath == "/Disk")
        #expect(demo.suggestions().allSatisfy { !$0.ruleID.isEmpty })
    }

    @Test func scanSessionCanBeCancelledAndReportsFailures() async throws {
        let missing = "/nonexistent-\(UUID().uuidString)"
        if let session = CoreScanSession(path: missing) {
            let result = try #require(await session.waitUntilFinished(timeout: .seconds(10)))
            #expect(result.progress.state == .failed)
            #expect(session.errorMessage?.isEmpty == false)
        }

        let temp = try TemporaryTree()
        for index in 0..<50 { try temp.file("d\(index % 5)/f\(index)", bytes: 100) }
        let session = try #require(CoreScanSession(path: temp.url.path))
        session.cancel()
        let result = try #require(await session.waitUntilFinished(timeout: .seconds(10)))
        #expect([.cancelled, .complete].contains(result.progress.state))
    }

    @Test func searchFindsMultiTokenMatchesSortedBySize() async throws {
        let temp = try TemporaryTree("tessera-search")
        try temp.file("alpha/Report_2026_Final.pdf", bytes: 40_000)
        try temp.file("beta/report_draft.pdf", bytes: 120_000)
        try temp.file("beta/notes.txt", bytes: 10_000)
        try temp.file("gamma/Final_REPORT_v2.PDF", bytes: 80_000)
        let tree = try await scan(temp.url.path)

        let pdfHits = tree.search(query: "report pdf", limit: 10)
        #expect(pdfHits.count == 3)
        let names = pdfHits.compactMap { tree.nodeName($0) }
        #expect(names == ["report_draft.pdf", "Final_REPORT_v2.PDF", "Report_2026_Final.pdf"])

        let finalHits = tree.search(query: "FINAL report", limit: 10)
        #expect(finalHits.compactMap { tree.nodeName($0) } == ["Final_REPORT_v2.PDF", "Report_2026_Final.pdf"])

        let beta = try #require(tree.node(atPath: temp.canonicalPath + "/beta"))
        let betaHits = tree.search(root: beta, query: "report", limit: 10)
        #expect(betaHits.compactMap { tree.nodeName($0) } == ["report_draft.pdf"])

        #expect(tree.search(query: "   ", limit: 10).isEmpty)
        #expect(tree.search(query: "report", limit: 1).count == 1)
    }

    @Test func pausedWatcherAcceptsOneExplicitFlushAndResumesPassiveReplay() async throws {
        let temp = try TemporaryTree()
        try temp.file("seed", bytes: 1)
        let tree = try await scan(temp.url.path)
        final class Updates: @unchecked Sendable {
            private let lock = NSLock()
            private var seen: Set<Bool> = []
            func record(explicit: Bool) { lock.withLock { _ = seen.insert(explicit) } }
            func contains(explicit: Bool) -> Bool { lock.withLock { seen.contains(explicit) } }
            func awaitUpdate(explicit: Bool) async -> Bool {
                let deadline = ContinuousClock.now + .seconds(5)
                while !contains(explicit: explicit), ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return contains(explicit: explicit)
            }
        }
        let updates = Updates()
        let watcher = CoreWatchThread(tree: tree, interval: 0.05) { result, flush in
            if flush { updates.record(explicit: true) }
            else if case .updated = result { updates.record(explicit: false) }
        }
        watcher.setPaused(true)
        watcher.start()
        defer { watcher.cancel() }
        try temp.file("first", bytes: 1)
        try await Task.sleep(for: .seconds(1))
        #expect(!updates.contains(explicit: false))
        watcher.triggerRefresh()
        #expect(await updates.awaitUpdate(explicit: true))
        try temp.file("second", bytes: 1)
        try await Task.sleep(for: .seconds(1))
        #expect(!updates.contains(explicit: false))
        watcher.setPaused(false)
        #expect(await updates.awaitUpdate(explicit: false))
    }

    @Test func watcherRefreshesOnItsOwnThread() async throws {
        let temp = try TemporaryTree()
        try temp.file("seed.txt", bytes: 1_000)
        let tree = try await scan(temp.url.path)
        let newPath = temp.canonicalPath + "/added.bin"
        // start, refresh and free run synchronously on this one thread.
        let outcome = refreshUntilUpdated(tree: tree) {
            _ = try? Data(repeating: 1, count: 50_000).write(to: URL(fileURLWithPath: newPath))
        }
        #expect(outcome.sawError == false)
        let updated = try #require(outcome.tree, "FSEvents replay should report the new file")
        #expect(updated.node(atPath: newPath) != nil)
        #expect(updated.rootPath == tree.rootPath)
    }

    private func refreshUntilUpdated(tree: CoreTree, change: () -> Void) -> (tree: CoreTree?, sawError: Bool) {
        guard let watcher = CoreWatcher(tree: tree) else { return (nil, true) }
        var sawError = false
        if case .error = watcher.refresh(flush: true) { sawError = true }
        change()
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline {
            switch watcher.refresh(flush: true) {
            case .updated(let next): return (next, sawError)
            case .error: sawError = true
            case .idle: break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return (nil, sawError)
    }
}
