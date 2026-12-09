import Foundation
import Testing

@testable import Tessera

@Suite("M8 precision cleanup")
struct M8CleanEngineTests {
  @Test func storeRoundTrip() async throws {
    let temp = try TemporaryTree()
    let url = temp.url.appendingPathComponent("settings/exclusions.json")
    let store = CleanExclusionStore(fileURL: url)
    var state = try await store.snapshot()
    #expect(
      state.preferences
        == CleanPreferences(
          buildDormantDays: 14, largeFileMinMB: 500, duplicateMinMB: 1, downloadInstallerMinDays: 7)
    )
    state.excludedPaths = ["/a/b/../Keep"]
    state.preferences.largeFileMinMB = 30
    try await store.save(state)
    let loaded = try await CleanExclusionStore(fileURL: url).snapshot()
    #expect(loaded.preferences.largeFileMinMB == 30)
    #expect(loaded.intersects("/A/keep/file"))
    #expect(loaded.intersects("/a"))
    #expect(!loaded.intersects("/a/keep2"))
    try Data("{".utf8).write(to: url)
    await #expect(throws: (any Error).self) { try await store.snapshot() }
  }
  private func scan(_ temp: TemporaryTree) async throws -> CoreTree {
    let session = try #require(CoreScanSession(path: temp.canonicalPath, threads: 2))
    let result = try #require(await session.waitUntilFinished())
    #expect(result.progress.state == .complete)
    return try #require(result.tree)
  }
  @Test func runningCacheIsVisibleAndUnchecked() async throws {
    let temp = try TemporaryTree()
    try temp.file("Library/Caches/org.example.Editor/cache", bytes: 8192)
    try temp.file("Library/Caches/Idle/cache", bytes: 8192)
    let tree = try await scan(temp)
    let audit = await CleanAuditService(
      trashService: TrashService(home: temp.canonicalPath),
      runningApplications: [
        .init(bundleID: "org.example.editor", name: "Editor", executable: "Editor")
      ])
    let report = try #require(
      await audit.report(tree: tree, exclusions: .init(), installed: [], hasFullDiskAccess: false))
    let live = try #require(report.l1.first { $0.path.hasSuffix("/org.example.Editor") })
    #expect(live.isRunningApp && live.runningAppName == "Editor")
    #expect(!live.defaultSelected)
    #expect(live.trashTarget.expectedIdentity == FileIdentity.capture(atPath: live.path))
    #expect(report.l1.first { $0.path.hasSuffix("/Idle") }?.defaultSelected == true)
    let excluded = CleanExclusionStore.Snapshot(excludedPaths: [
      temp.canonicalPath + "/Library/Caches/IDLE/cache"
    ])
    #expect(
      await audit.report(tree: tree, exclusions: excluded, installed: [], hasFullDiskAccess: true)?.l1
        .count == 1)
  }
  @Test func staleDownloadNeedsFDAAndConfirmation() async throws {
    let temp = try TemporaryTree()
    let old = try temp.file("Downloads/Editor-2.0.dmg", bytes: 8192)
    try temp.file("Downloads/New.pkg", bytes: 8192)
    try FileManager.default.setAttributes(
      [.modificationDate: Date(timeIntervalSinceNow: -9 * 86400)], ofItemAtPath: old.path)
    try FileManager.default.createSymbolicLink(
      at: temp.url.appendingPathComponent("Downloads/Other.dmg"), withDestinationURL: old)
    let tree = try await scan(temp)
    let audit = await CleanAuditService(
      trashService: TrashService(home: temp.canonicalPath), runningApplications: [])
    let app = AppRecord(
      path: "/Applications/Editor.app", name: "Editor", sizeBytes: 0, version: "",
      bundleID: "org.example.editor", minOS: "", publisher: "", certificate: "",
      signingKind: .unsigned, teamID: "", installSource: .manual, architecture: .unknown,
      isSystemLocation: false)
    let permitted = try #require(
      await audit.report(tree: tree, exclusions: .init(), installed: [app], hasFullDiskAccess: true))
    #expect(permitted.l2.count == 1)
    #expect(permitted.l2.first?.installedMatchName == "Editor")
    #expect(permitted.l2.first?.defaultSelected == false)
    #expect(
      await audit.report(tree: tree, exclusions: .init(), installed: [app], hasFullDiskAccess: false)?.l2
        .isEmpty == true)
  }
  @Test func acceptsOnlyEligibleIdentityBoundOrphans() async throws {
    let temp = try TemporaryTree()
    var leftovers: [OrphanItem] = []
    for name in ["safe", "retained", "missingID", "staleID"] {
      try temp.file("Library/Saved Application State/" + name, bytes: 8192)
      let path = temp.canonicalPath + "/Library/Saved Application State/" + name
      var identity = FileIdentity.capture(atPath: path)
      if name == "staleID" { identity?.inode = 0 }
      leftovers.append(
        .init(
          path: path, name: name, identifier: name, kind: .savedState, sizeBytes: 8192,
          reasonKey: "leftover.kind.savedState", requiresAdmin: false, canTrash: name != "retained",
          fileIdentity: name == "missingID" ? nil : identity))
    }
    let tree = try await scan(temp)
    let audit = await CleanAuditService(
      trashService: TrashService(home: temp.canonicalPath), runningApplications: [])
    let report = try #require(
      await audit.report(
        tree: tree, exclusions: .init(), installed: [], orphans: leftovers, hasFullDiskAccess: true)
    )
    #expect(report.l1.map(\.path) == [leftovers[0].path])
    #expect(report.l1.first?.defaultSelected == true)
  }
  @Test func parallelValidationPreservesOverlapPriorityAndIdentity() async throws {
    let temp = try TemporaryTree()
    let cache = "Library/Caches/Example"
    let parent = "Library/Saved Application State/Previous"
    let leaf = parent + "/child"
    for name in [cache + "/blob", leaf] { try temp.file(name, bytes: 8192) }
    let tree = try await scan(temp)
    let audit = await CleanAuditService(
      trashService: TrashService(home: temp.canonicalPath), runningApplications: [])
    func orphan(_ relative: String, stale: Bool = false) throws -> OrphanItem {
      let path = temp.canonicalPath + "/" + relative
      var id = try #require(FileIdentity.capture(atPath: path))
      if stale { id.inode = 0 }
      return .init(path: path, name: relative, identifier: relative, kind: .savedState,
        sizeBytes: 8192, reasonKey: "leftover.kind.savedState", requiresAdmin: false,
        canTrash: true, fileIdentity: id)
    }
    let child = try orphan(leaf)
    let directory = try orphan(parent)
    let candidates = try [orphan(cache + "/blob"), orphan(cache), orphan(leaf, stale: true)]
    for (extra, winner) in [([child, directory], child), ([directory, child], directory)] {
      let report = try #require(await audit.report(tree: tree, exclusions: .init(), installed: [],
        orphans: candidates + extra, hasFullDiskAccess: false))
      #expect(report.l1.map(\.path) == [temp.canonicalPath + "/" + cache, winner.path])
      #expect(report.l1.first?.ruleID != "app-leftover")
      #expect(report.l1.last?.fileIdentity == winner.fileIdentity)
      #expect(report.trash == nil)
    }
  }
  @Test func trashSummaryIsPhysicalAndReadOnly() throws {
    let temp = try TemporaryTree()
    let file = try temp.file(".Trash/dir/file", bytes: 8192)
    let outside = try temp.file("outside", bytes: 65536)
    try FileManager.default.createSymbolicLink(
      at: temp.url.appendingPathComponent(".Trash/link"), withDestinationURL: outside)
    let identity = FileIdentity.capture(atPath: file.path)
    let data = try Data(contentsOf: file)
    #expect(TrashSummary.read(home: temp.canonicalPath, hasFullDiskAccess: false) == nil)
    let summary = try #require(TrashSummary.read(home: temp.canonicalPath, hasFullDiskAccess: true))
    #expect(summary.itemCount == 2)
    #expect(summary.allocatedBytes >= 8192 && summary.allocatedBytes < 65536)
    #expect(FileIdentity.capture(atPath: file.path) == identity)
    #expect(try Data(contentsOf: file) == data)
  }
  @Test func snapshotParser() {
    let name = "com.apple.TimeMachine.2026-12-08-010203.local"
    let snapshots = APFSSnapshotService.parse(
      "Snapshots for disk /:\n\(name)\ninvalid\ncom.apple.TimeMachine.2026-02-31-010203.local\n\(name)",
      timeZone: .gmt)
    #expect(snapshots.map(\.id) == [name])
    #expect(snapshots.first?.date == ISO8601DateFormatter().date(from: "2026-12-08T01:02:03Z"))
  }
  @Test func volumeFilters() {
    for (path, internalDisk, local, hidden, result) in [
      ("/", false, true, false, false), ("/Volumes/USB", false, true, false, true),
      ("/Volumes/Internal", true, true, false, false),
      ("/Volumes/Network", false, false, false, false),
      ("/Volumes/Hidden", false, true, true, false),
    ] {
      #expect(
        ExternalVolumeMonitor.eligible(
          path: path, isInternal: internalDisk, isLocal: local, isHidden: hidden) == result)
    }
  }
}
